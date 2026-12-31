import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http/request.{type Request}
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleamroom
import gleamroom/poker_registry
import gleamroom/registry
import gleamroom/room
import gleamroom/wait
import gleamroom/websocket
import gleamroom/ws_guard
import gramps/websocket as ws
import mist.{type Connection}

/// `/ws` を実際に生ソケットでハンドシェイクし、join → buzz → reset を1往復
/// させる統合テスト（#158）。
///
/// これまでの `/ws` のテストは、素の GET が 400 を返すこと
/// (`routing_test.gleam`) と `room.dispatch`/`registry.lookup` を直接呼ぶ
/// こと(`integration_test.gleam`) だけを検証しており、実際の RFC 6455
/// ハンドシェイクと `protocol.decode_client_message` → `websocket.handle_text`
/// → `mist.send_text_frame` というワイヤー経路そのものを通したテストが
/// 無かった。`mist` の推移的依存である `gramps`（フレームの符号化・復号と
/// `Sec-WebSocket-Accept` の計算を既に提供）を直接依存として使い、新規の
/// WebSocket クライアント依存は増やさない。
///
/// `gleam_erlang` は生ソケットを公開していないため、`gen_tcp` を薄く包む
/// `test/gleamroom_ws_test_tcp.erl` を経由する。
pub type TcpSocket

@external(erlang, "gleamroom_ws_test_tcp", "connect")
fn tcp_connect(port: Int) -> Result(TcpSocket, String)

@external(erlang, "gleamroom_ws_test_tcp", "send")
fn tcp_send(socket: TcpSocket, data: BitArray) -> Result(Nil, String)

@external(erlang, "gleamroom_ws_test_tcp", "recv")
fn tcp_recv(socket: TcpSocket, timeout_ms: Int) -> Result(BitArray, String)

@external(erlang, "gleamroom_ws_test_tcp", "close")
fn tcp_close(socket: TcpSocket) -> Nil

/// room actor を生かしたまま応答不能にする（#532）。詳細は
/// `gleamroom_room_test_ffi.erl` を参照。
@external(erlang, "gleamroom_room_test_ffi", "suspend")
fn suspend_process(pid: process.Pid) -> Nil

@external(erlang, "gleamroom_room_test_ffi", "resume")
fn resume_process(pid: process.Pid) -> Nil

@external(erlang, "gleamroom_room_test_ffi", "message_queue_len")
fn message_queue_len(pid: process.Pid) -> Int

@external(erlang, "gleamroom_room_test_ffi", "monitored_pids")
fn monitored_pids(pid: process.Pid) -> List(process.Pid)

/// 止めたプロセスに要求が届いた（mailbox に `count` 件以上ある）まで待つ。
/// 固定 sleep では送信側の接続プロセスが遅れたときに順序が入れ替わる。
fn wait_for_queue(pid: process.Pid, count: Int, label: String) -> Nil {
  wait.until(fn() { message_queue_len(pid) >= count }, label)
}

pub fn ws_roundtrip_join_buzz_reset_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(host, host_buffer) = handshake(port, 50)
  let #(socket, buffer) = handshake(port, 50)

  // 部屋を作った本人には、発行された部屋コードと司会 token が返る（#767）。
  // 作った本人は司会になる（#768）。
  send_client_message(host, create_message("Host"))
  let #(create_reply, host_buffer) = recv_text_message(host, host_buffer)
  assert string.contains(create_reply, "\"type\":\"state\"")
  let room_code = string_field(create_reply, "room_id")
  assert string.length(room_code) == 6
  assert string_field(create_reply, "host_token") != ""
  assert string_field(create_reply, "self_role") == "host"
  assert string_field(create_reply, "phase") == "waiting"
  assert string.contains(create_reply, "\"round_id\":1")
  assert string.contains(create_reply, "\"revision\":1")

  send_client_message(socket, join_message(room_code, "Alice"))
  let #(join_reply, buffer) = recv_text_message(socket, buffer)
  assert string_field(join_reply, "self_role") == "player"
  assert !string.contains(join_reply, "host_token")
  let #(_joined, host_buffer) = recv_text_message(host, host_buffer)

  // 受付前は押せない（#768）。
  send_client_message(socket, buzz_message(1))
  let #(early, buffer) = recv_text_message(socket, buffer)
  assert string.contains(early, "\"code\":\"not_accepting\"")

  let host_buffer = host_opens(host, host_buffer, 1)
  let #(opened, buffer) = recv_text_message(socket, buffer)
  assert string.contains(opened, "\"type\":\"phase_changed\"")
  assert string.contains(opened, "\"phase\":\"open\"")
  assert string.contains(opened, "\"revision\":3")

  send_client_message(socket, buzz_message(1))
  let #(buzz_reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(buzz_reply, "\"type\":\"buzz_accepted\"")
  assert string.contains(buzz_reply, "\"display_name\":\"Alice\"")
  assert string.contains(buzz_reply, "\"position\":1")
  assert string.contains(buzz_reply, "\"phase\":\"locked\"")
  assert string.contains(buzz_reply, "\"revision\":4")
  // The room actor also broadcasts `buzz_accepted` back to the buzzer's own
  // session (#143: this is what lets a late reply after a `dispatch`
  // timeout still reach the client), so a second, identical copy of the
  // frame above follows on the wire. The client already treats this as
  // idempotent; drain it here so it does not shadow the assertion below.
  let #(buzz_echo, buffer) = recv_text_message(socket, buffer)
  assert buzz_echo == buzz_reply
  let #(_seen_by_host, host_buffer) = recv_text_message(host, host_buffer)

  // 参加者は次の問題に進められない（#768）。
  send_client_message(socket, reset_message(1))
  let #(forbidden, buffer) = recv_text_message(socket, buffer)
  assert string.contains(forbidden, "\"code\":\"forbidden\"")

  send_client_message(host, reset_message(1))
  let #(reset_reply, host_buffer) = recv_text_message(host, host_buffer)
  assert string.contains(reset_reply, "\"type\":\"round_reset\"")
  assert string.contains(reset_reply, "\"round_id\":2")
  assert string.contains(reset_reply, "\"revision\":5")
  // `RoundReset` is on the same issuer-inclusive branch as `Buzz` (#143,
  // #465), so it also echoes back a second, identical copy.
  let #(reset_echo, _host_buffer) = recv_text_message(host, host_buffer)
  assert reset_echo == reset_reply
  let #(seen_by_player, _buffer) = recv_text_message(socket, buffer)
  assert seen_by_player == reset_reply

  tcp_close(socket)
  tcp_close(host)
}

/// room actor が死ぬと、参加者と会場表示の接続は何も送らなくても閉じられる
/// （#898）。開いたままだと画面は「接続中」で古い状態を出し続ける。終了した
/// 部屋のコードは作り直さないので（#767）、再接続した join は
/// `room_not_found` になる。
pub fn ws_closes_when_the_room_actor_dies_test() {
  let assert Ok(registry_started) = registry.start()
  let registry_subject = registry_started.data
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_subject,
      poker_registry_started.data,
    )
  let #(socket, buffer) = handshake(port, 50)

  let #(room_code, _buffer) = create_and_drain(socket, buffer, "Alice")
  let #(display, display_buffer) = handshake(port, 50)
  send_client_message(display, watch_message(room_code))
  let #(watching, _) = recv_text_message(display, display_buffer)
  assert string.contains(watching, "\"type\":\"state\"")

  let assert Ok(room_subject) =
    registry.find(registry_subject, registry.room_id(room_code))
  let assert Ok(room_pid) = process.subject_owner(room_subject)
  process.kill(room_pid)

  assert_server_closes(socket)
  assert_server_closes(display)

  // registry が終了通知を処理する前に join すると、死んだ subject を引いて
  // `room_unavailable` になりうる。登録が消えるのを待ってから送る。
  wait.until(
    fn() {
      registry.find(registry_subject, registry.room_id(room_code))
      == Error(registry.RoomNotFound)
    },
    "終了した部屋の登録が消える",
  )
  let #(again, again_buffer) = handshake(port, 50)
  send_client_message(again, join_message(room_code, "Alice"))
  let #(rejoin_reply, _) = recv_text_message(again, again_buffer)
  assert string.contains(rejoin_reply, "\"code\":\"room_not_found\"")

  tcp_close(socket)
  tcp_close(display)
  tcp_close(again)
}

