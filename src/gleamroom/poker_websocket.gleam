import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process.{type Selector, type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleamroom/poker
import gleamroom/poker_protocol
import gleamroom/poker_registry
import gleamroom/room_registry
import gleamroom/wire
import gleamroom/ws_guard.{
  FrameSizeAccepted, FrameTooLarge, HeartbeatContinues, HeartbeatTimedOut,
  MessageRateAccepted, MessageRateLimited, PingCounted, PingFree,
  binary_frame_code_and_message, connection_tag, default_heartbeat_interval_ms,
  frame_size_outcome, frame_size_outcome_for_byte_size,
  frame_too_large_code_and_message, heartbeat_outcome, message_rate_outcome,
  new_participant_id, origin_allowed, ping_outcome,
  rate_limited_code_and_message, sanitize_for_log, text_rate_outcome,
  without_websocket_extensions,
}
import logging
import mist.{
  type Connection, type Next, type ResponseData, type WebsocketConnection,
  type WebsocketMessage,
}

/// Wires the Planning Poker wire format to the poker registry and poker Room
/// actors. Mirrors `websocket.gleam`'s responsibilities (upgrade, heartbeat,
/// frame size/rate limiting, domain⇔wire translation) but is a fully
/// separate module per ADR 0009: Planning Poker duplicates the buzzer's
/// transport rather than sharing it (#281's 非目標).
type ConnectionState {
  ConnectionState(
    registry: Subject(poker_registry.Message),
    room: Option(RoomHandle),
    heartbeat_subject: Subject(ConnectionEvent),
    // tick の間隔。本番は常に `default_heartbeat_interval_ms`。`upgrade_with_heartbeat_interval`
    // 経由でのみ差し替えられる（テストが30秒待たずにハートビートを検証するため、#613）。
    heartbeat_interval_ms: Int,
    // クライアントから何か受け取るたびに True へ戻す（`websocket.gleam`'s
    // `active_since_heartbeat` と同じ理由、#35）。
    active_since_heartbeat: Bool,
    // 直近のハートビート窓で受理したテキストフレームの数
    // （`websocket.gleam`'s `messages_since_heartbeat` と同じ理由、#156）。
    messages_since_heartbeat: Int,
    // 直近のハートビート窓で受けた keepalive ping の数
    // （`websocket.gleam`'s `pings_since_heartbeat` と同じ理由、#764）。
    pings_since_heartbeat: Int,
  )
}

/// 接続プロセスが `Selector` 経由で受け取りうるメッセージ全体。
/// `websocket.gleam`'s `ConnectionEvent` と同じ理由。
pub type ConnectionEvent {
  RoomBroadcast(poker.PokerEvent)
  // `websocket.gleam`'s `RoomStopped` と同じ理由（#898）。
  RoomStopped
  HeartbeatTick
}

type RoomHandle {
  RoomHandle(
    subject: Subject(poker.Message),
    participant_id: poker.ParticipantId,
    session: Subject(poker.PokerEvent),
    // 切断時に registry へ Release を送るために保持する
    // （`websocket.gleam`'s `RoomHandle.room_id` と同じ理由、#26）。
    room_id: poker_registry.RoomId,
  )
}

pub fn upgrade(
  req: Request(Connection),
  registry_subject: Subject(poker_registry.Message),
) -> Response(ResponseData) {
  upgrade_with_heartbeat_interval(
    req,
    registry_subject,
    default_heartbeat_interval_ms,
  )
}

/// `upgrade` と同じだが、ハートビート間隔を差し替えられる。ハートビートの
/// 挙動（room配信による延命、#581）を、実時間30秒を待たずに統合テストする
/// ためだけの入口で、本番の配線は `upgrade` を使う（#613）。
pub fn upgrade_with_heartbeat_interval(
  req: Request(Connection),
  registry_subject: Subject(poker_registry.Message),
  heartbeat_interval_ms: Int,
) -> Response(ResponseData) {
  case origin_allowed(req) {
    True ->
      mist.websocket(
        request: without_websocket_extensions(req),
        handler: handle_message,
        on_init: fn(_connection) {
          on_init(registry_subject, heartbeat_interval_ms)
        },
        on_close: on_close,
      )
    False -> {
      logging.log(
        logging.Warning,
        "poker websocket upgrade rejected: origin not allowed, host="
          <> sanitize_for_log(req.host),
      )
      response.new(403)
      |> response.set_body(mist.Bytes(bytes_tree.new()))
    }
  }
}

fn on_init(
  registry_subject: Subject(poker_registry.Message),
  heartbeat_interval_ms: Int,
) -> #(ConnectionState, Option(Selector(ConnectionEvent))) {
  logging.log(
    logging.Info,
    "poker websocket connection opened: " <> connection_tag(),
  )
  let heartbeat_subject = process.new_subject()
  process.send_after(heartbeat_subject, heartbeat_interval_ms, HeartbeatTick)
  let selector = process.new_selector() |> process.select(heartbeat_subject)
  #(
    ConnectionState(
      registry: registry_subject,
      room: None,
      heartbeat_subject: heartbeat_subject,
      heartbeat_interval_ms: heartbeat_interval_ms,
      active_since_heartbeat: True,
      messages_since_heartbeat: 0,
      pings_since_heartbeat: 0,
    ),
    Some(selector),
  )
}

