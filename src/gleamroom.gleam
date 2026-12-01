import envoy
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Subject}
import gleam/http.{Get, Head}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleamroom/call
import gleamroom/poker_registry
import gleamroom/poker_websocket
import gleamroom/registry
import gleamroom/web
import gleamroom/web_poker
import gleamroom/websocket
import logging
import mist.{type Connection, type ResponseData}

const default_port = 4000

/// mist の既定と同じ。ループバックだけで待ち受け、同じ端末からしか届かない。
const default_bind = "localhost"

/// docs/architecture.md の「Supervision and lifecycle」が示す構成を実際に組む（#23）。
///
///     Application supervisor
///       +-- Room registry (buzzer)
///       +-- Room registry (poker)
///       +-- Web server
///
/// 以前は registry と mist を `let assert Ok(...)` で個別に起動しているだけで、
/// 親子関係も再起動戦略も無かった。どちらかが落ちても他方は生き続け、
/// **HTTP は 200 を返すのに join だけが無反応**という状態になりえた。
///
/// `one_for_one` を選ぶ理由（#78）: 以前は `rest_for_one` を使っていたが、
/// その根拠（「web server は registry に依存するので、registry が落ちたら
/// 古い名前解決を握った web server も作り直す必要がある」）は誤りだった。
/// web server に渡す `registry_subject` は `process.named_subject` で、
/// 名前解決は送信のたびに引き直される。registry が再起動して新プロセスに
/// 差し替わっても、mist 側は何も作り直さずに新しい registry へ届く。
/// にもかかわらず `rest_for_one` は registry の後ろに追加した mist（と、
/// その配下で稼働中の全 WebSocket 接続）を registry のクラッシュのたびに
/// 巻き添えで再起動していた。room 単位の障害分離という設計原則
/// （ADR 0002）に反して、registry の障害が無関係な全 room の接続断として
/// 全体へ波及していたため、`one_for_one` へ変更し registry と web server を
/// 独立して再起動できるようにする。
pub fn main() -> Nil {
  logging.configure()

  // supervisor が shutdown した場合に無言でプロセスが消えるのを避ける（#79）。
  //
  // `supervisor.start` は呼び出し元プロセス（= main）に supervisor を
  // link する。intensity/period の許容回数（既定・下記どちらも 5 秒間に
  // 2 回）を超えて子が再起動すると、supervisor は全子を terminate してから
  // 自身も reason `shutdown` で終了し、その exit signal が main まで伝播する。
  // trap_exits で受け止めて exit を明示的にログしてから終了させる。
  process.trap_exits(True)

  let bind = read_bind()
  let port = read_port()
  let max_rooms = read_max_rooms()

  case start_on(bind, port, max_rooms) {
    Ok(#(started, _registry_subject, _poker_registry_subject)) -> {
      // 正常系こそ port/max_rooms をログに残す（#519）。以前は不正値のときの
      // 警告だけがログに現れ、正しく起動できた場合は実際に何のポート・
      // 上限で動いているかログから判別できなかった。
      logging.log(
        logging.Info,
        "gleamroom started: bind="
          <> bind
          <> " port="
          <> int.to_string(port)
          <> " max_rooms="
          <> int.to_string(max_rooms),
      )
      await_supervisor_exit(started.pid, halt_with_failure)
    }
    Error(reason) -> {
      // #29 / #32 / #53 と同じ方針: 失敗を無警告でクラッシュさせず、
      // 理由をログに残してから終了する（#136）。
      logging.log(
        logging.Error,
        "gleamroom failed to start: reason=" <> string.inspect(reason),
      )
      panic as "gleamroom failed to start"
    }
  }
}

/// supervisor（または他の何らかの理由で main にリンクされたプロセス）の
/// exit を待ち、supervisor 自身の exit をログしてから `on_exit` を呼ぶ。
///
/// 未知の pid からの exit は無視して待ち続ける。現状 main にリンクされる
/// プロセスは supervisor だけだが、将来リンクが増えても無関係な exit で
/// アプリ全体の終了ログを誤って出さないようにするため。
///
/// `on_exit` を引数として受け取るのは、`erlang:halt` を直接呼ぶとプロセスが
/// 実際に終了しテストランナーごと落ちるため、テストからは差し替え可能に
/// しておく必要があるから（#189/#190）。本番呼び出しは常に
/// `halt_with_failure`。
pub fn await_supervisor_exit(
  supervisor_pid: process.Pid,
  on_exit: fn() -> Nil,
) -> Nil {
  let exit =
    process.new_selector()
    |> process.select_trapped_exits(fn(exit) { exit })
    |> process.selector_receive_forever()

  case exit.pid == supervisor_pid {
    True -> {
      logging.log(
        logging.Emergency,
        "アプリ最上位 supervisor が終了したため、アプリケーションを終了します: "
          <> string.inspect(exit.reason),
      )
      on_exit()
    }
    False -> await_supervisor_exit(supervisor_pid, on_exit)
  }
}