/// 全員が退出して room が通常終了した場合も、残った会場表示の接続は閉じられる
/// （#898）。
pub fn ws_display_is_closed_when_the_last_participant_leaves_test() {
  let port = start_buzzer_server()
  let #(host, host_buffer) = handshake(port, 50)
  let #(room_code, _) = create_and_drain(host, host_buffer, "Host")
  let #(display, display_buffer) = handshake(port, 50)
  send_client_message(display, watch_message(room_code))
  let #(watching, _) = recv_text_message(display, display_buffer)
  assert string.contains(watching, "\"type\":\"state\"")

  send_client_message(host, json.object([#("type", json.string("leave"))]))

  assert_server_closes(display)
  tcp_close(host)
  tcp_close(display)
}

fn watch_message(room_id: String) -> json.Json {
  json.object([
    #("type", json.string("watch")),
    #("v", json.int(2)),
    #("room_id", json.string(room_id)),
  ])
}

/// 残りのフレームを読み捨て、サーバが TCP 接続を閉じることを確かめる。
fn assert_server_closes(socket: TcpSocket) -> Nil {
  case tcp_recv(socket, 2000) {
    Ok(_) -> assert_server_closes(socket)
    Error(reason) -> {
      assert reason == "closed"
      Nil
    }
  }
}

/// 部屋を作れない（MAX_ROOMS 到達で `registry.create` が `CapacityReached`）
/// create は `room_unavailable` を返すが、接続は切らない（#32 / #572 / #767）。
///
/// `with_join_reply` の `JoinTimedOut` は `mist.stop()` で接続を切るのと正反対の
/// 挙動で、両者が入れ替わっても他のテストでは検知できなかった。上限1の
/// registry を Alice の部屋で埋め、Bob の create が拒否された後、同じ接続から
/// Alice の部屋へ join できる（= 接続が生きている）ことを確かめる。
pub fn ws_keeps_connection_after_room_lookup_failed_test() {
  let assert Ok(registry_started) = registry.start_with_max_rooms(1)
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_started.data,
      poker_registry_started.data,
    )
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)

  // Alice が部屋を作り、上限（1）に達する。
  let #(room_code, _alice_buffer) =
    create_and_drain(alice, alice_buffer, "Alice")

  send_client_message(bob, create_message("Bob"))
  let #(rejected, bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.contains(rejected, "\"type\":\"error\"")
  assert string.contains(rejected, "\"code\":\"room_unavailable\"")
  assert string.contains(rejected, "The server is at room capacity.")

  // 接続は維持されている: 既存の部屋へは同じ接続から join できる。
  send_client_message(bob, join_message(room_code, "Bob"))
  let #(joined, _bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.contains(joined, "\"type\":\"state\"")

  tcp_close(alice)
  tcp_close(bob)
}

/// buzz/reset のタイムアウトで `state.room` が `None` に戻った後、再joinせず
/// 切断しても、room actor 自身の `SessionDown` 経由で参加者が正しく片付く
/// こと（#532）。
///
/// `with_room_reply`（websocket.gleam）は room actor が `call.default_timeout`
/// （1000ms）以内に応答しないと `state.room` を `None` へ戻す（#100）。この
/// 状態のまま接続が閉じると `on_close` は `state.room == None` の枝に入り、
/// `Leave` dispatch も `release_room` も呼ばない —— 後始末は room actor
/// 自身が接続プロセスの死を検知する `SessionDown` だけに委ねられる。この
/// 組み合わせを実サーバー越しに駆動する統合テストが無かった（#532 の指摘）。
///
/// `process.kill` で room actor を殺すと `ActorDown`（#100 と同じ経路だが
/// 相手が死んでいる）になり、その room actor自体が居なくなるので後段の
/// `SessionDown` を発火させる相手がいなくなる
/// （`ws_closes_when_the_room_actor_dies_test` はその経路）。ここでは
/// `erlang:suspend_process/1` で room actor のスケジューリングだけを止め、
/// **生きたまま**応答不能にする —— `ReplyTimedOut` が実際に起こる状況
/// （GC やメッセージ滞留で詰まっているだけで死んではいない）により近い。
pub fn ws_cleans_up_via_session_down_after_reply_timeout_test() {
  // 接続の死は切断中で、猶予が切れてから無人になる（#766）。猶予を短くする。
  let assert Ok(registry_started) =
    registry.start_with_room_starter(fn() { room.start_with_grace(50) })
  let registry_subject = registry_started.data
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_subject,
      poker_registry_started.data,
    )
  let #(socket, buffer) = handshake(port, 50)

  let #(room_code, buffer) = create_and_drain(socket, buffer, "Alice")

  let room_id = registry.room_id(room_code)
  let assert Ok(room_subject) = registry.find(registry_subject, room_id)
  let assert Ok(room_pid) = process.subject_owner(room_subject)

  // room actor を生かしたまま応答不能にする。
  suspend_process(room_pid)

  send_client_message(socket, buzz_message(1))
  // `recv_text_message` は必要ならフレームが揃うまで `tcp_recv` を繰り返す
  // ので、1000ms のタイムアウトが経過して `room_busy` が届くまで待てる。
  let #(buzz_reply, _buffer) = recv_text_message(socket, buffer)
  assert string.contains(buzz_reply, "\"type\":\"error\"")
  assert string.contains(buzz_reply, "\"code\":\"room_busy\"")

  // 再joinせずにここで切断する。on_close は state.room == None の枝に入り
  // Leave dispatch も release_room も呼ばない。
  tcp_close(socket)

  // room actor を再開させ、キューに溜まっていた接続プロセスの `ProcessDown`
  // （`SessionDown` へ変換される）を処理させる。無人になれば room actor は
  // 自己停止し、registry からも外れる（room.gleam の `SessionDown` 分岐）。
  resume_process(room_pid)

  wait.until(
    fn() { !process.is_alive(room_pid) },
    "無人になった room actor が SessionDown 経由で自己停止する",
  )
  // 登録数そのものを返す `registry.health` で、registry からも外れたことを見る。
  wait.until(
    fn() {
      case registry.health(registry_subject) {
        Ok(registry.HealthSnapshot(rooms: 0, ..)) -> True
        _ -> False
      }
    },
    "room actor の自己停止後、registry からも外れる",
  )
}

/// join のディスパッチがタイムアウトした場合（`with_join_reply` の
/// `Error(Nil)` 分岐、#571）のクライアント可視の契約を実ソケットで検証する。
/// `room_unavailable` を返して**接続を閉じ**、遅れて成立した Join の参加者が
/// 残っても room actor は registry から外れる。
///
/// 事前に `registry.lookup` で room を作って suspend しておき、join が応答
/// 不能な room へ向かうようにする。`release_room` の呼び出し自体は
/// `SessionDown` による自己停止と結果が重なるため、ここでは分離して検証
/// できない（room が詰まっている間は `shutdown_if_empty` も応答しない）。
/// 検証しているのは、この経路の終端状態（エラー・切断・registry の空き）である。
pub fn ws_closes_and_cleans_up_after_join_timeout_test() {
  // 接続の死は切断中で、猶予が切れてから無人になる（#766）。猶予を短くする。
  let assert Ok(registry_started) =
    registry.start_with_room_starter(fn() { room.start_with_grace(50) })
  let registry_subject = registry_started.data
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_subject,
      poker_registry_started.data,
    )

  let room_id = registry.room_id("JSTUCK1")
  let assert Ok(room_subject) = registry.lookup(registry_subject, room_id)
  let assert Ok(room_pid) = process.subject_owner(room_subject)
  suspend_process(room_pid)

  let #(socket, buffer) = handshake(port, 50)
  send_client_message(socket, join_message("JSTUCK1", "Alice"))
  let #(error_reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(error_reply, "\"type\":\"error\"")
  assert string.contains(error_reply, "\"code\":\"room_unavailable\"")

  // 結果不明のタイムアウトでは再試行を促さず、接続を閉じる。
  let assert <<>> = recv_close_frame(socket, buffer)
  let assert Error(_) = tcp_recv(socket, 2000)
  tcp_close(socket)

  // 遅れて成立する Join と、その接続プロセスの `SessionDown` を処理させる。
  resume_process(room_pid)

  wait.until(
    fn() { !process.is_alive(room_pid) },
    "join タイムアウト後、無人の room actor が自己停止する",
  )
  wait.until(
    fn() {
      case registry.health(registry_subject) {
        Ok(registry.HealthSnapshot(rooms: 0, ..)) -> True
        _ -> False
      }
    },
    "room actor の自己停止後、registry からも外れる",
  )
}

/// `docs/mvp.md`・`docs/planning-poker.md` が明示的に約束している
/// 「`frame_too_large` の後は接続が閉じる」というクライアント可視の契約を、
/// 実ソケットで検証する（#445）。これまでは `frame_too_large_code_and_message`
/// という定数値だけが `websocket_test.gleam` で assert されており、
/// 実装が `mist.stop()` の代わりに `mist.continue()` を返す一行の変更でも
/// 検知できなかった。
pub fn ws_closes_after_frame_too_large_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(socket, buffer) = handshake(port, 50)

  send_raw_text_frame(socket, string.repeat("a", 2049))
  let #(error_reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(error_reply, "\"type\":\"error\"")
  assert string.contains(error_reply, "\"code\":\"frame_too_large\"")

  // `mist.stop_abnormal(code)` makes mist send a close frame (RFC 6455
  // §5.5.1) with code 4000 and the error code as the reason (#567) before it
  // actually closes the underlying TCP socket; the close frame and the TCP
  // close may or may not land in the same `recv` depending on scheduling, so
  // consume the close frame explicitly before asserting the socket itself is
  // closed.
  let #(reason, rest) = recv_close_reason(socket, buffer)
  assert reason
    == ws.CustomCloseReason(4000, bit_array.from_string("frame_too_large"))
  assert rest == <<>>
  let assert Error(_) = tcp_recv(socket, 2000)

  tcp_close(socket)
}

/// `docs/mvp.md`・`docs/planning-poker.md` が明示的に約束している
/// 「`rate_limited` の後も接続は継続する」というクライアント可視の契約を、
/// 実ソケットで検証する（#449）。`frame_too_large` とは異なり `handle_text`
/// は `MessageRateLimited` に対して `mist.stop()` ではなく `mist.continue()`
/// を返すため、上限超過後もソケットは生きたままで応答し続けなければならない。
/// これまでは `message_rate_outcome` の閾値判定だけが純粋関数として
/// テストされており、`handle_text` がこの結果を `mist.continue()` に
/// 正しくつなぐことは検証されていなかった。
pub fn ws_continues_after_rate_limited_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(socket, buffer) = handshake(port, 50)

  // `max_messages_per_heartbeat_window` (30) に達するまで送って応答を捨てる。
  let buffer = send_and_drain_buzz(socket, buffer, 30)

  // 31件目は上限超過なので rate_limited を受け取る。
  send_client_message(socket, buzz_message(1))
  let #(rate_limited_reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(rate_limited_reply, "\"type\":\"error\"")
  assert string.contains(rate_limited_reply, "\"code\":\"rate_limited\"")

  // 接続はまだ生きている: もう1通送っても close frame ではなく応答が返る。
  send_client_message(socket, buzz_message(1))
  let #(still_alive_reply, _buffer) = recv_text_message(socket, buffer)
  assert string.contains(still_alive_reply, "\"type\":\"error\"")

  tcp_close(socket)
}