fn on_close(state: ConnectionState) -> Nil {
  case state.room {
    None -> {
      logging.log(
        logging.Info,
        "poker websocket connection closed (not joined): " <> connection_tag(),
      )
      Nil
    }
    Some(handle) -> {
      logging.log(
        logging.Info,
        "poker websocket connection closed: "
          <> connection_tag()
          <> ", room="
          <> poker_registry.room_id_to_string(handle.room_id)
          <> ", participant="
          <> poker.participant_id_to_string(handle.participant_id),
      )
      // `websocket.gleam`'s `on_close` と同じ理由: room が死んでいれば
      // room actor 側の SessionDown 経由で外れる。
      case
        poker.dispatch(
          handle.subject,
          poker.Leave(handle.participant_id),
          handle.session,
        )
      {
        Ok(_) -> Nil
        Error(Nil) ->
          logging.log(
            logging.Warning,
            "poker leave dispatch failed: room="
              <> poker_registry.room_id_to_string(handle.room_id)
              <> ", participant="
              <> poker.participant_id_to_string(handle.participant_id),
          )
      }
      // `websocket.gleam`'s `on_close` と同じ理由（#26 / #36）:
      // 空かどうかの判定は room actor 側で行う。
      release_room(state.registry, handle.room_id, handle.subject)
      Nil
    }
  }
}

fn handle_message(
  state: ConnectionState,
  message: WebsocketMessage(ConnectionEvent),
  connection: WebsocketConnection,
) -> Next(ConnectionState, ConnectionEvent) {
  case message {
    mist.Text(text) -> handle_text(mark_active(state), text, connection)
    // `websocket.gleam`'s `mist.Binary` branch と同じ理由・実装（#500）:
    // フレームサイズ・メッセージレートの計上をテキストフレームと揃える。
    mist.Binary(data) -> handle_binary(mark_active(state), data, connection)
    mist.Custom(RoomBroadcast(event)) -> {
      case room_event_to_server_message(event) {
        Some(server_message) -> send_server_message(connection, server_message)
        None -> Nil
      }
      // room配信は「生きている」印にしない（#764。`websocket.gleam`'s 同名の
      // 分岐と同じ理由）。生存の根拠はこの接続自身からのフレームのみ。
      mist.continue(state)
    }
    // `websocket.gleam`'s 同名の分岐と同じ理由（#898）。閉じればクライアントが
    // 再接続し、同じコードの新しい room に join し直す。
    mist.Custom(RoomStopped) ->
      case state.room {
        Some(handle) -> {
          logging.log(
            logging.Info,
            "poker websocket closed because the room stopped: "
              <> connection_tag()
              <> ", room="
              <> poker_registry.room_id_to_string(handle.room_id),
          )
          mist.stop()
        }
        None -> mist.continue(state)
      }
    mist.Custom(HeartbeatTick) -> handle_heartbeat_tick(state)
    mist.Closed -> mist.stop()
    mist.Shutdown -> mist.stop()
  }
}

/// `websocket.gleam`'s `mark_active` と同じ理由（#35, #764）。
fn mark_active(state: ConnectionState) -> ConnectionState {
  ConnectionState(..state, active_since_heartbeat: True)
}

/// `websocket.gleam`'s `record_message` と同じ理由（#156）。
fn record_message(state: ConnectionState) -> ConnectionState {
  ConnectionState(
    ..state,
    messages_since_heartbeat: state.messages_since_heartbeat + 1,
  )
}

/// `websocket.gleam`'s `handle_heartbeat_tick` と同じ理由・実装。
fn handle_heartbeat_tick(
  state: ConnectionState,
) -> Next(ConnectionState, ConnectionEvent) {
  case heartbeat_outcome(state.active_since_heartbeat) {
    HeartbeatTimedOut -> {
      logging.log(
        logging.Info,
        "poker websocket idle timeout: " <> connection_tag(),
      )
      mist.stop_abnormal("idle_timeout")
    }
    HeartbeatContinues -> {
      process.send_after(
        state.heartbeat_subject,
        state.heartbeat_interval_ms,
        HeartbeatTick,
      )
      mist.continue(
        ConnectionState(
          ..state,
          active_since_heartbeat: False,
          messages_since_heartbeat: 0,
          pings_since_heartbeat: 0,
        ),
      )
    }
  }
}

