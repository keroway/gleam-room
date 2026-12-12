import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleamroom/wire.{
  type ParticipantId, type ProtocolError, type RoomId, ProtocolError,
  participant_id_to_string,
}

/// The wire-format client/server protocol boundary for Planning Poker.
///
/// Mirrors `protocol.gleam`'s boundary role for the buzzer (translating JSON
/// text to/from typed Gleam values, nothing more). Identifier types and join
/// validation are shared with the buzzer via `wire.gleam`; the message
/// variants and `Card` stay app-specific, and `Card`/`ParticipantId` here are
/// distinct from `poker.gleam`'s domain types of the same name — see
/// `docs/planning-poker.md` for the wire protocol this module implements.
/// The fixed card set from `docs/planning-poker.md`. A custom type (rather
/// than passing the wire strings through) so an invalid card is rejected at
/// this boundary and never reaches the domain layer.
pub type Card {
  Zero
  One
  Two
  Three
  Five
  Eight
  Thirteen
  TwentyOne
  QuestionMark
  Coffee
}

pub fn card_to_wire_string(card: Card) -> String {
  case card {
    Zero -> "0"
    One -> "1"
    Two -> "2"
    Three -> "3"
    Five -> "5"
    Eight -> "8"
    Thirteen -> "13"
    TwentyOne -> "21"
    QuestionMark -> "?"
    Coffee -> "coffee"
  }
}

pub fn card_from_wire_string(value: String) -> Result(Card, Nil) {
  case value {
    "0" -> Ok(Zero)
    "1" -> Ok(One)
    "2" -> Ok(Two)
    "3" -> Ok(Three)
    "5" -> Ok(Five)
    "8" -> Ok(Eight)
    "13" -> Ok(Thirteen)
    "21" -> Ok(TwentyOne)
    "?" -> Ok(QuestionMark)
    "coffee" -> Ok(Coffee)
    _ -> Error(Nil)
  }
}

pub type RoundPhase {
  Voting
  Revealed
}

fn round_phase_to_wire_string(phase: RoundPhase) -> String {
  case phase {
    Voting -> "voting"
    Revealed -> "revealed"
  }
}

/// A participant as shown in `state`/`participant_joined`: presence-only
/// vote information (`has_voted`), never the vote value itself — the wire
/// contract's "deliberate asymmetry" (see `docs/planning-poker.md`).
pub type ParticipantView {
  ParticipantView(id: ParticipantId, display_name: String, has_voted: Bool)
}

/// One participant's revealed vote. `value` is `None` for a participant who
/// never cast a vote this round, sent explicitly rather than omitted from
/// the list.
pub type RevealedVote {
  RevealedVote(
    participant_id: ParticipantId,
    display_name: String,
    value: Option(Card),
  )
}

/// A message sent from a client to the server.
pub type ClientMessage {
  Join(room_id: RoomId, display_name: String)
  Vote(card: Card)
  Reveal
  Reset
  /// Application-level keepalive (#764); never reaches the poker room.
  Ping
}

/// A message sent from the server to a client.
///
/// `State.votes` is always `[]` while `phase` is `Voting` (the
/// presence-only asymmetry `docs/planning-poker.md` describes still holds
/// pre-reveal via `participants`' `has_voted`). Once `phase` is `Revealed`,
/// `votes` carries every already-cast vote so a participant who joins after
/// reveal sees the same result other participants got from `RoundRevealed`
/// (#407).
pub type ServerMessage {
  /// Private direct reply; never used for room broadcasts.
  VoteReply(request_id: String, result: ServerMessage)
  State(
    phase: RoundPhase,
    participants: List(ParticipantView),
    votes: List(RevealedVote),
    round_id: Int,
  )
  ParticipantJoined(participant: ParticipantView)
  ParticipantLeft(participant_id: ParticipantId)
  VoteRegistered(participant_id: ParticipantId)
  RoundRevealed(round_id: Int, votes: List(RevealedVote))
  RoundReset(round_id: Int)
  /// Direct reply to `Ping` (#764).
  Pong
  ProtocolErrorMessage(code: String, message: String)
  /// A vote rejected before dispatch (rate limit). Carries the rejected card
  /// so a client with several unanswered votes can tell which one was
  /// refused (#659). Other errors never name the message they refuse.
  RejectedVoteMessage(code: String, message: String, card: Card)
}

/// An intermediate shape-only decode result, kept distinct from
/// `ClientMessage` so `join`/`vote` content validation (trimming, length
/// limits, card membership) happens after shape decoding succeeds, mirroring
/// `protocol.gleam`'s `validate_join` split.
type RawClientMessage {
  RawJoin(room_id: String, display_name: String)
  RawVote(value: String)
  RawReveal
  RawReset
  RawPing
}

pub fn decode_client_message(
  from json_string: String,
) -> Result(ClientMessage, ProtocolError) {
  case json.parse(from: json_string, using: client_message_decoder()) {
    Ok(RawJoin(raw_room_id, raw_display_name)) -> {
      let room_id = string.trim(raw_room_id) |> string.uppercase
      let display_name = string.trim(raw_display_name)
      wire.validate_join(room_id, display_name)
      |> result.map(fn(joined) { Join(joined.0, joined.1) })
    }
    Ok(RawVote(raw_value)) -> validate_vote(raw_value)
    Ok(RawReveal) -> Ok(Reveal)
    Ok(RawReset) -> Ok(Reset)
    Ok(RawPing) -> Ok(Ping)
    Error(error) -> Error(wire.decode_error(error))
  }
}