/// `handle_text` は `frame_size_outcome` を `message_rate_outcome` より先に
/// 評価する(#501)。レート制限中でも巨大フレームは `rate_limited` ではなく
/// `frame_too_large` で拒否され、接続が閉じることを実ソケットで検証する。
/// 修正前はこの経路で `frame_size_outcome` が評価されず、`rate_limited` を
/// 受け取ったまま接続が生き続けていた。
pub fn ws_closes_after_frame_too_large_while_rate_limited_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(socket, buffer) = handshake(port, 50)

  // `max_messages_per_heartbeat_window` (30) に達するまで送って応答を捨てる。
  let buffer = send_and_drain_buzz(socket, buffer, 30)

  // 31件目はレート制限に該当する状態だが、巨大フレームなので
  // `frame_too_large` を受け取り、接続は閉じるはずである。
  send_raw_text_frame(socket, string.repeat("a", 2049))
  let #(error_reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(error_reply, "\"type\":\"error\"")
  assert string.contains(error_reply, "\"code\":\"frame_too_large\"")

  let assert <<>> = recv_close_frame(socket, buffer)
  let assert Error(_) = tcp_recv(socket, 2000)

  tcp_close(socket)
}

/// バイナリフレームもテキストフレームと同じフレームサイズ上限(#126)に
/// 従うことを実ソケットで検証する(#500)。修正前は `mist.Binary` 分岐が
/// `frame_size_outcome` を一切評価せず、上限超過分の `bit_array` を送り
/// 続けてもサーバが無制限に受理していた。
pub fn ws_closes_after_binary_frame_too_large_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(socket, buffer) = handshake(port, 50)

  send_raw_binary_frame(socket, bit_array.from_string(string.repeat("a", 2049)))
  let #(error_reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(error_reply, "\"type\":\"error\"")
  assert string.contains(error_reply, "\"code\":\"frame_too_large\"")

  let assert <<>> = recv_close_frame(socket, buffer)
  let assert Error(_) = tcp_recv(socket, 2000)

  tcp_close(socket)
}

/// バイナリフレームもテキストフレームと同じメッセージレート上限(#156)の
/// カウンタに計上されることを実ソケットで検証する(#500)。修正前は
/// `mist.Binary` 分岐が `record_message` を一切呼ばず、バイナリフレームを
/// 送り続けてもレート制限に一切引っかからなかった。
pub fn ws_binary_frames_count_toward_rate_limit_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(socket, buffer) = handshake(port, 50)

  // `max_messages_per_heartbeat_window` (30) に達するまで送る。各応答は
  // `binary_frame` エラーで、それでもカウンタは進む。
  let buffer = send_and_drain_binary(socket, buffer, 30)

  // 31件目は上限超過なので、`binary_frame` ではなく `rate_limited` を受け取る。
  send_raw_binary_frame(socket, bit_array.from_string("x"))
  let #(rate_limited_reply, _buffer) = recv_text_message(socket, buffer)
  assert string.contains(rate_limited_reply, "\"type\":\"error\"")
  assert string.contains(rate_limited_reply, "\"code\":\"rate_limited\"")

  tcp_close(socket)
}

/// レート制限中でもバイナリの巨大フレームは `rate_limited` ではなく
/// `frame_too_large` で拒否され、接続が閉じる(#974)。
pub fn ws_closes_after_binary_frame_too_large_while_rate_limited_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(socket, buffer) = handshake(port, 50)

  let buffer = send_and_drain_binary(socket, buffer, 30)

  send_raw_binary_frame(socket, bit_array.from_string(string.repeat("a", 2049)))
  let #(error_reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(error_reply, "\"type\":\"error\"")
  assert string.contains(error_reply, "\"code\":\"frame_too_large\"")

  let assert <<>> = recv_close_frame(socket, buffer)
  let assert Error(_) = tcp_recv(socket, 2000)

  tcp_close(socket)
}

/// バイナリフレームを `count` 件送り、各応答が `binary_frame` エラーであることを
/// 確かめる。レート上限内でだけ使う。
fn send_and_drain_binary(
  socket: TcpSocket,
  buffer: BitArray,
  count: Int,
) -> BitArray {
  case count {
    0 -> buffer
    _ -> {
      send_raw_binary_frame(socket, bit_array.from_string("x"))
      let #(reply, buffer) = recv_text_message(socket, buffer)
      assert string.contains(reply, "\"type\":\"error\"")
      assert string.contains(reply, "\"code\":\"binary_frame\"")
      send_and_drain_binary(socket, buffer, count - 1)
    }
  }
}

/// `buzz` メッセージを `count` 件送り、応答を1件ずつ読み捨てる。
fn send_and_drain_buzz(
  socket: TcpSocket,
  buffer: BitArray,
  count: Int,
) -> BitArray {
  case count {
    0 -> buffer
    _ -> {
      send_client_message(socket, buzz_message(1))
      let #(_reply, buffer) = recv_text_message(socket, buffer)
      send_and_drain_buzz(socket, buffer, count - 1)
    }
  }
}

/// `Origin` が `Host` と一致しない接続を実HTTP経由で 403 拒否する
/// (CSWSH対策、#124)。`websocket.origin_header_allowed` 自体は
/// `websocket_test.gleam` で純粋関数として検証済みだが、それを呼び出す
/// `upgrade` 関数の配線(実際に 403 レスポンスが返ること)は、この
/// テストが無いと検知できなかった（#430）。
pub fn ws_rejects_origin_mismatch_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let socket = connect_with_retry(port, 50)

  let key = ws.make_client_key()
  let request =
    "GET /ws HTTP/1.1\r\n"
    <> "Host: 127.0.0.1:"
    <> int.to_string(port)
    <> "\r\n"
    <> "Upgrade: websocket\r\n"
    <> "Connection: Upgrade\r\n"
    <> "Sec-WebSocket-Key: "
    <> key
    <> "\r\n"
    <> "Sec-WebSocket-Version: 13\r\n"
    <> "Origin: https://evil.example\r\n"
    <> "\r\n"
  let assert Ok(Nil) = tcp_send(socket, bit_array.from_string(request))

  let #(header_text, _leftover) = read_response_headers(socket, <<>>)
  assert string.starts_with(header_text, "HTTP/1.1 403")

  tcp_close(socket)
}

/// `Host` ヘッダの ESC と折り返し（CR LF + 空白）は、実ソケットで受けると
/// `req.host` に残る。ログへ出す前に `sanitize_for_log` が要る根拠（#1027）。
pub fn host_header_control_bytes_reach_req_host_test() {
  let seen_host = process.new_subject()
  let bound_port = process.new_subject()
  let assert Ok(_) =
    fn(req: Request(Connection)) {
      process.send(seen_host, req.host)
      response.new(403)
      |> response.set_body(mist.Bytes(bytes_tree.new()))
    }
    |> mist.new
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _ip_address) {
      process.send(bound_port, port)
    })
    |> mist.start
  let assert Ok(port) = process.receive(bound_port, 1000)
  let socket = connect_with_retry(port, 50)
  let request = "GET /ws HTTP/1.1\r\nHost: a\u{1b}b\r\n c\r\n\r\n"
  let assert Ok(Nil) = tcp_send(socket, bit_array.from_string(request))

  let assert Ok(host) = process.receive(seen_host, 2000)
  assert string.contains(host, "\u{1b}")
  assert string.contains(host, "\r\n")
  let sanitized = ws_guard.sanitize_for_log(host)
  assert !string.contains(sanitized, "\u{1b}")
  assert !string.contains(sanitized, "\r")
  assert !string.contains(sanitized, "\n")
  tcp_close(socket)
}

/// `/ws` へ生ソケットで接続し、RFC 6455 ハンドシェイクを成立させる。
/// サーバはまだ listen していないことがあるので、接続自体もリトライする。
/// permessage-deflate を申し出ても受け入れない（#940）。受け入れると圧縮
/// フレームがサイズ上限の判定前に全量展開される。
pub fn ws_handshake_does_not_accept_permessage_deflate_test() {
  let port = start_buzzer_server()
  let socket = connect_with_retry(port, 50)
  let request =
    "GET /ws HTTP/1.1\r\n"
    <> "Host: 127.0.0.1:"
    <> int.to_string(port)
    <> "\r\n"
    <> "Upgrade: websocket\r\n"
    <> "Connection: Upgrade\r\n"
    <> "Sec-WebSocket-Key: "
    <> ws.make_client_key()
    <> "\r\n"
    <> "Sec-WebSocket-Version: 13\r\n"
    <> "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n"
    <> "\r\n"
  let assert Ok(Nil) = tcp_send(socket, bit_array.from_string(request))

  let #(header_text, _leftover) = read_response_headers(socket, <<>>)
  assert string.starts_with(header_text, "HTTP/1.1 101")
  assert !string.contains(
    string.lowercase(header_text),
    "sec-websocket-extensions",
  )
  tcp_close(socket)
}

fn handshake(port: Int, attempts_remaining: Int) -> #(TcpSocket, BitArray) {
  upgrade(connect_with_retry(port, attempts_remaining), port)
}

/// `/ws` へ生ソケットで接続する（ハンドシェイクは行わない）。サーバはまだ
/// listen していないことがあるので、接続自体をリトライする。
fn connect_with_retry(port: Int, attempts_remaining: Int) -> TcpSocket {
  case tcp_connect(port), attempts_remaining {
    Ok(socket), _ -> socket
    Error(_), 0 -> panic as "サーバが期限内に listen しなかった"
    Error(_), _ -> {
      process.sleep(20)
      connect_with_retry(port, attempts_remaining - 1)
    }
  }
}