/// 非ゼロ終了コードでプロセスを終了する（#189）。
///
/// `main` が値を返して正常 return すると OS からの終了コードは 0 になり、
/// `restart_tolerance` 超過で supervisor が shutdown した致命的な状況が
/// exit code に反映されない。systemd の `Restart=on-failure` 等、exit code
/// を再起動判定に使う運用で自動検知できるようにするため、明示的に
/// `erlang:halt(1)` を呼ぶ。
fn halt_with_failure() -> Nil {
  erlang_halt(1)
}

@external(erlang, "erlang", "halt")
fn erlang_halt(code: Int) -> Nil

/// スーパービジョンツリーを起動して返す（#34）。
///
/// `main` から切り出したのは**テストから起動できるようにするため**。
/// `main` は `sleep_forever` で戻らないので、HTTP ルーティングを実際に
/// 叩いて確かめる手段が無かった。
///
/// registry の名前は呼び出しごとに新しく作る。同じ VM で複数回起動しても
/// 名前が衝突しない（テストが本番と同じ経路を通れる）。
///
/// buzzer / poker それぞれの registry `Subject` も一緒に返す（#437）。
/// `start` は名前を関数内部で生成するため、以前は呼び出し元（テスト含む）が
/// registry へ直接問い合わせる手段が無く、`max_rooms` が実際に room 数上限
/// として効いているかを `start` 経由では検証できなかった。`main` は
/// `started.pid` だけを使い、subject 側は無視する。
pub fn start(
  port: Int,
  max_rooms: Int,
) -> Result(
  #(
    actor.Started(supervisor.Supervisor),
    Subject(registry.Message),
    Subject(poker_registry.Message),
  ),
  actor.StartError,
) {
  start_on(default_bind, port, max_rooms)
}

/// `start` の、待ち受けるインターフェースを指定する版（#770）。`main` は
/// `BIND` 環境変数の値（`read_bind`）を渡す。
pub fn start_on(
  bind: String,
  port: Int,
  max_rooms: Int,
) -> Result(
  #(
    actor.Started(supervisor.Supervisor),
    Subject(registry.Message),
    Subject(poker_registry.Message),
  ),
  actor.StartError,
) {
  // 名前を経由することで、registry が再起動しても HTTP ハンドラは
  // 現行のプロセスへ届く（起動時の subject を握らない）。
  let registry_name = process.new_name("gleamroom_registry")
  let registry_subject = process.named_subject(registry_name)
  let poker_registry_name = process.new_name("gleamroom_poker_registry")
  let poker_registry_subject = process.named_subject(poker_registry_name)

  build_supervisor(
    registry_name,
    poker_registry_name,
    max_rooms,
    mist.supervised(
      handle_request(_, registry_subject, poker_registry_subject)
      |> mist.new
      |> mist.bind(bind)
      |> mist.port(port),
    ),
  )
  |> supervisor.start
  |> result.map(fn(started) {
    #(started, registry_subject, poker_registry_subject)
  })
}

/// `start` の、ポートをOSに動的採番させる版（#152）。
///
/// テストが固定ポートを使うと、CI・開発機でそのポートが既に他プロセスに
/// 専有されている場合に、ルーティング自体とは無関係な bind 失敗で落ちる。
/// ポート `0` を渡すとOSが空きポートを選んで bind するため、この衝突自体が
/// 起こらなくなる。実際に採番されたポートは mist の `after_start` フックで
/// 受け取り、呼び出し元へ返す。
///
/// registry の起動方法・supervisor構成は `build_supervisor`（`start` と共有）
/// を経由するため、この関数を呼ぶテストは `start` が本番で組む構成そのものを
/// 検証できる（#376）。以前は registry の起動呼び出しをここへ個別にコピーして
/// おり、`start` 側だけが `max_rooms` 配線を失っても検知できなかった。
pub fn start_on_ephemeral_port() -> Result(
  #(Int, actor.Started(supervisor.Supervisor)),
  actor.StartError,
) {
  let registry_name = process.new_name("gleamroom_registry")
  let registry_subject = process.named_subject(registry_name)
  let poker_registry_name = process.new_name("gleamroom_poker_registry")
  let poker_registry_subject = process.named_subject(poker_registry_name)

  let bound_port = process.new_subject()

  build_supervisor(
    registry_name,
    poker_registry_name,
    registry.get_default_max_rooms(),
    mist.supervised(
      handle_request(_, registry_subject, poker_registry_subject)
      |> mist.new
      |> with_ephemeral_port(bound_port),
    ),
  )
  |> supervisor.start
  |> with_bound_port(bound_port)
}