fn handle_text(
  state: ConnectionState,
  text: String,
  connection: WebsocketConnection,
) -> Next(ConnectionState, ConnectionEvent) {
  let state = record_message(state)
  // `websocket.gleam`'s handle_text と同じ理由・順序(#501): frame size limit
  // はレート制限の状態に関わらず必ず評価する。
  case frame_size_outcome(text) {
    FrameTooLarge -> {
      logging.log(
        logging.Info,
        "poker protocol message rejected: code=frame_too_large",
      )
      let #(code, message) = frame_too_large_code_and_message
      send_server_message(
        connection,
        poker_protocol.ProtocolErrorMessage(code, message),
      )
      mist.stop_abnormal(code)
    }
    FrameSizeAccepted ->
      case
        text_rate_outcome(
          state.messages_since_heartbeat,
          state.pings_since_heartbeat,
          fn() {
            poker_protocol.decode_client_message(text)
            == Ok(poker_protocol.Ping)
          },
        )
      {
        MessageRateLimited -> {
          logging.log(
            logging.Info,
            "poker protocol message rejected: code=rate_limited",
          )
          let #(code, message) = rate_limited_code_and_message
          // 拒否した vote のカードを載せ、未応答の vote が複数あるクライアントが
          // どれが拒否されたか判別できるようにする(#659)。
          let reply = case poker_protocol.decode_client_message(text) {
            Ok(poker_protocol.Vote(card)) ->
              poker_protocol.RejectedVoteMessage(code, message, card)
            _ -> poker_protocol.ProtocolErrorMessage(code, message)
          }
          send_server_message(
            connection,
            poker_protocol.correlate_vote_reply(
              reply,
              poker_protocol.vote_request_id(text),
            ),
          )
          mist.continue(state)
        }
        MessageRateAccepted ->
          case poker_protocol.decode_client_message(text) {
            Error(error) -> {
              logging.log(
                logging.Info,
                "poker protocol message rejected: code=" <> error.code,
              )
              send_server_message(
                connection,
                poker_protocol.correlate_vote_reply(
                  poker_protocol.ProtocolErrorMessage(error.code, error.message),
                  poker_protocol.vote_request_id(text),
                ),
              )
              mist.continue(state)
            }
            Ok(poker_protocol.Join(wire_room_id, display_name)) ->
              handle_join(state, connection, wire_room_id, display_name)
            Ok(poker_protocol.Vote(card)) ->
              handle_vote(
                state,
                connection,
                card,
                poker_protocol.vote_request_id(text),
              )
            Ok(poker_protocol.Ping) -> handle_ping(state, connection)
            Ok(poker_protocol.Reveal) -> handle_reveal(state, connection)
            Ok(poker_protocol.Reset) ->
              handle_reset(
                state,
                connection,
                poker_protocol.vote_request_id(text),
              )
          }
      }
  }
}

/// `websocket.gleam`'s `handle_ping` と同じ理由・実装（#764）。
fn handle_ping(
  state: ConnectionState,
  connection: WebsocketConnection,
) -> Next(ConnectionState, ConnectionEvent) {
  let pings = state.pings_since_heartbeat + 1
  let state = ConnectionState(..state, pings_since_heartbeat: pings)
  let state = case ping_outcome(pings) {
    PingFree ->
      ConnectionState(
        ..state,
        messages_since_heartbeat: state.messages_since_heartbeat - 1,
      )
    PingCounted -> state
  }
  send_server_message(connection, poker_protocol.Pong)
  mist.continue(state)
}

/// `websocket.gleam`'s `handle_binary` と同じ理由・実装（#500）。
fn handle_binary(
  state: ConnectionState,
  data: BitArray,
  connection: WebsocketConnection,
) -> Next(ConnectionState, ConnectionEvent) {
  let state = record_message(state)
  case frame_size_outcome_for_byte_size(bit_array.byte_size(data)) {
    FrameTooLarge -> {
      logging.log(
        logging.Info,
        "poker protocol message rejected: code=frame_too_large",
      )
      let #(code, message) = frame_too_large_code_and_message
      send_server_message(
        connection,
        poker_protocol.ProtocolErrorMessage(code, message),
      )
      mist.stop_abnormal(code)
    }
    FrameSizeAccepted ->
      case message_rate_outcome(state.messages_since_heartbeat) {
        MessageRateLimited -> {
          logging.log(
            logging.Info,
            "poker protocol message rejected: code=rate_limited",
          )
          let #(code, message) = rate_limited_code_and_message
          send_server_message(
            connection,
            poker_protocol.ProtocolErrorMessage(code, message),
          )
          mist.continue(state)
        }
        MessageRateAccepted -> {
          logging.log(
            logging.Info,
            "poker protocol message rejected: code=binary_frame",
          )
          let #(code, message) = binary_frame_code_and_message
          send_server_message(
            connection,
            poker_protocol.ProtocolErrorMessage(code, message),
          )
          mist.continue(state)
        }
      }
  }
}