fn upgrade(socket: TcpSocket, port: Int) -> #(TcpSocket, BitArray) {
  let key = ws.make_client_key()
  let request =
    "GET /ws HTTP/1.1\r\n"
    <> "Host: 127.0.0.1:"
    <> int.to_string(port)
    <> "\r\n"
    <> "Upgrade: websocket\r\n"
    <> "Connection: Upgrade\r\n"
    <> "Sec-WebSocket-Key: "
    <> key
    <> "\r\n"
    <> "Sec-WebSocket-Version: 13\r\n"
    <> "\r\n"
  let assert Ok(Nil) = tcp_send(socket, bit_array.from_string(request))

  let #(header_text, leftover) = read_response_headers(socket, <<>>)
  assert string.starts_with(header_text, "HTTP/1.1 101")
  let expected_accept =
    "sec-websocket-accept: " <> string.lowercase(ws.parse_websocket_key(key))
  assert string.contains(string.lowercase(header_text), expected_accept)

  #(socket, leftover)
}

/// `\r\n\r\n` (ヘッダ終端) が現れるまで読み続け、ヘッダ本文と、それ以降に
/// 一緒に届いてしまったバイト列(まだ読んでいない WS フレームの先頭)を分ける。
fn read_response_headers(
  socket: TcpSocket,
  acc: BitArray,
) -> #(String, BitArray) {
  let assert Ok(acc_text) = bit_array.to_string(acc)
  case string.split_once(acc_text, "\r\n\r\n") {
    Ok(#(header_text, rest)) -> #(header_text, bit_array.from_string(rest))
    Error(Nil) -> {
      let assert Ok(chunk) = tcp_recv(socket, 2000)
      read_response_headers(socket, <<acc:bits, chunk:bits>>)
    }
  }
}

fn join_message(room_id: String, display_name: String) -> json.Json {
  json.object([
    #("type", json.string("join")),
    #("v", json.int(2)),
    #("room_id", json.string(room_id)),
    #("display_name", json.string(display_name)),
  ])
}

fn create_message(display_name: String) -> json.Json {
  json.object([
    #("type", json.string("create")),
    #("v", json.int(2)),
    #("display_name", json.string(display_name)),
  ])
}

fn buzz_message(round_id: Int) -> json.Json {
  json.object([
    #("type", json.string("buzz")),
    #("round_id", json.int(round_id)),
  ])
}

fn reset_message(round_id: Int) -> json.Json {
  json.object([
    #("type", json.string("next_question")),
    #("round_id", json.int(round_id)),
  ])
}

fn with_request_id(
  message_type: String,
  round_id: Int,
  request_id: String,
) -> json.Json {
  json.object([
    #("type", json.string(message_type)),
    #("round_id", json.int(round_id)),
    #("request_id", json.string(request_id)),
  ])
}

fn send_client_message(socket: TcpSocket, body: json.Json) -> Nil {
  send_raw_text_frame(socket, json.to_string(body))
}

/// Reads until a WebSocket close frame (RFC 6455 §5.5.1) is decoded, then
/// returns whatever bytes followed it (normally none).
fn recv_close_frame(socket: TcpSocket, buffer: BitArray) -> BitArray {
  let #(_reason, rest) = recv_close_reason(socket, buffer)
  rest
}

/// `recv_close_frame` と同じだが、close frame の code/reason も返す(#567)。
fn recv_close_reason(
  socket: TcpSocket,
  buffer: BitArray,
) -> #(ws.CloseReason, BitArray) {
  case ws.decode_frame(buffer, None) {
    Ok(#(ws.Complete(ws.Control(ws.CloseFrame(reason))), rest)) -> #(
      reason,
      rest,
    )
    Ok(#(_, _)) -> panic as "close frame を期待したが別のフレームを受信した"
    Error(_) -> {
      let assert Ok(chunk) = tcp_recv(socket, 2000)
      recv_close_reason(socket, <<buffer:bits, chunk:bits>>)
    }
  }
}

/// `frame_size_outcome` only inspects byte size, so an oversized frame does
/// not need to be valid JSON.
fn send_raw_text_frame(socket: TcpSocket, text: String) -> Nil {
  let mask = crypto.strong_random_bytes(4)
  let frame = ws.encode_text_frame(text, None, Some(mask))
  let assert Ok(Nil) = tcp_send(socket, bytes_tree.to_bit_array(frame))
  Nil
}

/// `send_raw_text_frame` と同じ理由・実装だが、`mist.Binary` 分岐を通す
/// バイナリフレームを送る(#500)。
fn send_raw_binary_frame(socket: TcpSocket, data: BitArray) -> Nil {
  let mask = crypto.strong_random_bytes(4)
  let frame = ws.encode_binary_frame(data, None, Some(mask))
  let assert Ok(Nil) = tcp_send(socket, bytes_tree.to_bit_array(frame))
  Nil
}

/// 1件のテキストフレームを読み、その本文と、まだ消費していない残りバイト列
/// (次のフレームの先頭)を返す。サーバ→クライアントのフレームは RFC 6455 上
/// マスクされない。
fn recv_text_message(
  socket: TcpSocket,
  buffer: BitArray,
) -> #(String, BitArray) {
  case ws.decode_frame(buffer, None) {
    Ok(#(ws.Complete(ws.Data(ws.TextFrame(payload))), rest)) -> {
      let assert Ok(text) = bit_array.to_string(payload)
      #(text, rest)
    }
    Ok(#(_, _)) -> panic as "予期しない WebSocket フレーム種別を受信した"
    Error(_) -> {
      let assert Ok(chunk) = tcp_recv(socket, 2000)
      recv_text_message(socket, <<buffer:bits, chunk:bits>>)
    }
  }
}

/// ハートビート間隔（実時間では30秒）を差し替えたサーバを起動し、実ポートを返す。
/// 短い間隔にすることで、keepalive ping による延命（#764）などを gleeunit の
/// テスト時間上限（約50秒）内で検証できる（#613）。
fn start_server_with_heartbeat_interval(interval_ms: Int) -> Int {
  let assert Ok(registry_started) = registry.start()
  let registry_subject = registry_started.data
  let bound_port = process.new_subject()
  let assert Ok(_) =
    fn(req: Request(Connection)) {
      websocket.upgrade_with_heartbeat_interval(
        req,
        registry_subject,
        interval_ms,
      )
    }
    |> mist.new
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _ip_address) {
      process.send(bound_port, port)
    })
    |> mist.start
  let assert Ok(port) = process.receive(bound_port, 1000)
  port
}

/// join だけして以後は何も操作しない接続でも、keepalive `ping` を送り続ける限り
/// ハートビートで切断されず、そのつど `pong` が返る（#764）。
///
/// 間隔は300ms。Alice は5窓分（1.5秒）の間、100msごとの `ping` 以外は何も
/// 送らない。`ping` が生存の根拠にならなければ2回目の tick（600ms）で閉じられる。
pub fn ws_ping_keeps_silent_connection_alive_test() {
  let port = start_server_with_heartbeat_interval(300)
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(_, alice_buffer) = create_and_drain(alice, alice_buffer, "Alice")

  let _buffer = ping_n_times(alice, alice_buffer, 16)

  tcp_close(alice)
}

/// 他参加者の操作による room 配信だけでは延命されない（#764。#581 の
/// 「room 配信で延命」を廃止）。応答しない接続が他参加者の活動で永久に残らない。
///
/// Bob が100msごとに `reset` を送り続け、Alice は何も送らない。Alice は
/// 配信を受け取りつつ、2回目の tick で `idle_timeout` で閉じられる。
pub fn ws_room_broadcast_does_not_keep_silent_connection_alive_test() {
  let port = start_server_with_heartbeat_interval(300)
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)
  // 次の問題を送れるのは司会だけなので、Bob が部屋を作る（#768）。
  let #(room_code, _bob_buffer) = create_and_drain(bob, bob_buffer, "Bob")
  let alice_buffer =
    join_room_and_drain(alice, alice_buffer, room_code, "Alice")

  send_resets(bob, 10)

  let #(reason, _rest) = recv_until_close(alice, alice_buffer)
  assert reason
    == ws.CustomCloseReason(4000, bit_array.from_string("idle_timeout"))
  tcp_close(alice)
  tcp_close(bob)
}

/// 上限までの `ping` は通常操作のレート枠（窓あたり30件）を消費しない（#764）。
/// 未参加の接続で4回 `ping` した後でも、`reset`（`not_joined` で拒否される）を
/// 30回受け付け、31回目で初めて `rate_limited` になる。
pub fn ws_pings_do_not_consume_message_rate_budget_test() {
  let port = start_server_with_heartbeat_interval(30_000)
  let #(socket, buffer) = handshake(port, 50)

  let buffer = ping_n_times_without_delay(socket, buffer, 4)
  let buffer = reset_n_times_expecting(socket, buffer, 30, "not_joined")
  send_client_message(socket, reset_message(1))
  let #(reply, _buffer) = recv_text_message(socket, buffer)
  assert string.contains(reply, "\"code\":\"rate_limited\"")
  tcp_close(socket)
}

