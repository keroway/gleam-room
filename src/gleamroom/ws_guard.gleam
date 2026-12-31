import gleam/bit_array
import gleam/crypto
import gleam/erlang/process
import gleam/http/request.{type Request}
import gleam/list
import gleam/option.{Some}
import gleam/string
import gleam/uri
import gleamroom/wire
import mist.{type Connection}

/// アプリ（buzzer / poker）に依存しない WebSocket transport guard 群
/// （duplication-inventory.md 1.5, #588）。`ConnectionState` や room 固有の
/// 型には触れず、ライブな接続なしでユニットテストできる純粋関数と定数だけを
/// 置く。ConnectionState の更新と mist への反映は各 websocket モジュールに残す。
/// tick の間隔であり、かつ検知できる最短のアイドル時間でもある。前回の
/// tick 以降に一度もクライアントからフレームが届かなければ次の tick で
/// 閉じるため、実際に閉じるまでの猶予は 1〜2 回分(30〜60秒)になる。
pub const default_heartbeat_interval_ms = 30_000

/// `Origin` ヘッダを検証する（#124）。Cross-Site WebSocket Hijacking を防ぐため、
/// ブラウザが送る `Origin` はリクエストの `Host` と一致する場合のみ許可する。
///
/// `Origin` ヘッダが無いリクエストは許可する。ブラウザは常に `Origin` を送るが、
/// CLI ツールや自作クライアントのような非ブラウザクライアントは送らないことが
/// あり、MVP は認証を持たないためこれらを区別して弾く根拠が無い（#124 の
/// 未確認事項として残した設計判断）。ここで防ぎたいのは「ブラウザ経由で、
/// 訪問者の意図しないオリジンから接続される」ことに限定する。
pub fn origin_allowed(req: Request(Connection)) -> Bool {
  // `req.host` は IPv6 リテラル(`[::1]:4000`)でコロン分割に巻き込まれうるため、
  // 生の `Host` ヘッダから自前でホスト部を取り出す。無ければ `req.host` に戻す。
  let host = case request.get_header(req, "host") {
    Ok(raw) -> host_part(raw)
    Error(Nil) -> req.host
  }
  origin_header_allowed(request.get_header(req, "origin"), host)
}

/// `Host` ヘッダ値からポートを除いたホスト部を返す。IPv6 リテラルは
/// `uri.parse` が返す形に合わせて角括弧を外す。
pub fn host_part(raw: String) -> String {
  case string.starts_with(raw, "[") {
    True ->
      case string.split_once(raw, "]") {
        Ok(#(inside, _port)) -> string.drop_start(inside, 1)
        Error(Nil) -> raw
      }
    False ->
      case string.split_once(raw, ":") {
        Ok(#(name, _port)) -> name
        Error(Nil) -> raw
      }
  }
}

/// クライアント由来の値をログへ出す前に、制御文字と改行を `?` に置き換える
/// （#1027）。`Host` ヘッダ値は mist / `decode_packet` のどちらも検査しないため、
/// ESC や単独の CR、折り返しの CR LF がそのまま残る。
pub fn sanitize_for_log(value: String) -> String {
  value
  |> string.to_utf_codepoints
  |> list.map(fn(codepoint) {
    case wire.is_control_or_line_break(codepoint) {
      True -> "?"
      False -> string.from_utf_codepoints([codepoint])
    }
  })
  |> string.concat
}

/// `origin_allowed` の本体。`Request(Connection)` に依存しない形へ切り出した
/// のは、ライブな接続なしでユニットテストできるようにするため。
pub fn origin_header_allowed(
  origin_header: Result(String, Nil),
  host: String,
) -> Bool {
  case origin_header {
    Error(Nil) -> True
    Ok(origin) ->
      case uri.parse(origin) {
        Ok(parsed) -> parsed.host == Some(host)
        Error(Nil) -> False
      }
  }
}

/// upgrade の前に `sec-websocket-extensions` を空にして、permessage-deflate を
/// 受け入れないようにする（#940）。mist（gramps）は圧縮フレームを出力上限なしで
/// 展開してからハンドラに渡すため、受け入れると `max_text_frame_bytes` の判定より
/// 前に大きなメモリを確保させられる。
pub fn without_websocket_extensions(req: Request(body)) -> Request(body) {
  request.set_header(req, "sec-websocket-extensions", "")
}

/// ハートビート tick 到達時の判定結果。
pub type HeartbeatOutcome {
  /// 前回の tick 以降、クライアントから何も届かなかった。接続を閉じる。
  HeartbeatTimedOut
  /// 生存を確認できた。次回判定に備えて `active_since_heartbeat` をリセットして続行する。
  HeartbeatContinues
}

/// アイドルタイムアウトの判定本体（#35）。
pub fn heartbeat_outcome(active_since_heartbeat: Bool) -> HeartbeatOutcome {
  case active_since_heartbeat {
    False -> HeartbeatTimedOut
    True -> HeartbeatContinues
  }
}

/// The maximum accepted byte size for a single incoming text frame. `join`'s
/// `room_id`/`display_name` are each capped at 64 bytes
/// (`wire.max_field_length`), so a well-formed message never approaches
/// this; it exists to bound the memory/bandwidth a single malicious or
/// misbehaving client can force onto `json.parse` and the subsequent
/// broadcast (#126).
const max_text_frame_bytes = 2048

/// Whether an incoming text frame's byte size is within `max_text_frame_bytes`.
pub type FrameSizeOutcome {
  FrameSizeAccepted
  FrameTooLarge
}

/// Pure and thus testable without a live `WebsocketConnection`, like
/// `heartbeat_outcome` above.
pub fn frame_size_outcome(text: String) -> FrameSizeOutcome {
  frame_size_outcome_for_byte_size(string.byte_size(text))
}

/// `frame_size_outcome`'s byte-size check, shared with the binary-frame path
/// which has no `String` to measure via `string.byte_size` (#500).
pub fn frame_size_outcome_for_byte_size(size: Int) -> FrameSizeOutcome {
  case size > max_text_frame_bytes {
    True -> FrameTooLarge
    False -> FrameSizeAccepted
  }
}

/// The `code`/`message` pair sent when a binary frame arrives.
pub const binary_frame_code_and_message = #(
  "binary_frame",
  "Binary frames are not supported.",
)

/// The `code`/`message` pair sent when `frame_size_outcome` returns
/// `FrameTooLarge`.
pub const frame_too_large_code_and_message = #(
  "frame_too_large",
  "Message exceeds the maximum allowed size.",
)