/// `websocket.gleam`'s `join_reject_code_and_message` と同じ理由・実装。
pub fn join_reject_code_and_message(
  reason: poker.JoinRejectReason,
) -> #(String, String) {
  case reason {
    poker.RoomFull -> #(
      "room_full",
      "This room has reached its maximum number of participants.",
    )
    poker.InvalidDisplayName -> #(
      "invalid_display_name",
      "The provided display name is not valid.",
    )
    poker.AlreadyJoined -> #(
      "already_joined",
      "This connection has already joined a room.",
    )
  }
}

fn handle_join(
  state: ConnectionState,
  connection: WebsocketConnection,
  wire_room_id: wire.RoomId,
  display_name: String,
) -> Next(ConnectionState, ConnectionEvent) {
  case state.room {
    Some(handle) -> {
      logging.log(
        logging.Info,
        "already joined: room="
          <> poker_registry.room_id_to_string(handle.room_id)
          <> ", participant="
          <> poker.participant_id_to_string(handle.participant_id),
      )
      let #(code, message) = join_reject_code_and_message(poker.AlreadyJoined)
      send_server_message(
        connection,
        poker_protocol.ProtocolErrorMessage(code, message),
      )
      mist.continue(state)
    }
    None -> {
      let room_id = poker_registry.room_id(wire.room_id_to_string(wire_room_id))
      // `websocket.gleam`'s `handle_join` と同じ理由（#32）: room の起動に
      // 失敗しても接続は生かす。
      use room_subject <- with_room(state, connection, room_id)
      let participant_id = poker.participant_id(new_participant_id())
      let session = process.new_subject()

      // `websocket.gleam`'s `handle_join` と同じ理由（#33）: 応答が無ければ
      // join を諦め、理由をクライアントへ返す。
      use event <- with_join_reply(
        state.registry,
        room_id,
        room_subject,
        connection,
        poker.dispatch(
          room_subject,
          poker.Join(participant_id, display_name),
          session,
        ),
      )
      case event {
        poker.ParticipantJoined(participant) -> {
          logging.log(
            logging.Info,
            "poker join accepted: room="
              <> poker_registry.room_id_to_string(room_id)
              <> ", participant="
              <> poker.participant_id_to_string(participant.id),
          )
          // `websocket.gleam`'s `handle_join` と同じ理由（#65 / #121）: 1回の
          // `get_state` で snapshot を取り、取得に失敗しても接続は落とさない。
          let poker_state = case poker.get_state(room_subject) {
            Ok(poker_state) -> poker_state
            Error(Nil) -> {
              logging.log(
                logging.Warning,
                "get_state timed out after join, returning empty participants: room="
                  <> poker_registry.room_id_to_string(room_id)
                  <> ", participant="
                  <> poker.participant_id_to_string(participant.id),
              )
              fallback_state_after_get_state_timeout()
            }
          }
          // Revealed中のjoinはdocs/planning-poker.mdのReconnect節が約束する
          // とおり、他参加者が RoundRevealed で受け取ったのと同じ投票値を
          // 受け取る（#407）。Voting中は常に空のまま(has_voted のみが真)。
          let votes = case poker_state.phase {
            poker.Revealed ->
              poker.revealed_votes(poker_state)
              |> list.map(to_wire_revealed_vote)
            poker.Voting -> []
          }
          send_server_message(
            connection,
            poker_protocol.State(
              phase: to_wire_round_phase(poker_state.phase),
              participants: poker.snapshot(poker_state)
                |> list.map(fn(p) {
                  to_wire_participant_view(
                    p,
                    poker.has_voted(poker_state, p.id),
                  )
                }),
              votes: votes,
              round_id: poker_state.round_id,
            ),
          )
          let next_state =
            ConnectionState(
              ..state,
              room: Some(RoomHandle(
                room_subject,
                participant_id,
                session,
                room_id,
              )),
            )
          let selector =
            process.new_selector()
            |> process.select(state.heartbeat_subject)
            |> process.select_map(session, RoomBroadcast)
          // `websocket.gleam`'s `attached` と同じ理由（#898）。
          let selector = case process.subject_owner(room_subject) {
            Ok(pid) ->
              process.select_specific_monitor(
                selector,
                process.monitor(pid),
                fn(_) { RoomStopped },
              )
            Error(Nil) -> selector
          }
          mist.continue(next_state) |> mist.with_selector(selector)
        }
        poker.JoinRejected(_, reason) -> {
          logging.log(
            logging.Info,
            "poker join rejected: room="
              <> poker_registry.room_id_to_string(room_id)
              <> ", reason="
              <> string.inspect(reason),
          )
          let #(code, message) = join_reject_code_and_message(reason)
          send_server_message(
            connection,
            poker_protocol.ProtocolErrorMessage(code, message),
          )
          mist.continue(state)
        }
        // `Join` never yields any other event; kept for exhaustiveness since
        // `poker.PokerEvent` is shared across every room command.
        poker.ParticipantLeft(_)
        | poker.LeaveRejected(_, _)
        | poker.VoteRegistered(_)
        | poker.VoteRejected(_, _)
        | poker.RoundRevealed(_, _)
        | poker.RoundReset(_)
        | poker.ReplyBoundary -> mist.continue(state)
      }
    }
  }
}