/// `start` と `start_on_ephemeral_port` が共有する supervisor 構成の組み立て
/// （#376）。ポートの割り当て方だけが両者で異なり、それ以外
/// （registry 2 つの起動方法・`restart_tolerance`・子の追加順序）は完全に
/// 同一であるべきなので、コピーではなく1箇所にまとめる。
fn build_supervisor(
  registry_name: process.Name(registry.Message),
  poker_registry_name: process.Name(poker_registry.Message),
  max_rooms: Int,
  web_child: supervision.ChildSpecification(supervisor.Supervisor),
) -> supervisor.Builder {
  supervisor.new(supervisor.OneForOne)
  // `intensity`/`period` を明示する（#79）。値そのものは gleam_otp の既定
  // （5 秒間に 2 回）のままだが、無指定だと「意図して既定値を選んだ」のか
  // 「設定を忘れた」のか読み手が区別できない。子は3つ（buzzer registry,
  // poker registry, web server）で、どれも `let assert` によるクラッシュ
  // 経路を持たないため、この既定値で十分という判断をここに残す。将来
  // クラッシュ経路が増えて頻繁な再起動が正常系になるなら、そのときに見直す。
  |> supervisor.restart_tolerance(intensity: 2, period: 5)
  |> supervisor.add(
    supervision.worker(fn() {
      registry.start_named_with_max_rooms(registry_name, max_rooms)
    }),
  )
  // buzzer と隔離された poker room actor 用の registry（#279）。
  // `one_for_one` の下で buzzer registry / web server とは独立して起動・
  // 再起動できる。`/health` も両方の registry を問い合わせる（#285）。
  |> supervisor.add(
    supervision.worker(fn() {
      poker_registry.start_named_with_max_rooms(poker_registry_name, max_rooms)
    }),
  )
  |> supervisor.add(web_child)
}

/// registry を外部から注入して web server だけを起動する（#142）。
///
/// `start` は registry の名前を呼び出しごとに内部生成するため、テストから
/// 「停止した／無応答の registry」を差し込む手段が無い。`/health` の 503 分岐
/// （`call.ActorDown` / `call.Timeout`）を実サーバ越しに検証するには、意図的に
/// 壊れた `registry_subject` を渡して web server だけを直接起動する必要がある。
/// ポートは CI・開発機での衝突を避けるため OS に動的採番させる（#152）。
pub fn start_web_only_on_ephemeral_port(
  registry_subject: Subject(registry.Message),
  poker_registry_subject: Subject(poker_registry.Message),
) -> Result(#(Int, actor.Started(supervisor.Supervisor)), actor.StartError) {
  let bound_port = process.new_subject()

  handle_request(_, registry_subject, poker_registry_subject)
  |> mist.new
  |> with_ephemeral_port(bound_port)
  |> mist.start
  |> with_bound_port(bound_port)
}

/// ポート `0`（OS動的採番）を割り当て、実際に採番されたポートを
/// `bound_port` へ送るよう `after_start` を設定する。
fn with_ephemeral_port(
  builder: mist.Builder(a, b),
  bound_port: Subject(Int),
) -> mist.Builder(a, b) {
  builder
  |> mist.port(0)
  |> mist.after_start(fn(port, _scheme, _ip_address) {
    process.send(bound_port, port)
  })
}