/// 通常操作で枠を使い切った後でも、無料枠の `ping` 4回は `pong` を返し、
/// 5回目は `rate_limited` になる（#934）。
pub fn ws_free_pings_pass_after_budget_is_used_up_test() {
  let port = start_server_with_heartbeat_interval(30_000)
  let #(socket, buffer) = handshake(port, 50)

  let buffer = reset_n_times_expecting(socket, buffer, 30, "not_joined")
  let buffer = ping_n_times_without_delay(socket, buffer, 4)
  send_client_message(socket, json.object([#("type", json.string("ping"))]))
  let #(reply, _buffer) = recv_text_message(socket, buffer)
  assert string.contains(reply, "\"code\":\"rate_limited\"")
  tcp_close(socket)
}

/// 無料枠を超えた `ping` は通常のメッセージとして数えられ、`ping` の大量送信も
/// `rate_limited` に行き着く（#764）。無料4回 + 計数30回の34回は `pong`、35回目が拒否。
pub fn ws_ping_flood_is_rate_limited_test() {
  let port = start_server_with_heartbeat_interval(30_000)
  let #(socket, buffer) = handshake(port, 50)

  let buffer = ping_n_times_without_delay(socket, buffer, 34)
  send_client_message(socket, json.object([#("type", json.string("ping"))]))
  let #(reply, _buffer) = recv_text_message(socket, buffer)
  assert string.contains(reply, "\"code\":\"rate_limited\"")
  tcp_close(socket)
}

/// 100msごとに `ping` を送り、`pong` が返ることを確かめる。
fn ping_n_times(socket: TcpSocket, buffer: BitArray, count: Int) -> BitArray {
  case count {
    0 -> buffer
    _ -> {
      process.sleep(100)
      let buffer = ping_n_times_without_delay(socket, buffer, 1)
      ping_n_times(socket, buffer, count - 1)
    }
  }
}

fn ping_n_times_without_delay(
  socket: TcpSocket,
  buffer: BitArray,
  count: Int,
) -> BitArray {
  case count {
    0 -> buffer
    _ -> {
      send_client_message(socket, json.object([#("type", json.string("ping"))]))
      let #(reply, buffer) = recv_text_message(socket, buffer)
      assert reply == "{\"type\":\"pong\"}"
      ping_n_times_without_delay(socket, buffer, count - 1)
    }
  }
}

fn reset_n_times_expecting(
  socket: TcpSocket,
  buffer: BitArray,
  count: Int,
  expected_code: String,
) -> BitArray {
  case count {
    0 -> buffer
    _ -> {
      send_client_message(socket, reset_message(1))
      let #(reply, buffer) = recv_text_message(socket, buffer)
      assert string.contains(reply, "\"code\":\"" <> expected_code <> "\"")
      reset_n_times_expecting(socket, buffer, count - 1, expected_code)
    }
  }
}

/// `sender` が100msごとに `reset` を `count` 回送る。返信は読まない。
/// 毎回その時点の round を指定し、全ての reset が受理されて配信されるようにする。
fn send_resets(sender: TcpSocket, count: Int) -> Nil {
  send_resets_from_round(sender, 1, count)
}

fn send_resets_from_round(sender: TcpSocket, round_id: Int, count: Int) -> Nil {
  case count {
    0 -> Nil
    _ -> {
      process.sleep(100)
      send_client_message(sender, reset_message(round_id))
      send_resets_from_round(sender, round_id + 1, count - 1)
    }
  }
}

/// close frame が来るまでテキストフレームを読み捨て、その理由を返す。
fn recv_until_close(
  socket: TcpSocket,
  buffer: BitArray,
) -> #(ws.CloseReason, BitArray) {
  case ws.decode_frame(buffer, None) {
    Ok(#(ws.Complete(ws.Control(ws.CloseFrame(reason))), rest)) -> #(
      reason,
      rest,
    )
    Ok(#(_, rest)) -> recv_until_close(socket, rest)
    Error(_) -> {
      let assert Ok(chunk) = tcp_recv(socket, 2000)
      recv_until_close(socket, <<buffer:bits, chunk:bits>>)
    }
  }
}

/// 対照実験。何も送らず、room 配信も無い接続は、同じ間隔設定で
/// 2回目の tick に閉じられる。これが成り立つから、ping のテストが「延命された」
/// ことを意味する（間隔の差し替えが効いている証拠にもなる）。
pub fn ws_silent_connection_without_broadcast_times_out_test() {
  let port = start_server_with_heartbeat_interval(300)
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(_, alice_buffer) = create_and_drain(alice, alice_buffer, "Alice")

  let #(reason, _rest) = recv_close_reason(alice, alice_buffer)
  assert reason
    == ws.CustomCloseReason(4000, bit_array.from_string("idle_timeout"))
  tcp_close(alice)
}

/// 司会が受付を開く（#768）。受理の配信と直接応答の2通を読み捨てる。
fn host_opens(host: TcpSocket, buffer: BitArray, round_id: Int) -> BitArray {
  send_client_message(
    host,
    json.object([
      #("type", json.string("open")),
      #("round_id", json.int(round_id)),
    ]),
  )
  let #(first, buffer) = recv_text_message(host, buffer)
  assert string.contains(first, "\"type\":\"phase_changed\"")
  let #(_second, buffer) = recv_text_message(host, buffer)
  buffer
}

/// 部屋を作って参加し、発行された部屋コードを返す（#767）。
fn create_and_drain(
  socket: TcpSocket,
  buffer: BitArray,
  display_name: String,
) -> #(String, BitArray) {
  send_client_message(socket, create_message(display_name))
  let #(reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(reply, "\"type\":\"state\"")
  #(string_field(reply, "room_id"), buffer)
}

/// 同じ変更は直接応答と配信の両方で届くが、どちらも同じ revision を持つ。
/// 他の参加者にも同じ revision で届く（#765）。
///
/// 配信は応答より前に room actor から送られているので、接続は応答の前に
/// 溜まった配信を送る（`flush_queued_broadcasts`）。応答が古い配信を
/// 追い越すとクライアントには欠番に見え、無駄な sync が起きるため。
pub fn ws_reply_and_broadcast_carry_the_same_revision_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)
  let #(room_code, alice_buffer) =
    create_and_drain(alice, alice_buffer, "Alice")
  let bob_buffer = join_room_and_drain(bob, bob_buffer, room_code, "Bob")
  let #(joined, alice_buffer) = recv_text_message(alice, alice_buffer)
  assert string.contains(joined, "\"type\":\"participant_joined\"")
  assert string.contains(joined, "\"revision\":2")
  let alice_buffer = host_opens(alice, alice_buffer, 1)
  let #(_opened, bob_buffer) = recv_text_message(bob, bob_buffer)

  send_client_message(bob, with_request_id("buzz", 1, "b1"))
  let #(broadcast_copy, bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.starts_with(broadcast_copy, "{\"type\":\"buzz_accepted\"")
  assert string.contains(broadcast_copy, "\"revision\":4")
  let #(reply, _bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.starts_with(reply, "{\"type\":\"reply\",\"request_id\":\"b1\"")
  assert string.contains(reply, "\"type\":\"buzz_accepted\"")
  assert string.contains(reply, "\"revision\":4")
  let #(seen_by_alice, _alice_buffer) = recv_text_message(alice, alice_buffer)
  assert seen_by_alice == broadcast_copy

  tcp_close(alice)
  tcp_close(bob)
}

/// 同じ round を2人が続けて reset しても新しい round は1つだけ始まり、
/// 後の reset は `stale_round` で拒否されて配信されない（#765）。
pub fn ws_second_reset_of_the_same_round_is_stale_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(_, alice_buffer) = create_and_drain(alice, alice_buffer, "Alice")

  send_client_message(alice, with_request_id("next_question", 1, "r1"))
  let #(_broadcast_copy, alice_buffer) = recv_text_message(alice, alice_buffer)
  let #(first, alice_buffer) = recv_text_message(alice, alice_buffer)
  assert string.contains(first, "\"request_id\":\"r1\"")
  assert string.contains(first, "\"round_id\":2")

  send_client_message(alice, with_request_id("next_question", 1, "r2"))
  let #(second, alice_buffer) = recv_text_message(alice, alice_buffer)
  assert string.contains(second, "\"request_id\":\"r2\"")
  assert string.contains(second, "\"code\":\"stale_round\"")

  // 司会は押せない（#768）。古い round への buzz の拒否は room_test で確かめる。
  send_client_message(alice, with_request_id("buzz", 1, "b1"))
  let #(host_buzz, alice_buffer) = recv_text_message(alice, alice_buffer)
  assert string.contains(host_buzz, "\"request_id\":\"b1\"")
  assert string.contains(host_buzz, "\"code\":\"forbidden\"")

  // 拒否は revision を進めない: sync の state は reset 後の revision 2 のまま。
  send_client_message(alice, json.object([#("type", json.string("sync"))]))
  let #(state, _alice_buffer) = recv_text_message(alice, alice_buffer)
  assert string.contains(state, "\"type\":\"state\"")
  assert string.contains(state, "\"round_id\":2")
  assert string.contains(state, "\"revision\":2")

  tcp_close(alice)
}

/// 旧版（`v` の無い join）のクライアントは `client_outdated` を受け取り、
/// 接続が閉じられる（#765, ADR 0010）。黙って旧形式のまま動かさない。
pub fn ws_closes_outdated_client_test() {
  let assert Ok(#(port, _)) = gleamroom.start_on_ephemeral_port()
  let #(socket, buffer) = handshake(port, 50)

  send_client_message(
    socket,
    json.object([
      #("type", json.string("join")),
      #("room_id", json.string("OLD1")),
      #("display_name", json.string("Alice")),
    ]),
  )
  let #(reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(reply, "\"code\":\"client_outdated\"")
  let assert <<>> = recv_close_frame(socket, buffer)
  let assert Error(_) = tcp_recv(socket, 2000)
  tcp_close(socket)
}

fn join_room_and_drain(
  socket: TcpSocket,
  buffer: BitArray,
  room_id: String,
  display_name: String,
) -> BitArray {
  send_client_message(socket, join_message(room_id, display_name))
  let #(join_reply, buffer) = recv_text_message(socket, buffer)
  assert string.contains(join_reply, "\"type\":\"state\"")
  buffer
}

/// 他参加者の変更の配信が接続に溜まっている間に自分の操作の応答が返っても、
/// 応答が古い配信を追い越さない（#765）。revision の順に届く。
///
/// room actor を止めてから Bob の buzz と Alice の reset をこの順に積み、
/// 再開する。Alice の接続は reset の応答待ちで止まっているので、先に処理される
/// Bob の buzz の配信（revision 3）は必ず Alice の接続のメールボックスに溜まり、
/// その後に reset の応答（revision 4）が届く。
pub fn ws_reply_does_not_overtake_queued_broadcasts_test() {
  let assert Ok(registry_started) = registry.start()
  let registry_subject = registry_started.data
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_subject,
      poker_registry_started.data,
    )
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)
  let #(room_code, alice_buffer) =
    create_and_drain(alice, alice_buffer, "Alice")
  let bob_buffer = join_room_and_drain(bob, bob_buffer, room_code, "Bob")
  let #(joined, alice_buffer) = recv_text_message(alice, alice_buffer)
  assert string.contains(joined, "\"revision\":2")
  let alice_buffer = host_opens(alice, alice_buffer, 1)
  let #(_opened, _bob_buffer) = recv_text_message(bob, bob_buffer)

  let assert Ok(room_subject) =
    registry.find(registry_subject, registry.room_id(room_code))
  let assert Ok(room_pid) = process.subject_owner(room_subject)
  suspend_process(room_pid)
  send_client_message(bob, with_request_id("buzz", 1, "b1"))
  wait_for_queue(room_pid, 1, "Bob の buzz が room に届く")
  send_client_message(alice, with_request_id("next_question", 1, "r1"))
  wait_for_queue(room_pid, 2, "Alice の reset が room に届く")
  resume_process(room_pid)

  // buzz の配信(4)、次の問題の配信コピー(5)、その応答(5) の順。
  assert collect_revisions(alice, alice_buffer, 3, []) == [4, 5, 5]
  tcp_close(alice)
  tcp_close(bob)
}

/// sync の state を取得した直後に別接続の変更が受理されても、古い state が
/// 新しい配信の後から届いて表示を巻き戻さない（#765）。
///
/// room actor を止めて Alice の sync と Bob の reset をこの順に積み、さらに
/// Alice の接続プロセスも止めてから room を再開する。Alice の接続には
/// state(revision 2) の応答と reset の配信(revision 3) が両方溜まった状態で
/// 再開されるので、送る順序の誤りが必ず表に出る。
pub fn ws_sync_state_is_sent_before_newer_queued_broadcasts_test() {
  let assert Ok(registry_started) = registry.start()
  let registry_subject = registry_started.data
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_subject,
      poker_registry_started.data,
    )
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)
  // 次の問題に進められるのは司会だけなので、Bob が部屋を作る（#768）。
  let #(room_code, bob_buffer) = create_and_drain(bob, bob_buffer, "Bob")
  let assert Ok(room_subject) =
    registry.find(registry_subject, registry.room_id(room_code))
  let assert Ok(room_pid) = process.subject_owner(room_subject)
  // この時点で room が監視しているのは Bob の接続だけ。
  let assert [bob_connection] = monitored_pids(room_pid)
  let alice_buffer =
    join_room_and_drain(alice, alice_buffer, room_code, "Alice")
  let assert [alice_connection] =
    list.filter(monitored_pids(room_pid), fn(pid) { pid != bob_connection })
  let #(joined, _bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.contains(joined, "\"revision\":2")

  suspend_process(room_pid)
  send_client_message(alice, json.object([#("type", json.string("sync"))]))
  wait_for_queue(room_pid, 1, "Alice の sync が room に届く")
  send_client_message(bob, with_request_id("next_question", 1, "r1"))
  wait_for_queue(room_pid, 2, "Bob の reset が room に届く")
  suspend_process(alice_connection)
  resume_process(room_pid)
  wait.until(
    fn() { message_queue_len(alice_connection) >= 2 },
    "state の応答と reset の配信が Alice の接続に溜まる",
  )
  resume_process(alice_connection)

  assert collect_revisions(alice, alice_buffer, 2, []) == [2, 3]
  tcp_close(alice)
  tcp_close(bob)
}

/// `count` 件のメッセージを読み、各メッセージ（reply は中身）の revision を
/// 受信順に返す。
fn collect_revisions(
  socket: TcpSocket,
  buffer: BitArray,
  count: Int,
  acc: List(Int),
) -> List(Int) {
  case count {
    0 -> list.reverse(acc)
    _ -> {
      let #(text, buffer) = recv_text_message(socket, buffer)
      let assert Ok(revision) =
        json.parse(text, {
          use revision <- decode.optional_field("revision", -1, decode.int)
          use nested <- decode.optional_field(
            "result",
            -1,
            decode.at(["revision"], decode.int),
          )
          decode.success(int.max(revision, nested))
        })
      collect_revisions(socket, buffer, count - 1, [revision, ..acc])
    }
  }
}

// --- #766: 短時間の切断からの復帰（実ソケット） ------------------------------

fn start_buzzer_server() -> Int {
  let assert Ok(registry_started) = registry.start()
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_started.data,
      poker_registry_started.data,
    )
  port
}

fn string_field(text: String, name: String) -> String {
  let assert Ok(value) =
    json.parse(text, {
      use value <- decode.field(name, decode.string)
      decode.success(value)
    })
  value
}

fn resume_message(room_id: String, instance_id: String, token: String) {
  json.object([
    #("type", json.string("resume")),
    #("v", json.int(2)),
    #("room_id", json.string(room_id)),
    #("room_instance_id", json.string(instance_id)),
    #("resume_token", json.string(token)),
  ])
}

/// 部屋を作って参加し、state の (room_id, resume_token, room_instance_id,
/// self_id) を返す。
fn create_for_resume(
  socket: TcpSocket,
  buffer: BitArray,
  name: String,
) -> #(String, String, String, String, BitArray) {
  send_client_message(socket, create_message(name))
  let #(state, buffer) = recv_text_message(socket, buffer)
  assert string.contains(state, "\"type\":\"state\"")
  #(
    string_field(state, "room_id"),
    string_field(state, "resume_token"),
    string_field(state, "room_instance_id"),
    string_field(state, "self_id"),
    buffer,
  )
}

pub fn ws_resume_keeps_the_participant_and_their_buzz_test() {
  let port = start_buzzer_server()
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)
  // Bob が司会として部屋を作って受付を開き、Alice が参加者として押す（#768）。
  let #(room_code, bob_buffer) = create_and_drain(bob, bob_buffer, "Bob")
  send_client_message(alice, join_message(room_code, "Alice"))
  let #(joined_state, alice_buffer) = recv_text_message(alice, alice_buffer)
  let token = string_field(joined_state, "resume_token")
  let instance = string_field(joined_state, "room_instance_id")
  let alice_id = string_field(joined_state, "self_id")
  let #(_joined, bob_buffer) = recv_text_message(bob, bob_buffer)
  let bob_buffer = host_opens(bob, bob_buffer, 1)
  let #(_opened, alice_buffer) = recv_text_message(alice, alice_buffer)

  send_client_message(alice, with_request_id("buzz", 1, "b1"))
  let #(_, alice_buffer) = recv_text_message(alice, alice_buffer)
  let #(_, _alice_buffer) = recv_text_message(alice, alice_buffer)
  let #(bob_seen_buzz, bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.contains(bob_seen_buzz, "\"type\":\"buzz_accepted\"")

  // 一時切断。Bob には「切断中」として見える（退出ではない）。
  tcp_close(alice)
  let #(disconnected, bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.contains(disconnected, "\"type\":\"participant_disconnected\"")
  assert string_field(disconnected, "participant_id") == alice_id

  // 新しい接続で同じ参加者として戻る。
  let #(again, again_buffer) = handshake(port, 50)
  send_client_message(again, resume_message(room_code, instance, token))
  let #(state, again_buffer) = recv_text_message(again, again_buffer)
  assert string.contains(state, "\"type\":\"state\"")
  assert string_field(state, "self_id") == alice_id
  // token は join の応答でだけ渡す。
  assert !string.contains(state, "resume_token")
  assert string.contains(
    state,
    "\"buzzes\":[{\"participant_id\":\"" <> alice_id,
  )
  let #(reconnected, _bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.contains(reconnected, "\"type\":\"participant_reconnected\"")
  // Bob が受け取った通知に token は含まれない。
  assert !string.contains(bob_seen_buzz <> disconnected <> reconnected, token)

  // 押下済みは引き継がれている。
  send_client_message(again, with_request_id("buzz", 1, "b2"))
  let #(reply, _) = recv_text_message(again, again_buffer)
  assert string.contains(reply, "\"code\":\"already_buzzed\"")
  tcp_close(again)
  tcp_close(bob)
}

pub fn ws_a_second_resume_replaces_the_older_connection_test() {
  let port = start_buzzer_server()
  let #(first, first_buffer) = handshake(port, 50)
  let #(room_code, token, instance, alice_id, first_buffer) =
    create_for_resume(first, first_buffer, "Alice")

  let #(second, second_buffer) = handshake(port, 50)
  send_client_message(second, resume_message(room_code, instance, token))
  let #(state, _) = recv_text_message(second, second_buffer)
  assert string_field(state, "self_id") == alice_id

  let #(replaced, first_buffer) = recv_text_message(first, first_buffer)
  assert string.contains(replaced, "\"code\":\"session_replaced\"")
  let assert <<>> = recv_close_frame(first, first_buffer)
  tcp_close(first)
  tcp_close(second)
}

pub fn ws_resume_rejections_name_the_reason_test() {
  let port = start_buzzer_server()
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(room_code, token, instance, _, alice_buffer) =
    create_for_resume(alice, alice_buffer, "Alice")

  let #(other, other_buffer) = handshake(port, 50)
  send_client_message(other, resume_message(room_code, "old-instance", token))
  let #(gone, other_buffer) = recv_text_message(other, other_buffer)
  assert string.contains(gone, "\"code\":\"room_gone\"")
  send_client_message(other, resume_message(room_code, instance, "forged"))
  let #(invalid, other_buffer) = recv_text_message(other, other_buffer)
  assert string.contains(invalid, "\"code\":\"invalid_token\"")

  // 明示的に退出すると接続は閉じられ、token は使えなくなる。
  send_client_message(alice, json.object([#("type", json.string("leave"))]))
  let assert <<>> = recv_close_frame(alice, alice_buffer)
  tcp_close(alice)
  send_client_message(other, resume_message(room_code, instance, token))
  let #(expired, _) = recv_text_message(other, other_buffer)
  // 最後の参加者が退出した room は止まるので、世代が違う room_gone になる
  // こともある。どちらでも新規参加の導線になる。
  assert string.contains(expired, "\"code\":\"resume_expired\"")
    || string.contains(expired, "\"code\":\"room_gone\"")
  tcp_close(other)
}

pub fn ws_leave_tells_others_the_participant_left_test() {
  let port = start_buzzer_server()
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)
  let #(room_code, token, instance, alice_id, alice_buffer) =
    create_for_resume(alice, alice_buffer, "Alice")
  let bob_buffer = join_room_and_drain(bob, bob_buffer, room_code, "Bob")
  let #(_joined, alice_buffer) = recv_text_message(alice, alice_buffer)

  send_client_message(
    alice,
    json.object([
      #("type", json.string("leave")),
      #("request_id", json.string("l1")),
    ]),
  )
  // 成立の応答が、close より先に届く（#810）。
  let #(confirmed, alice_buffer) = recv_text_message(alice, alice_buffer)
  // test/client の confirmLeave が組み立てる形と同じ。
  assert confirmed
    == "{\"type\":\"reply\",\"request_id\":\"l1\",\"result\":{\"type\":\"left\"}}"
  let assert <<>> = recv_close_frame(alice, alice_buffer)
  let #(left, _) = recv_text_message(bob, bob_buffer)
  assert string.contains(left, "\"type\":\"participant_left\"")
  assert string_field(left, "participant_id") == alice_id
  tcp_close(alice)

  // Bob が残っているので room は生きており、退出者の token は期限切れ。
  let #(other, other_buffer) = handshake(port, 50)
  send_client_message(other, resume_message(room_code, instance, token))
  let #(expired, _) = recv_text_message(other, other_buffer)
  assert string.contains(expired, "\"code\":\"resume_expired\"")
  tcp_close(other)
  tcp_close(bob)
}

// --- #767: 部屋の作成と招待（実ソケット） ------------------------------------

/// 招待（部屋コード）から入った参加者は司会 token も部屋コードの発行も
/// 受け取らない。作成者の token は他の参加者への配信に出ない。
pub fn ws_invite_join_gets_no_host_capability_test() {
  let port = start_buzzer_server()
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)
  send_client_message(alice, create_message("Alice"))
  let #(created, alice_buffer) = recv_text_message(alice, alice_buffer)
  let room_code = string_field(created, "room_id")
  let host_token = string_field(created, "host_token")
  let resume_token = string_field(created, "resume_token")

  send_client_message(bob, join_message(room_code, "Bob"))
  let #(joined, _bob_buffer) = recv_text_message(bob, bob_buffer)
  assert string.contains(joined, "\"type\":\"state\"")
  assert string.contains(joined, "\"resume_token\"")
  assert !string.contains(joined, "\"host_token\"")
  assert !string.contains(joined, "\"room_id\"")
  assert !string.contains(joined, host_token)
  assert !string.contains(joined, resume_token)

  let #(seen_by_alice, _alice_buffer) = recv_text_message(alice, alice_buffer)
  assert string.contains(seen_by_alice, "\"type\":\"participant_joined\"")
  assert !string.contains(seen_by_alice, "token")
  tcp_close(alice)
  tcp_close(bob)
}

/// 無いコードへの join は部屋を作らずに `room_not_found` を返し、同じ接続は
/// 生きている。resume は `room_gone` になる。
pub fn ws_unknown_room_code_is_not_created_test() {
  let assert Ok(registry_started) = registry.start()
  let registry_subject = registry_started.data
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_subject,
      poker_registry_started.data,
    )
  let #(socket, buffer) = handshake(port, 50)

  send_client_message(socket, join_message("GONE23", "Alice"))
  let #(not_found, buffer) = recv_text_message(socket, buffer)
  assert string.contains(not_found, "\"code\":\"room_not_found\"")
  send_client_message(socket, resume_message("GONE23", "old", "token"))
  let #(gone, buffer) = recv_text_message(socket, buffer)
  assert string.contains(gone, "\"code\":\"room_gone\"")
  let assert Ok(registry.HealthSnapshot(rooms: 0, ..)) =
    registry.health(registry_subject)

  // 接続は維持されているので、そのまま部屋を作れる。
  let #(_, _buffer) = create_and_drain(socket, buffer, "Alice")
  tcp_close(socket)
}

/// 表示名が不正な create は部屋を作らない。
pub fn ws_create_with_an_invalid_name_makes_no_room_test() {
  let assert Ok(registry_started) = registry.start()
  let registry_subject = registry_started.data
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_subject,
      poker_registry_started.data,
    )
  let #(socket, buffer) = handshake(port, 50)

  send_client_message(socket, create_message("   "))
  let #(reply, _buffer) = recv_text_message(socket, buffer)
  assert string.contains(reply, "\"code\":\"invalid_display_name\"")
  let assert Ok(registry.HealthSnapshot(rooms: 0, ..)) =
    registry.health(registry_subject)
  tcp_close(socket)
}

/// 参加済みの接続からの create は `already_joined` で拒否し、部屋を増やさない。
pub fn ws_create_after_joining_is_rejected_test() {
  let assert Ok(registry_started) = registry.start()
  let registry_subject = registry_started.data
  let assert Ok(poker_registry_started) = poker_registry.start()
  let assert Ok(#(port, _)) =
    gleamroom.start_web_only_on_ephemeral_port(
      registry_subject,
      poker_registry_started.data,
    )
  let #(socket, buffer) = handshake(port, 50)
  let #(_, buffer) = create_and_drain(socket, buffer, "Alice")

  send_client_message(socket, create_message("Alice"))
  let #(reply, _buffer) = recv_text_message(socket, buffer)
  assert string.contains(reply, "\"code\":\"already_joined\"")
  let assert Ok(registry.HealthSnapshot(rooms: 1, ..)) =
    registry.health(registry_subject)
  tcp_close(socket)
}

// --- #768: 会場表示と司会の復帰 ---------------------------------------------

/// 会場表示は参加者にならず（self_id が無い）、進行は見えるが操作できない。
pub fn ws_display_watches_but_cannot_act_test() {
  let port = start_buzzer_server()
  let #(host, host_buffer) = handshake(port, 50)
  let #(display, display_buffer) = handshake(port, 50)
  let #(room_code, host_buffer) = create_and_drain(host, host_buffer, "Host")

  send_client_message(
    display,
    json.object([
      #("type", json.string("watch")),
      #("v", json.int(2)),
      #("room_id", json.string(room_code)),
    ]),
  )
  let #(state, display_buffer) = recv_text_message(display, display_buffer)
  assert string.contains(state, "\"type\":\"state\"")
  assert string_field(state, "self_role") == "display"
  assert !string.contains(state, "self_id")
  assert !string.contains(state, "token")

  let _host_buffer = host_opens(host, host_buffer, 1)
  let #(opened, display_buffer) = recv_text_message(display, display_buffer)
  assert string.contains(opened, "\"phase\":\"open\"")

  send_client_message(display, with_request_id("next_question", 1, "d1"))
  let #(rejected, display_buffer) = recv_text_message(display, display_buffer)
  assert string.contains(rejected, "\"request_id\":\"d1\"")
  assert string.contains(rejected, "\"code\":\"forbidden\"")
  send_client_message(display, with_request_id("buzz", 1, "d2"))
  let #(rejected, _display_buffer) = recv_text_message(display, display_buffer)
  assert string.contains(rejected, "\"code\":\"forbidden\"")
  tcp_close(display)
  tcp_close(host)
}

/// 司会は保存した司会 token を resume に添えて、司会として戻る。
pub fn ws_host_resumes_with_the_host_token_test() {
  let port = start_buzzer_server()
  let #(host, host_buffer) = handshake(port, 50)
  send_client_message(host, create_message("Host"))
  let #(created, _host_buffer) = recv_text_message(host, host_buffer)
  let room_code = string_field(created, "room_id")
  let host_token = string_field(created, "host_token")
  let resume_token = string_field(created, "resume_token")
  let instance = string_field(created, "room_instance_id")
  tcp_close(host)

  let #(again, again_buffer) = handshake(port, 50)
  send_client_message(
    again,
    json.object([
      #("type", json.string("resume")),
      #("v", json.int(2)),
      #("room_id", json.string(room_code)),
      #("room_instance_id", json.string(instance)),
      #("resume_token", json.string(resume_token)),
      #("host_token", json.string(host_token)),
    ]),
  )
  let #(state, again_buffer) = recv_text_message(again, again_buffer)
  assert string_field(state, "self_role") == "host"
  // 司会本人の resume には現在の司会 token を付け直す（#768。移譲の
  // host_assigned を取りこぼしても、次の再接続で手元に戻る）。
  assert string_field(state, "host_token") == host_token
  let again_buffer = host_opens(again, again_buffer, 1)
  let _ = again_buffer
  tcp_close(again)
}

/// 司会を移譲すると全員に host_transferred が届き、新しい司会の token は
/// その接続の host_assigned だけに載る（#768、#1007）。
pub fn ws_host_transfer_sends_the_new_token_to_the_new_host_only_test() {
  let port = start_buzzer_server()
  let #(host, host_buffer) = handshake(port, 50)
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(bob, bob_buffer) = handshake(port, 50)

  send_client_message(host, create_message("Host"))
  let #(created, host_buffer) = recv_text_message(host, host_buffer)
  let room_code = string_field(created, "room_id")
  let host_id = string_field(created, "self_id")
  let old_token = string_field(created, "host_token")

  send_client_message(alice, join_message(room_code, "Alice"))
  let #(alice_joined, alice_buffer) = recv_text_message(alice, alice_buffer)
  let alice_id = string_field(alice_joined, "self_id")
  send_client_message(bob, join_message(room_code, "Bob"))
  let #(_, bob_buffer) = recv_text_message(bob, bob_buffer)

  send_client_message(
    host,
    json.object([
      #("type", json.string("transfer_host")),
      #("participant_id", json.string(alice_id)),
    ]),
  )
  // 移譲が actor で処理されたことを確かめてから、各接続の sync を送る。
  // sync の応答より前に、その接続あての通知はすべて届く。
  let #(before_reply, host_buffer) =
    recv_through_type(host, host_buffer, "host_transferred")

  let sync = json.object([#("type", json.string("sync"))])
  send_client_message(alice, sync)
  let #(alice_frames, _) = recv_through_type(alice, alice_buffer, "state")
  send_client_message(host, sync)
  let #(after_reply, _) = recv_through_type(host, host_buffer, "state")
  let host_frames = list.append(before_reply, after_reply)
  send_client_message(bob, sync)
  let #(bob_frames, _) = recv_through_type(bob, bob_buffer, "state")

  list.each([host_frames, alice_frames, bob_frames], fn(frames) {
    // 司会には直接応答と配信の両方で同じ変更が届く（同じ revision）。
    let assert [transferred, ..duplicates] =
      list.filter(frames, has_type(_, "host_transferred"))
    assert list.all(duplicates, fn(frame) { frame == transferred })
    assert string_field(transferred, "from") == host_id
    assert string_field(transferred, "to") == alice_id
  })

  let assert [assigned] =
    list.filter(alice_frames, has_type(_, "host_assigned"))
  let new_token = string_field(assigned, "host_token")
  assert new_token != old_token

  list.each(list.append(host_frames, bob_frames), fn(frame) {
    assert !has_type(frame, "host_assigned")
    assert !string.contains(frame, new_token)
  })
  tcp_close(bob)
  tcp_close(alice)
  tcp_close(host)
}

fn has_type(text: String, message_type: String) -> Bool {
  string.contains(text, "\"type\":\"" <> message_type <> "\"")
}

/// `type` の通知が届くまで読み進め、それを含む全フレームを届いた順で返す。
fn recv_through_type(
  socket: TcpSocket,
  buffer: BitArray,
  message_type: String,
) -> #(List(String), BitArray) {
  let #(text, buffer) = recv_text_message(socket, buffer)
  case has_type(text, message_type) {
    True -> #([text], buffer)
    False -> {
      let #(rest, buffer) = recv_through_type(socket, buffer, message_type)
      #([text, ..rest], buffer)
    }
  }
}

/// 終了後に参加者が退出しても、取り直した state の final_players に残る（#843）。
pub fn ws_finished_state_keeps_the_final_players_after_a_leave_test() {
  let port = start_buzzer_server()
  let #(host, host_buffer) = handshake(port, 50)
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(room_code, host_buffer) = create_and_drain(host, host_buffer, "Host")
  send_client_message(alice, join_message(room_code, "Alice"))
  let #(joined, _alice_buffer) = recv_text_message(alice, alice_buffer)
  let alice_id = string_field(joined, "self_id")

  send_client_message(
    host,
    json.object([#("type", json.string("end_session"))]),
  )
  let #(_, host_buffer) = recv_until_type(host, host_buffer, "phase_changed")
  send_client_message(alice, json.object([#("type", json.string("leave"))]))
  let #(_, host_buffer) = recv_until_type(host, host_buffer, "participant_left")

  send_client_message(host, json.object([#("type", json.string("sync"))]))
  let #(state, _host_buffer) = recv_until_type(host, host_buffer, "state")
  assert string.contains(
    state,
    "\"final_players\":[{\"participant_id\":\""
      <> alice_id
      <> "\",\"display_name\":\"Alice\",\"connected\":true,\"role\":\"player\"}]",
  )
  tcp_close(alice)
  tcp_close(host)
}

/// `type` の通知が届くまで読み進める（間に届く他の通知は読み捨てる）。
fn recv_until_type(
  socket: TcpSocket,
  buffer: BitArray,
  message_type: String,
) -> #(String, BitArray) {
  let #(text, buffer) = recv_text_message(socket, buffer)
  case string.contains(text, "\"type\":\"" <> message_type <> "\"") {
    True -> #(text, buffer)
    False -> recv_until_type(socket, buffer, message_type)
  }
}

/// 司会が回答者を正解と判定すると、全員に judged が届き、あとから見た
/// state の results にも残る。参加者が判定を送っても forbidden（#769）。
pub fn ws_host_judges_the_answerer_and_everyone_sees_the_result_test() {
  let port = start_buzzer_server()
  let #(host, host_buffer) = handshake(port, 50)
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(room_code, host_buffer) = create_and_drain(host, host_buffer, "Host")
  send_client_message(alice, join_message(room_code, "Alice"))
  let #(joined, alice_buffer) = recv_text_message(alice, alice_buffer)
  let alice_id = string_field(joined, "self_id")
  let #(_, host_buffer) =
    recv_until_type(host, host_buffer, "participant_joined")

  let host_buffer = host_opens(host, host_buffer, 1)
  send_client_message(alice, with_request_id("buzz", 1, "b1"))
  let #(_, alice_buffer) = recv_until_type(alice, alice_buffer, "reply")
  let #(buzzed, host_buffer) =
    recv_until_type(host, host_buffer, "buzz_accepted")
  assert string.contains(buzzed, "\"phase\":\"locked\"")

  let judge = fn(id: String, request_id: String) {
    json.object([
      #("type", json.string("judge_correct")),
      #("round_id", json.int(1)),
      #("participant_id", json.string(id)),
      #("request_id", json.string(request_id)),
    ])
  }
  send_client_message(alice, judge(alice_id, "a1"))
  let #(rejected, alice_buffer) = recv_until_type(alice, alice_buffer, "reply")
  assert string.contains(rejected, "\"code\":\"forbidden\"")

  send_client_message(host, judge(alice_id, "h1"))
  let #(reply, _host_buffer) = recv_until_type(host, host_buffer, "reply")
  assert string.contains(reply, "\"type\":\"judged\"")
  assert string.contains(reply, "\"judgment\":\"correct\"")
  let #(seen, alice_buffer) = recv_until_type(alice, alice_buffer, "judged")
  assert string.contains(seen, "\"participant_id\":\"" <> alice_id <> "\"")

  send_client_message(alice, json.object([#("type", json.string("sync"))]))
  let #(state, _alice_buffer) = recv_until_type(alice, alice_buffer, "state")
  assert string.contains(
    state,
    "\"results\":[{\"round_id\":1,\"participant_id\":\""
      <> alice_id
      <> "\",\"display_name\":\"Alice\",\"judgment\":\"correct\"}]",
  )
  tcp_close(alice)
  tcp_close(host)
}

/// 次の問題に進んでから過去の問題の判定を訂正すると、司会への応答と参加者への
/// 通知が一致し、state は現在の問題を保ったまま訂正後の判定を返す（#1009）。
pub fn ws_host_corrects_a_past_result_and_sync_reflects_it_test() {
  let port = start_buzzer_server()
  let #(host, host_buffer) = handshake(port, 50)
  let #(alice, alice_buffer) = handshake(port, 50)
  let #(room_code, host_buffer) = create_and_drain(host, host_buffer, "Host")
  send_client_message(alice, join_message(room_code, "Alice"))
  let #(joined, alice_buffer) = recv_text_message(alice, alice_buffer)
  let alice_id = string_field(joined, "self_id")
  let #(_, host_buffer) =
    recv_until_type(host, host_buffer, "participant_joined")

  let host_buffer = host_opens(host, host_buffer, 1)
  send_client_message(alice, with_request_id("buzz", 1, "b1"))
  let #(_, host_buffer) = recv_until_type(host, host_buffer, "buzz_accepted")
  send_client_message(
    host,
    json.object([
      #("type", json.string("judge_correct")),
      #("round_id", json.int(1)),
      #("participant_id", json.string(alice_id)),
      #("request_id", json.string("h1")),
    ]),
  )
  let #(judged, host_buffer) = recv_until_type(host, host_buffer, "reply")
  assert string.contains(judged, "\"judgment\":\"correct\"")

  send_client_message(host, reset_message(1))
  send_client_message(
    host,
    json.object([
      #("type", json.string("correct_result")),
      #("round_id", json.int(1)),
      #("participant_id", json.string(alice_id)),
      #("judgment", json.string("incorrect")),
      #("request_id", json.string("c1")),
    ]),
  )
  let #(reply, _host_buffer) = recv_until_type(host, host_buffer, "reply")
  let #(corrected, alice_buffer) =
    recv_until_type(alice, alice_buffer, "result_corrected")

  // 応答は参加者に届いた通知をそのまま包む（revision も同じ）。
  assert reply
    == "{\"type\":\"reply\",\"request_id\":\"c1\",\"result\":"
    <> corrected
    <> "}"
  assert string.contains(
    corrected,
    "\"round_id\":1,\"participant_id\":\""
      <> alice_id
      <> "\",\"judgment\":\"incorrect\"}",
  )
  let assert Ok(#(_, after_revision)) =
    string.split_once(corrected, "\"revision\":")
  let assert Ok(#(revision, _)) = string.split_once(after_revision, ",")

  send_client_message(alice, json.object([#("type", json.string("sync"))]))
  let #(state, _alice_buffer) = recv_until_type(alice, alice_buffer, "state")
  assert string.contains(
    state,
    "\"round_id\":2,\"revision\":" <> revision <> ",",
  )
  assert string.contains(
    state,
    "\"results\":[{\"round_id\":1,\"participant_id\":\""
      <> alice_id
      <> "\",\"display_name\":\"Alice\",\"judgment\":\"incorrect\"}]",
  )
  tcp_close(alice)
  tcp_close(host)
}