/// `websocket.gleam`'s `buzz_reject_code_and_message` と同じ理由・実装。
pub fn vote_reject_code_and_message(
  reason: poker.VoteRejectReason,
) -> #(String, String) {
  case reason {
    poker.VoterNotJoined -> #(
      "voter_not_joined",
      "This connection has not joined the room yet.",
    )
    poker.RoundAlreadyRevealed -> #(
      "round_already_revealed",
      "Voting is closed until the round is reset.",
    )
  }
}

fn handle_vote(
  state: ConnectionState,
  connection: WebsocketConnection,
  wire_card: poker_protocol.Card,
  request_id: Option(String),
) -> Next(ConnectionState, ConnectionEvent) {
  case state.room {
    None -> {
      send_server_message(
        connection,
        poker_protocol.correlate_vote_reply(
          poker_protocol.ProtocolErrorMessage("not_joined", not_joined_message),
          request_id,
        ),
      )
      mist.continue(state)
    }
    Some(handle) -> {
      use event <- with_room_reply(
        state,
        connection,
        poker.dispatch_with_boundary(
          handle.subject,
          poker.Vote(handle.participant_id, to_domain_card(wire_card)),
          handle.session,
        ),
        request_id,
      )
      flush_queued_broadcasts(connection, handle)
      case event {
        poker.VoteRegistered(id) -> {
          logging.log(
            logging.Info,
            "vote registered: room="
              <> poker_registry.room_id_to_string(handle.room_id)
              <> ", participant="
              <> poker.participant_id_to_string(id),
          )
          send_server_message(
            connection,
            poker_protocol.correlate_vote_reply(
              poker_protocol.VoteRegistered(to_wire_participant_id(id)),
              request_id,
            ),
          )
        }
        poker.VoteRejected(id, reason) -> {
          logging.log(
            logging.Info,
            "vote rejected: room="
              <> poker_registry.room_id_to_string(handle.room_id)
              <> ", participant="
              <> poker.participant_id_to_string(id)
              <> ", reason="
              <> string.inspect(reason),
          )
          let #(code, message) = vote_reject_code_and_message(reason)
          send_server_message(
            connection,
            poker_protocol.correlate_vote_reply(
              poker_protocol.ProtocolErrorMessage(code, message),
              request_id,
            ),
          )
        }
        // `Vote` never yields any other event; kept for exhaustiveness since
        // `poker.PokerEvent` is shared across every room command.
        poker.ParticipantJoined(_)
        | poker.JoinRejected(_, _)
        | poker.ParticipantLeft(_)
        | poker.LeaveRejected(_, _)
        | poker.RoundRevealed(_, _)
        | poker.RoundReset(_)
        | poker.ReplyBoundary -> Nil
      }
      mist.continue(state)
    }
  }
}

/// 直接応答より前に room が処理した配信を、先にブラウザへ流す（#908）。
/// 早押しの `websocket.gleam`'s 同名関数（#765）と違い、`ReplyBoundary` で
/// 止める。区切りより後の自己エコーは直接応答の後に届く必要がある
/// （クライアントはその順序で自己エコーを数える）。
fn flush_queued_broadcasts(
  connection: WebsocketConnection,
  handle: RoomHandle,
) -> Nil {
  case process.receive(handle.session, 0) {
    Ok(poker.ReplyBoundary) | Error(Nil) -> Nil
    Ok(event) -> {
      case room_event_to_server_message(event) {
        Some(message) -> send_server_message(connection, message)
        None -> Nil
      }
      flush_queued_broadcasts(connection, handle)
    }
  }
}