fn client_message_decoder() -> decode.Decoder(RawClientMessage) {
  use message_type <- decode.field("type", decode.string)
  case message_type {
    "join" -> join_decoder()
    "vote" -> vote_decoder()
    "reveal" -> decode.success(RawReveal)
    "reset" -> decode.success(RawReset)
    "ping" -> decode.success(RawPing)
    _ -> decode.failure(RawReveal, "ClientMessage")
  }
}

fn join_decoder() -> decode.Decoder(RawClientMessage) {
  use raw_room_id <- decode.field("room_id", decode.string)
  use raw_display_name <- decode.field("display_name", decode.string)
  decode.success(RawJoin(raw_room_id, raw_display_name))
}

fn vote_decoder() -> decode.Decoder(RawClientMessage) {
  use raw_value <- decode.field("value", decode.string)
  decode.success(RawVote(raw_value))
}

fn validate_vote(raw_value: String) -> Result(ClientMessage, ProtocolError) {
  case card_from_wire_string(raw_value) {
    Ok(card) -> Ok(Vote(card))
    Error(Nil) ->
      Error(ProtocolError(
        code: "invalid_card",
        message: "value must be one of the fixed card set.",
      ))
  }
}

/// Read correlation independently of card validation so invalid-card errors can
/// also acknowledge a vote. Missing/invalid IDs retain the legacy reply format.
pub fn vote_request_id(text: String) -> Option(String) {
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use id <- decode.field("request_id", decode.string)
    // reset も同じ相関 ID で直接応答を識別できるようにする（#681）。
    case
      { kind == "vote" || kind == "reset" }
      && string.length(id) > 0
      && string.length(id) <= 64
    {
      True -> decode.success(id)
      False -> decode.failure("", "vote/reset request_id (1-64 characters)")
    }
  }
  case json.parse(text, decoder) {
    Ok(id) -> Some(id)
    Error(_) -> None
  }
}

pub fn correlate_vote_reply(
  message: ServerMessage,
  request_id: Option(String),
) -> ServerMessage {
  case request_id {
    Some(id) -> VoteReply(id, message)
    None -> message
  }
}

pub fn encode_server_message(message: ServerMessage) -> String {
  wire.encode_message(message, with: server_message_to_json)
}

fn server_message_to_json(message: ServerMessage) -> json.Json {
  case message {
    VoteReply(id, result) ->
      json.object([
        #("type", json.string("vote_reply")),
        #("request_id", json.string(id)),
        #("result", server_message_to_json(result)),
      ])
    State(phase, participants, votes, round_id) ->
      json.object([
        #("type", json.string("state")),
        #("round_id", json.int(round_id)),
        #("phase", json.string(round_phase_to_wire_string(phase))),
        #("participants", json.array(participants, participant_view_to_json)),
        #("votes", json.array(votes, revealed_vote_to_json)),
      ])
    ParticipantJoined(participant) ->
      json.object([
        #("type", json.string("participant_joined")),
        #("participant", participant_view_to_json(participant)),
      ])
    ParticipantLeft(left_participant_id) ->
      json.object([
        #("type", json.string("participant_left")),
        #(
          "participant_id",
          json.string(participant_id_to_string(left_participant_id)),
        ),
      ])
    VoteRegistered(voted_participant_id) ->
      json.object([
        #("type", json.string("vote_registered")),
        #(
          "participant_id",
          json.string(participant_id_to_string(voted_participant_id)),
        ),
      ])
    RoundRevealed(round_id, votes) ->
      json.object([
        #("type", json.string("revealed")),
        #("round_id", json.int(round_id)),
        #("votes", json.array(votes, revealed_vote_to_json)),
      ])
    RoundReset(round_id) ->
      json.object([
        #("type", json.string("round_reset")),
        #("round_id", json.int(round_id)),
      ])
    Pong -> json.object([#("type", json.string("pong"))])
    ProtocolErrorMessage(code, message) ->
      json.object([
        #("type", json.string("error")),
        #("code", json.string(code)),
        #("message", json.string(message)),
      ])
    RejectedVoteMessage(code, message, card) ->
      json.object([
        #("type", json.string("error")),
        #("code", json.string(code)),
        #("message", json.string(message)),
        #("value", json.string(card_to_wire_string(card))),
      ])
  }
}

fn participant_view_to_json(participant: ParticipantView) -> json.Json {
  json.object([
    #("participant_id", json.string(participant_id_to_string(participant.id))),
    #("display_name", json.string(participant.display_name)),
    #("has_voted", json.bool(participant.has_voted)),
  ])
}

fn revealed_vote_to_json(vote: RevealedVote) -> json.Json {
  json.object([
    #(
      "participant_id",
      json.string(participant_id_to_string(vote.participant_id)),
    ),
    #("display_name", json.string(vote.display_name)),
    #("value", case vote.value {
      Some(card) -> json.string(card_to_wire_string(card))
      None -> json.null()
    }),
  ])
}