/// The maximum number of text frames accepted from a single connection
/// within one heartbeat window (`default_heartbeat_interval_ms`, 30s). Bounds
/// how often one connection can force dispatches (and thus mailbox turns) onto
/// the shared room actor; without it a single connection looping frames could
/// starve every other participant in the same room (#156). Reuses the
/// existing heartbeat window as the rate-limit window instead of introducing
/// a dedicated timer or wall-clock read.
const max_messages_per_heartbeat_window = 30

/// Whether a connection has exceeded `max_messages_per_heartbeat_window`
/// text frames within the current heartbeat window.
pub type MessageRateOutcome {
  MessageRateAccepted
  MessageRateLimited
}

/// The `code`/`message` pair sent when `message_rate_outcome` returns
/// `MessageRateLimited`.
pub const rate_limited_code_and_message = #(
  "rate_limited",
  "Too many messages. Please slow down.",
)

/// Pure and thus testable without a live `WebsocketConnection`, like
/// `frame_size_outcome` above. `count_after_this_message` is the message
/// count including the frame currently being evaluated.
pub fn message_rate_outcome(
  count_after_this_message: Int,
) -> MessageRateOutcome {
  case count_after_this_message > max_messages_per_heartbeat_window {
    True -> MessageRateLimited
    False -> MessageRateAccepted
  }
}

/// 1ハートビート窓で「通常操作のレート枠を消費しない」keepalive ping の上限
/// （#764）。クライアントは窓（30秒）あたり2回（15秒間隔）送るので、再接続直後の
/// 揺らぎを見込んで4回まで許す。超過分は通常のメッセージとして数え、
/// `max_messages_per_heartbeat_window` で頭打ちにする（ping の大量送信が
/// 無制限に room 外の処理を強いないようにするため）。
const max_free_pings_per_heartbeat_window = 4

pub type PingOutcome {
  /// レート枠を消費しない keepalive として扱う。
  PingFree
  /// 上限超過。通常のメッセージと同じ扱いでレート制限に数える。
  PingCounted
}

/// Pure and thus testable without a live `WebsocketConnection`.
/// `pings_after_this` は今回の ping を含む、この窓での ping 数。
pub fn ping_outcome(pings_after_this: Int) -> PingOutcome {
  case pings_after_this > max_free_pings_per_heartbeat_window {
    True -> PingCounted
    False -> PingFree
  }
}

/// テキストフレーム用のレート判定。無料枠内の `ping` は、通常操作で枠を
/// 使い切った後でも受理する（#934）。`ping` かどうかの判定にはデコードが要る
/// ため、超過していて無料枠が残るときだけ `is_ping` を呼ぶ。
pub fn text_rate_outcome(
  count_after_this_message: Int,
  pings_before_this: Int,
  is_ping: fn() -> Bool,
) -> MessageRateOutcome {
  case message_rate_outcome(count_after_this_message) {
    MessageRateAccepted -> MessageRateAccepted
    MessageRateLimited ->
      case ping_outcome(pings_before_this + 1) == PingFree && is_ping() {
        True -> MessageRateAccepted
        False -> MessageRateLimited
      }
  }
}

/// ログの中で同一 WebSocket 接続の open/close を突き合わせるための識別子。
///
/// クライアントへは出さない内部ログ専用の値なので、接続プロセスの PID を
/// そのまま使ってよい（#28 が禁じているのはワイヤープロトコルへ PID を
/// 漏らすことで、ログはそれとは別の面）。display_name のような個人情報は
/// ここにもライフサイクルログ全体にも含めない。
pub fn connection_tag() -> String {
  "pid=" <> string.inspect(process.self())
}

/// 参加者 ID を生成する。
///
/// 以前は `process.self() |> string.inspect` で **BEAM の PID 文字列表現**
/// (`<0.612.0>` 形式) をそのまま使っており、それが `state` /
/// `participant_joined` / `buzz_accepted` を通じて**全クライアントへ**配信されていた
/// (#28)。実サーバーで `{"id":"//erl(<0.132.0>)"}` を観測している。
///
/// PID を外に出すと次の問題がある:
///
///   - サーバー内部のプロセス構造(採番の連番性・ノード番号)がそのまま漏れる
///   - PID は**プロセス終了後に再利用される**。再接続で別人に同じ ID が
///     割り当たると、前の参加者のブザー結果と混ざる
///   - 公開プロトコルの識別子が実装詳細に固定され、内部を変えられなくなる
///
/// 暗号論的乱数から作った不透明な値にする。16 バイトあれば衝突は実用上
/// 起きない。base64 は URL/JSON でそのまま扱えるよう padding なし。
pub fn new_participant_id() -> String {
  crypto.strong_random_bytes(16)
  |> bit_array.base64_url_encode(False)
}