fn handle_reveal(
  state: ConnectionState,
  connection: WebsocketConnection,
) -> Next(ConnectionState, ConnectionEvent) {
  case state.room {
    None -> {
      send_not_joined_error(connection, "reveal")
      mist.continue(state)
    }
    Some(handle) -> {
      use event <- with_room_reply(
        state,
        connection,
        poker.dispatch_with_boundary(
          handle.subject,
          poker.Reveal,
          handle.session,
        ),
        None,
      )
      flush_queued_broadcasts(connection, handle)
      case event {
        poker.RoundRevealed(round_id, votes) -> {
          logging.log(
            logging.Info,
            "round revealed: room="
              <> poker_registry.room_id_to_string(handle.room_id)
              <> ", by="
              <> poker.participant_id_to_string(handle.participant_id),
          )
          send_server_message(
            connection,
            poker_protocol.RoundRevealed(
              round_id,
              list.map(votes, to_wire_revealed_vote),
            ),
          )
        }
        // `Reveal` never yields any other event; kept for exhaustiveness
        // since `poker.PokerEvent` is shared across every room command.
        poker.ParticipantJoined(_)
        | poker.JoinRejected(_, _)
        | poker.ParticipantLeft(_)
        | poker.LeaveRejected(_, _)
        | poker.VoteRegistered(_)
        | poker.VoteRejected(_, _)
        | poker.RoundReset(_)
        | poker.ReplyBoundary -> Nil
      }
      mist.continue(state)
    }
  }
}

fn handle_reset(
  state: ConnectionState,
  connection: WebsocketConnection,
  request_id: Option(String),
) -> Next(ConnectionState, ConnectionEvent) {
  case state.room {
    None -> {
      logging.log(
        logging.Info,
        "poker not joined: command=reset, " <> connection_tag(),
      )
      send_server_message(
        connection,
        poker_protocol.correlate_vote_reply(
          poker_protocol.ProtocolErrorMessage("not_joined", not_joined_message),
          request_id,
        ),
      )
      mist.continue(state)
    }
    Some(handle) -> {
      use event <- with_room_reply(
        state,
        connection,
        poker.dispatch_with_boundary(
          handle.subject,
          poker.ResetRound,
          handle.session,
        ),
        request_id,
      )
      flush_queued_broadcasts(connection, handle)
      case event {
        poker.RoundReset(round_id) -> {
          logging.log(
            logging.Info,
            "poker round reset: room="
              <> poker_registry.room_id_to_string(handle.room_id)
              <> ", by="
              <> poker.participant_id_to_string(handle.participant_id),
          )
          // 直接応答は request_id で包み、クライアントが自分の reset の
          // 成否と、後続の自己エコー broadcast を数えられるようにする（#681）。
          send_server_message(
            connection,
            poker_protocol.correlate_vote_reply(
              poker_protocol.RoundReset(round_id),
              request_id,
            ),
          )
        }
        // `ResetRound` never yields any other event; kept for exhaustiveness
        // since `poker.PokerEvent` is shared across every room command.
        poker.ParticipantJoined(_)
        | poker.JoinRejected(_, _)
        | poker.ParticipantLeft(_)
        | poker.LeaveRejected(_, _)
        | poker.VoteRegistered(_)
        | poker.VoteRejected(_, _)
        | poker.RoundRevealed(_, _)
        | poker.ReplyBoundary -> Nil
      }
      mist.continue(state)
    }
  }
}

/// `websocket.gleam`'s `release_room` と同じ理由・実装（#116）。
pub fn release_room(
  registry_subject: Subject(poker_registry.Message),
  room_id: poker_registry.RoomId,
  room_subject: Subject(poker.Message),
) -> Nil {
  case process.subject_owner(registry_subject) {
    Ok(_pid) ->
      process.send(
        registry_subject,
        poker_registry.Release(room_id, room_subject),
      )
    Error(Nil) ->
      logging.log(
        logging.Warning,
        "poker registry unavailable, skipping release: room="
          <> poker_registry.room_id_to_string(room_id),
      )
  }
}

/// `websocket.gleam`'s `RoomUnavailableReason` と同じ理由・実装。
pub type RoomUnavailableReason {
  RoomLookupFailed
  RoomCapacityReached
  JoinTimedOut
  ReplyTimedOut
}

/// `websocket.gleam`'s `room_unavailable_message` と同じ理由・実装。
pub fn room_unavailable_message(reason: RoomUnavailableReason) -> String {
  case reason {
    RoomLookupFailed -> "The room could not be started. Please try again."
    RoomCapacityReached ->
      "The server is at room capacity. Try an existing room or wait until another room ends."
    JoinTimedOut -> "The room did not respond in time. Reconnect to try again."
    ReplyTimedOut -> "The room did not respond in time. Please try again."
  }
}