/// `with_ephemeral_port` が送った実ポートを `Result` へ合流させる。
///
/// `mist.after_start` はサーバが listen を開始した時点で同期的に呼ばれる
/// （`supervisor.start`/`mist.start` が戻る前）ため、ここでの `receive` は
/// 待ちぼうけにならない。
fn with_bound_port(
  result: Result(actor.Started(a), actor.StartError),
  bound_port: Subject(Int),
) -> Result(#(Int, actor.Started(a)), actor.StartError) {
  case result {
    Ok(started) -> {
      let assert Ok(port) = process.receive(bound_port, 1000)
      Ok(#(port, started))
    }
    Error(err) -> Error(err)
  }
}

fn handle_request(
  req: Request(Connection),
  registry_subject: Subject(registry.Message),
  poker_registry_subject: Subject(poker_registry.Message),
) -> Response(ResponseData) {
  case request.path_segments(req) {
    [] -> buzzer_page(req)
    // 招待 URL（#767）。ページは同じで、どの部屋に入るかはページの JS が
    // パスから読む。部屋の有無はここでは見ない（参加時に WebSocket で
    // `room_not_found` を返す）。招待 URL に載るのは部屋コードだけ。
    ["r", _room_code] -> buzzer_page(req)
    // 会場表示（#768）。同じページで、JS がパスを見て表示専用の画面にする。
    ["r", _room_code, "display"] -> buzzer_page(req)

    // **registry に実際に問い合わせてから答える（#93）。**
    //
    // 以前は無条件に 200 "ok" を返していた。それでは `main` のコメントが
    // 問題として挙げている「HTTP は 200 を返すのに join だけが無反応」を
    // まさに検出できない。registry が死んでいても詰まっていても緑になる。
    //
    // supervisor が registry を再起動している最中もここは失敗する。
    // それは正しい: その瞬間 join は通らないので、503 を返して
    // ロードバランサやヘルスチェックに「まだ受けられない」と伝えるべき。
    ["health"] ->
      case req.method {
        Get | Head -> {
          // buzzer / poker への問い合わせを並列化する（#566）。逐次のままだと
          // 一方がちょうど call.default_timeout いっぱいまで詰まった場合、
          // /health 自体の応答が最大 ~2000ms（1000ms + 1000ms）まで伸び、
          // ロードバランサやオーケストレータの health check タイムアウト
          // （1〜2秒が一般的）と衝突しうる。poker 側だけ spawn_unlinked した
          // 別プロセスに投げて buzzer 側と待ち時間を重ねる。
          let poker_reply = process.new_subject()
          process.spawn_unlinked(fn() {
            process.send(
              poker_reply,
              poker_registry.health(poker_registry_subject),
            )
          })
          let buzzer_health = registry.health(registry_subject)
          // poker_registry.health は call.default_timeout 以内に必ず
          // （詰まっていても Error で）返るので、ここでの受信タイムアウトは
          // メッセージ配送分の余裕を足すだけでよい。
          let poker_health =
            process.receive(poker_reply, call.default_timeout + 200)
            |> result.unwrap(Error(call.Timeout))
          case buzzer_health, poker_health {
            Ok(registry.HealthSnapshot(rooms: buzzer_rooms, stuck: buzzer_stuck)),
              Ok(poker_registry.HealthSnapshot(
                rooms: poker_rooms,
                stuck: poker_stuck,
              ))
            ->
              response.new(200)
              |> response.set_header(
                "content-type",
                "text/plain; charset=utf-8",
              )
              |> response.set_body(
                mist.Bytes(bytes_tree.from_string(
                  "ok buzzer_rooms="
                  <> int.to_string(buzzer_rooms)
                  <> " buzzer_stuck="
                  <> int.to_string(buzzer_stuck)
                  <> " poker_rooms="
                  <> int.to_string(poker_rooms)
                  <> " poker_stuck="
                  <> int.to_string(poker_stuck),
                )),
              )
            // **理由を分けて伝える（#92）。** どちらの registry が失敗したか
            // 本文に書き分ける。運用者が次に見る場所が registry ごとに
            // 違うため（落ちているなら supervisor の再起動状況、詰まっている
            // なら負荷やタイムアウト値）、両方失敗していれば両方載せる（#285）。
            _, _ ->
              response.new(503)
              |> response.set_header(
                "content-type",
                "text/plain; charset=utf-8",
              )
              |> response.set_body(
                mist.Bytes(
                  bytes_tree.from_string(combined_health_failure_body(
                    buzzer_health,
                    poker_health,
                  )),
                ),
              )
          }
          |> empty_body_for_head(req.method)
        }
        _ -> method_not_allowed(["GET", "HEAD"])
      }

    ["ws"] ->
      case req.method {
        Get -> websocket.upgrade(req, registry_subject)
        _ -> method_not_allowed(["GET"])
      }

    ["poker", "ws"] ->
      case req.method {
        Get -> poker_websocket.upgrade(req, poker_registry_subject)
        _ -> method_not_allowed(["GET"])
      }

    ["poker"] ->
      case req.method {
        Get | Head ->
          response.new(200)
          |> response.set_header("content-type", "text/html; charset=utf-8")
          |> response.set_header("x-content-type-options", "nosniff")
          |> response.set_body(
            mist.Bytes(bytes_tree.from_string(web_poker.poker_html())),
          )
          |> empty_body_for_head(req.method)
        _ -> method_not_allowed(["GET", "HEAD"])
      }

    _ ->
      response.new(404)
      |> response.set_body(mist.Bytes(bytes_tree.new()))
  }
}

fn buzzer_page(req: Request(Connection)) -> Response(ResponseData) {
  case req.method {
    Get | Head ->
      response.new(200)
      |> response.set_header("content-type", "text/html; charset=utf-8")
      |> response.set_header("x-content-type-options", "nosniff")
      // 招待 URL のパス（部屋コード）を外部へのリンク先に渡さない。
      |> response.set_header("referrer-policy", "no-referrer")
      |> response.set_body(mist.Bytes(bytes_tree.from_string(web.index_html())))
      |> empty_body_for_head(req.method)
    _ -> method_not_allowed(["GET", "HEAD"])
  }
}

/// `/health` が 503 を返すときの本文（#114）。
///
/// `pub` にして単体テストから直接呼べるようにしている。`call.Unknown` は
/// 生の `actor.call` 失敗をそのまま HTTP 経由で再現するのが難しいため
/// （registry actor を意図的に想定外の例外で落とす必要がある）、実サーバ越しの
/// ルーティングテストではなくこの純粋関数を直接検証する。
pub fn health_failure_body(reason: call.Failure) -> String {
  case reason {
    call.ActorDown -> "registry down"
    call.Timeout -> "registry not responding"
    call.Unknown(detail) -> "registry unavailable: " <> detail
  }
}

/// buzzer / poker どちらの registry が失敗したかを本文に書き分ける（#285）。
///
/// `/health` は2つの registry を独立に問い合わせる。片方だけが失敗した
/// 場合はその registry の理由だけを、両方失敗していれば両方を載せる。
/// 呼び出し元（`handle_request`）は少なくとも一方が `Error` のときだけ
/// これを呼ぶため、両方 `Ok` の分岐は到達しない。
pub fn combined_health_failure_body(
  buzzer: Result(a, call.Failure),
  poker: Result(b, call.Failure),
) -> String {
  case buzzer, poker {
    Error(buzzer_reason), Error(poker_reason) ->
      "buzzer: "
      <> health_failure_body(buzzer_reason)
      <> "; poker: "
      <> health_failure_body(poker_reason)
    Error(buzzer_reason), Ok(_) ->
      "buzzer: " <> health_failure_body(buzzer_reason)
    Ok(_), Error(poker_reason) -> "poker: " <> health_failure_body(poker_reason)
    Ok(_), Ok(_) ->
      panic as "combined_health_failure_body called with two successes"
  }
}

/// HEAD は GET と同じヘッダを返しつつボディを送ってはならない（RFC 9110 §9.3.2）。
///
/// ステータス・ヘッダは GET と同じ組み立てを再利用し、最後にボディだけ
/// 差し替える。エラー分岐（503 など）でも同様に空にする必要があるため、
/// レスポンス組み立ての末尾に一括で適用する。
fn empty_body_for_head(
  resp: Response(ResponseData),
  method: http.Method,
) -> Response(ResponseData) {
  case method {
    Head -> response.set_body(resp, mist.Bytes(bytes_tree.new()))
    _ -> resp
  }
}

/// パスは一致したが HTTP メソッドが対応外のときに返す（#66）。
///
/// 以前は `request.path_segments` だけでルーティングしており、
/// POST / や DELETE /health でも同じ 200 が返っていた。
fn method_not_allowed(allowed: List(String)) -> Response(ResponseData) {
  response.new(405)
  |> response.set_header("allow", string.join(allowed, ", "))
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

/// `PORT` 環境変数から待ち受けポートを読む。
///
/// **未設定と「設定されているが不正」を区別する**（#29）。以前はどちらも
/// `result.unwrap(default_port)` で吸収しており、`PORT=abc` のようなタイポが
/// 警告もログも出さずに既定ポートで起動していた。設定したつもりの人からは
/// 「なぜか反映されない」としか見えず、原因に辿り着けない。
///
/// - 未設定: 意図された既定動作。静かに `default_port` を使う
/// - 不正値(数値として解釈できない、または 1-65535 の範囲外): 設定ミス。
///   **警告を出してから** `default_port` を使う
///
/// 起動自体は続ける。ポートが違っても他は正常に動くため、ここで落とすと
/// 「動くはずのものが上がらない」ほうの害が大きい。
pub fn read_port() -> Int {
  case envoy.get("PORT") {
    Error(Nil) -> default_port
    Ok(raw) ->
      case int.parse(raw) {
        Ok(port) if port >= 1 && port <= 65_535 -> port
        Ok(_) -> {
          logging.log(
            logging.Warning,
            "PORT="
              <> raw
              <> " は有効なポート番号(1-65535)の範囲外です。既定の "
              <> int.to_string(default_port)
              <> " 番で起動します。",
          )
          default_port
        }
        Error(Nil) -> {
          logging.log(
            logging.Warning,
            "PORT="
              <> raw
              <> " は整数として解釈できません。既定の "
              <> int.to_string(default_port)
              <> " 番で起動します。",
          )
          default_port
        }
      }
  }
}

/// `BIND` 環境変数から待ち受けるインターフェースを読む（#770）。
///
/// 既定はループバックのみ（mist の既定と同じ）。スマホの実機確認や
/// コンテナでの公開では `BIND=0.0.0.0` のように指定する。以前はこれが
/// 環境変数で変えられず、コードを一時的に書き換える必要があった。
///
/// `read_port` と同じ方針: 未設定は静かに既定値、不正値は警告して既定値。
/// 不正な値をそのまま `mist.bind` に渡すと起動時に panic するため、
/// `localhost` か IP アドレスとして解釈できる値だけを通す。既定値へ倒すのは
/// 意図せず外部に公開しない側だからでもある。
pub fn read_bind() -> String {
  case envoy.get("BIND") {
    Error(Nil) -> default_bind
    Ok("localhost") -> "localhost"
    Ok(raw) ->
      case parse_address(charlist.from_string(raw)) {
        Ok(_) -> raw
        Error(_) -> {
          logging.log(
            logging.Warning,
            "BIND="
              <> raw
              <> " は IP アドレスとして解釈できません。既定の "
              <> default_bind
              <> " で起動します。",
          )
          default_bind
        }
      }
  }
}

@external(erlang, "inet", "parse_address")
fn parse_address(address: Charlist) -> Result(Dynamic, Dynamic)

/// `MAX_ROOMS` 環境変数から room 数上限を読む（#352）。
///
/// `read_port`（#29）と同じ方針: **未設定と「設定されているが不正」を区別
/// する**。`start_with_max_rooms` / `poker_registry.start_with_max_rooms` は
/// 公開されていたが本番の起動経路からは到達不能で、上限を変えるには
/// コード変更＋再デプロイが必須だった。
///
/// - 未設定: 意図された既定動作。静かに `registry.default_max_rooms()`
///   （buzzer/poker 共通、`poker_registry.gleam` も同じ値）を使う
/// - 不正値(数値として解釈できない、または 1 未満): 設定ミス。
///   **警告を出してから** 既定値を使う
///
/// 起動自体は続ける。`read_port` と同じ理由で、ここで落とすと
/// 「動くはずのものが上がらない」ほうの害が大きい。
pub fn read_max_rooms() -> Int {
  let default_max_rooms = registry.get_default_max_rooms()
  case envoy.get("MAX_ROOMS") {
    Error(Nil) -> default_max_rooms
    Ok(raw) ->
      case int.parse(raw) {
        Ok(max_rooms) if max_rooms >= 1 -> max_rooms
        Ok(_) -> {
          logging.log(
            logging.Warning,
            "MAX_ROOMS="
              <> raw
              <> " は1以上の整数ではありません。既定の "
              <> int.to_string(default_max_rooms)
              <> " 件で起動します。",
          )
          default_max_rooms
        }
        Error(Nil) -> {
          logging.log(
            logging.Warning,
            "MAX_ROOMS="
              <> raw
              <> " は整数として解釈できません。既定の "
              <> int.to_string(default_max_rooms)
              <> " 件で起動します。",
          )
          default_max_rooms
        }
      }
  }
}