/// `websocket.gleam`'s `with_room` と同じ理由・実装（#32）。
fn with_room(
  state: ConnectionState,
  connection: WebsocketConnection,
  room_id: poker_registry.RoomId,
  next: fn(Subject(poker.Message)) -> Next(ConnectionState, ConnectionEvent),
) -> Next(ConnectionState, ConnectionEvent) {
  case poker_registry.lookup(state.registry, room_id) {
    Ok(room_subject) -> next(room_subject)
    Error(lookup_error) -> {
      logging.log(
        logging.Warning,
        "poker room unavailable: room="
          <> poker_registry.room_id_to_string(room_id),
      )
      let reason = case lookup_error {
        room_registry.CapacityReached -> RoomCapacityReached
        room_registry.Unavailable -> RoomLookupFailed
      }
      send_server_message(
        connection,
        poker_protocol.ProtocolErrorMessage(
          "room_unavailable",
          room_unavailable_message(reason),
        ),
      )
      mist.continue(state)
    }
  }
}

/// `websocket.gleam`'s `with_join_reply` と同じ理由・実装（#33 / #56 / #69 / #168）。
fn with_join_reply(
  registry_subject: Subject(poker_registry.Message),
  room_id: poker_registry.RoomId,
  room_subject: Subject(poker.Message),
  connection: WebsocketConnection,
  reply: Result(poker.PokerEvent, Nil),
  next: fn(poker.PokerEvent) -> Next(ConnectionState, ConnectionEvent),
) -> Next(ConnectionState, ConnectionEvent) {
  case reply {
    Ok(event) -> next(event)
    Error(Nil) -> {
      logging.log(
        logging.Warning,
        "poker room unavailable: room="
          <> poker_registry.room_id_to_string(room_id)
          <> ", reason=join_timed_out",
      )
      release_room(registry_subject, room_id, room_subject)
      send_server_message(
        connection,
        poker_protocol.ProtocolErrorMessage(
          "room_unavailable",
          room_unavailable_message(JoinTimedOut),
        ),
      )
      mist.stop()
    }
  }
}

/// `websocket.gleam`'s `with_room_reply` と同じ理由・実装（#33 / #100 / #570）。
/// クライアントへは `room_unavailable` ではなく専用の `room_busy` コードを送る
/// （`websocket.gleam` の `send_room_busy` 参照）。
fn with_room_reply(
  state: ConnectionState,
  connection: WebsocketConnection,
  reply: Result(poker.PokerEvent, Nil),
  request_id: Option(String),
  next: fn(poker.PokerEvent) -> Next(ConnectionState, ConnectionEvent),
) -> Next(ConnectionState, ConnectionEvent) {
  case reply {
    Ok(event) -> next(event)
    Error(Nil) -> {
      logging.log(
        logging.Warning,
        "poker room unavailable: room="
          <> case state.room {
          Some(handle) -> poker_registry.room_id_to_string(handle.room_id)
          None -> "unknown"
        }
          <> ", reason=reply_timed_out",
      )
      send_server_message(
        connection,
        poker_protocol.correlate_vote_reply(
          poker_protocol.ProtocolErrorMessage(
            "room_busy",
            room_unavailable_message(ReplyTimedOut),
          ),
          request_id,
        ),
      )
      mist.continue(ConnectionState(..state, room: None))
    }
  }
}

/// `websocket.gleam`'s `not_joined_message` と同じ理由・値。
pub const not_joined_message = "Join a room before sending this command."

fn send_not_joined_error(
  connection: WebsocketConnection,
  command: String,
) -> Nil {
  logging.log(
    logging.Info,
    "poker not joined: command=" <> command <> ", " <> connection_tag(),
  )
  send_server_message(
    connection,
    poker_protocol.ProtocolErrorMessage("not_joined", not_joined_message),
  )
}

fn send_server_message(
  connection: WebsocketConnection,
  message: poker_protocol.ServerMessage,
) -> Nil {
  case
    mist.send_text_frame(
      connection,
      poker_protocol.encode_server_message(message),
    )
  {
    Ok(Nil) -> Nil
    Error(reason) ->
      logging.log(
        logging.Warning,
        "poker server message send failed: reason="
          <> string.inspect(reason)
          <> " "
          <> connection_tag(),
      )
  }
}

/// Translates a `PokerEvent` broadcast from the poker room actor into the
/// wire message to send to other clients, or `None` when the event is a
/// rejection meant only for the connection that issued the command.
/// Mirrors `websocket.gleam`'s `room_event_to_server_message` (#24).
pub fn room_event_to_server_message(
  event: poker.PokerEvent,
) -> Option(poker_protocol.ServerMessage) {
  case event {
    poker.ParticipantJoined(participant) ->
      Some(
        poker_protocol.ParticipantJoined(to_wire_participant_view(
          participant,
          False,
        )),
      )
    poker.ParticipantLeft(id) ->
      Some(poker_protocol.ParticipantLeft(to_wire_participant_id(id)))
    poker.VoteRegistered(id) ->
      Some(poker_protocol.VoteRegistered(to_wire_participant_id(id)))
    poker.RoundRevealed(round_id, votes) ->
      Some(poker_protocol.RoundRevealed(
        round_id,
        list.map(votes, to_wire_revealed_vote),
      ))
    poker.RoundReset(round_id) -> Some(poker_protocol.RoundReset(round_id))
    poker.JoinRejected(_, _) -> None
    poker.LeaveRejected(_, _) -> None
    poker.VoteRejected(_, _) -> None
    poker.ReplyBoundary -> None
  }
}

/// Converts a domain `Participant` to its wire representation, including
/// whether it has voted this round. Mirrors `websocket.gleam`'s
/// `to_wire_participant` (#24).
pub fn to_wire_participant_view(
  participant: poker.Participant,
  has_voted: Bool,
) -> poker_protocol.ParticipantView {
  poker_protocol.ParticipantView(
    id: to_wire_participant_id(participant.id),
    display_name: participant.display_name,
    has_voted: has_voted,
  )
}

/// Converts a domain `ParticipantId` to its wire representation. Mirrors
/// `websocket.gleam`'s `to_wire_participant_id` (#24).
pub fn to_wire_participant_id(id: poker.ParticipantId) -> wire.ParticipantId {
  wire.participant_id(poker.participant_id_to_string(id))
}

/// The state sent to a joining client when `poker.get_state` times out right
/// after join. Distinct from `poker.new_state()` (which is "an empty room's
/// initial state") because the two mean different things here: this fallback
/// runs against a room that already exists and may already hold votes or a
/// `Revealed` round, so `phase: Voting` is not a neutral default — it is a
/// deliberately accepted lie about a phase we failed to observe (#357). The
/// wire protocol has no "unknown" phase, and this path only triggers on a
/// rare `get_state` timeout immediately after join, so extending the wire
/// protocol for it is not justified yet; revisit if this fallback is
/// observed in production logs.
pub fn fallback_state_after_get_state_timeout() -> poker.PokerState {
  poker.new_state()
}

/// Converts a domain `RoundPhase` to its wire representation.
pub fn to_wire_round_phase(
  phase: poker.RoundPhase,
) -> poker_protocol.RoundPhase {
  case phase {
    poker.Voting -> poker_protocol.Voting
    poker.Revealed -> poker_protocol.Revealed
  }
}

/// Converts a domain `RevealedVote` to its wire representation.
pub fn to_wire_revealed_vote(
  vote: poker.RevealedVote,
) -> poker_protocol.RevealedVote {
  poker_protocol.RevealedVote(
    participant_id: to_wire_participant_id(vote.participant_id),
    display_name: vote.display_name,
    value: option.map(vote.value, to_wire_card),
  )
}

/// Converts a domain `Card` to its wire representation. `poker.gleam` and
/// `poker_protocol.gleam` intentionally define distinct `Card` types per
/// ADR 0009, so this boundary makes the conversion explicit.
pub fn to_wire_card(card: poker.Card) -> poker_protocol.Card {
  case card {
    poker.Zero -> poker_protocol.Zero
    poker.One -> poker_protocol.One
    poker.Two -> poker_protocol.Two
    poker.Three -> poker_protocol.Three
    poker.Five -> poker_protocol.Five
    poker.Eight -> poker_protocol.Eight
    poker.Thirteen -> poker_protocol.Thirteen
    poker.TwentyOne -> poker_protocol.TwentyOne
    poker.QuestionMark -> poker_protocol.QuestionMark
    poker.Coffee -> poker_protocol.Coffee
  }
}

/// Converts a wire `Card` to its domain representation.
pub fn to_domain_card(card: poker_protocol.Card) -> poker.Card {
  case card {
    poker_protocol.Zero -> poker.Zero
    poker_protocol.One -> poker.One
    poker_protocol.Two -> poker.Two
    poker_protocol.Three -> poker.Three
    poker_protocol.Five -> poker.Five
    poker_protocol.Eight -> poker.Eight
    poker_protocol.Thirteen -> poker.Thirteen
    poker_protocol.TwentyOne -> poker.TwentyOne
    poker_protocol.QuestionMark -> poker.QuestionMark
    poker_protocol.Coffee -> poker.Coffee
  }
}
