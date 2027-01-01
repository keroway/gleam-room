import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleamroom/poker_protocol.{
  Coffee, Eight, Five, Join, ParticipantJoined, ParticipantLeft, ParticipantView,
  ProtocolErrorMessage, Reset, Reveal, Revealed, RevealedVote, RoundReset,
  RoundRevealed, State, Vote, VoteRegistered, Voting,
}
import gleamroom/wire.{ParticipantId, ProtocolError, RoomId}

pub fn vote_correlation_test() {
  assert poker_protocol.vote_request_id(
      "{\"type\":\"vote\",\"value\":\"invalid\",\"request_id\":\"v1\"}",
    )
    == Some("v1")
  assert poker_protocol.vote_request_id("{\"type\":\"vote\",\"value\":\"8\"}")
    == None
  assert poker_protocol.vote_request_id(
      "{\"type\":\"reveal\",\"request_id\":\"v1\"}",
    )
    == None
  assert poker_protocol.vote_request_id("{\"type\":\"vote\",\"request_id\":3}")
    == None
  assert poker_protocol.vote_request_id(
      "{\"type\":\"vote\",\"request_id\":\"\"}",
    )
    == None
  assert poker_protocol.vote_request_id(
      "{\"type\":\"vote\",\"request_id\":\"" <> string.repeat("a", 65) <> "\"}",
    )
    == None
  assert poker_protocol.vote_request_id(
      "{\"type\":\"reset\",\"request_id\":\"r1\"}",
    )
    == Some("r1")
  assert poker_protocol.encode_server_message(
      poker_protocol.correlate_vote_reply(RoundReset(2), Some("r1")),
    )
    == "{\"type\":\"vote_reply\",\"request_id\":\"r1\",\"result\":{\"type\":\"round_reset\",\"round_id\":2}}"
  let accepted = VoteRegistered(ParticipantId("p1"))
  assert poker_protocol.correlate_vote_reply(accepted, None) == accepted
  assert poker_protocol.encode_server_message(
      poker_protocol.correlate_vote_reply(accepted, Some("v1")),
    )
    == "{\"type\":\"vote_reply\",\"request_id\":\"v1\",\"result\":{\"type\":\"vote_registered\",\"participant_id\":\"p1\"}}"
}

pub fn decode_join_test() {
  let json =
    "{\"type\":\"join\",\"room_id\":\"ABCD\",\"display_name\":\"Alice\"}"

  assert poker_protocol.decode_client_message(json)
    == Ok(Join(RoomId("ABCD"), "Alice"))
}

pub fn decode_join_trims_and_normalizes_room_id_test() {
  let json =
    "{\"type\":\"join\",\"room_id\":\" abCD \",\"display_name\":\" Alice \"}"

  assert poker_protocol.decode_client_message(json)
    == Ok(Join(RoomId("ABCD"), "Alice"))
}

pub fn decode_join_missing_room_id_test() {
  let json = "{\"type\":\"join\",\"display_name\":\"Alice\"}"

  assert poker_protocol.decode_client_message(json)
    == Error(ProtocolError(
      code: "invalid_message",
      message: "Message did not match a known client message shape.",
    ))
}

pub fn decode_join_missing_display_name_test() {
  let json = "{\"type\":\"join\",\"room_id\":\"ABCD\"}"

  assert poker_protocol.decode_client_message(json)
    == Error(ProtocolError(
      code: "invalid_message",
      message: "Message did not match a known client message shape.",
    ))
}

pub fn decode_join_empty_room_id_test() {
  let json = "{\"type\":\"join\",\"room_id\":\"\",\"display_name\":\"Alice\"}"

  assert poker_protocol.decode_client_message(json)
    == Error(ProtocolError(
      code: "invalid_room_id",
      message: "room_id must be 1-64 characters (max 64 UTF-8 bytes) after trimming whitespace, without control characters.",
    ))
}

pub fn decode_join_empty_display_name_test() {
  let json = "{\"type\":\"join\",\"room_id\":\"ABCD\",\"display_name\":\"\"}"

  assert poker_protocol.decode_client_message(json)
    == Error(ProtocolError(
      code: "invalid_display_name",
      message: "display_name must be 1-64 characters (max 64 UTF-8 bytes) after trimming whitespace, without control characters.",
    ))
}

pub fn decode_join_room_id_over_max_length_test() {
  let too_long = string.repeat("a", 65)
  let json =
    "{\"type\":\"join\",\"room_id\":\""
    <> too_long
    <> "\",\"display_name\":\"Alice\"}"

  assert poker_protocol.decode_client_message(json)
    == Error(ProtocolError(
      code: "invalid_room_id",
      message: "room_id must be 1-64 characters (max 64 UTF-8 bytes) after trimming whitespace, without control characters.",
    ))
}

pub fn decode_join_display_name_multibyte_within_grapheme_limit_but_over_byte_limit_test() {
  // Each "あ" is 1 grapheme but 3 UTF-8 bytes, so 64 of them stay within the
  // grapheme-length limit while exceeding the byte-size limit (mirrors the
  // buzzer's #265 regression test in protocol_test.gleam).
  let too_long_in_bytes = string.repeat("あ", 64)
  let json =
    "{\"type\":\"join\",\"room_id\":\"ABCD\",\"display_name\":\""
    <> too_long_in_bytes
    <> "\"}"

  assert poker_protocol.decode_client_message(json)
    == Error(ProtocolError(
      code: "invalid_display_name",
      message: "display_name must be 1-64 characters (max 64 UTF-8 bytes) after trimming whitespace, without control characters.",
    ))
}

pub fn decode_join_rejects_control_characters_test() {
  list.each(["\\n", "\\u001b", "\\u009f", "\\u2028"], fn(escape) {
    let assert Error(ProtocolError(code: "invalid_room_id", ..)) =
      poker_protocol.decode_client_message(
        "{\"type\":\"join\",\"room_id\":\"AB"
        <> escape
        <> "CD\",\"display_name\":\"Alice\"}",
      )
    let assert Error(ProtocolError(code: "invalid_display_name", ..)) =
      poker_protocol.decode_client_message(
        "{\"type\":\"join\",\"room_id\":\"ABCD\",\"display_name\":\"Al"
        <> escape
        <> "ice\"}",
      )
  })
}

pub fn decode_join_accepts_japanese_and_emoji_test() {
  let json = "{\"type\":\"join\",\"room_id\":\"会議室\",\"display_name\":\"太郎👨‍👩‍👧\"}"

  assert poker_protocol.decode_client_message(json)
    == Ok(Join(RoomId("会議室"), "太郎👨‍👩‍👧"))
}

pub fn decode_vote_test() {
  assert poker_protocol.decode_client_message(
      "{\"type\":\"vote\",\"value\":\"5\"}",
    )
    == Ok(Vote(Five))
}

pub fn decode_vote_question_mark_test() {
  assert poker_protocol.decode_client_message(
      "{\"type\":\"vote\",\"value\":\"?\"}",
    )
    == Ok(Vote(poker_protocol.QuestionMark))
}

pub fn decode_vote_coffee_test() {
  assert poker_protocol.decode_client_message(
      "{\"type\":\"vote\",\"value\":\"coffee\"}",
    )
    == Ok(Vote(Coffee))
}

pub fn decode_vote_invalid_card_test() {
  assert poker_protocol.decode_client_message(
      "{\"type\":\"vote\",\"value\":\"100\"}",
    )
    == Error(ProtocolError(
      code: "invalid_card",
      message: "value must be one of the fixed card set.",
    ))
}

pub fn decode_reveal_test() {
  assert poker_protocol.decode_client_message("{\"type\":\"reveal\"}")
    == Ok(Reveal)
}

pub fn decode_ping_test() {
  assert poker_protocol.decode_client_message("{\"type\":\"ping\"}")
    == Ok(poker_protocol.Ping)
}

pub fn encode_pong_test() {
  assert poker_protocol.encode_server_message(poker_protocol.Pong)
    == "{\"type\":\"pong\"}"
}

pub fn decode_reset_test() {
  assert poker_protocol.decode_client_message("{\"type\":\"reset\"}")
    == Ok(Reset)
}

pub fn decode_unknown_type_test() {
  assert poker_protocol.decode_client_message("{\"type\":\"shout\"}")
    == Error(ProtocolError(
      code: "invalid_message",
      message: "Message did not match a known client message shape.",
    ))
}

pub fn decode_missing_vote_value_test() {
  assert poker_protocol.decode_client_message("{\"type\":\"vote\"}")
    == Error(ProtocolError(
      code: "invalid_message",
      message: "Message did not match a known client message shape.",
    ))
}

pub fn decode_malformed_json_test() {
  assert poker_protocol.decode_client_message("{not json")
    == Error(ProtocolError(
      code: "malformed_json",
      message: "Message body was not valid JSON.",
    ))
}

// The expected strings are the fixed card set in docs/planning-poker.md.
// Keep them literal: a round-trip alone misses a string changed in both
// directions (#1030).
pub fn card_wire_string_test() {
  let cards = [
    #(poker_protocol.Zero, "0"),
    #(poker_protocol.One, "1"),
    #(poker_protocol.Two, "2"),
    #(poker_protocol.Three, "3"),
    #(Five, "5"),
    #(Eight, "8"),
    #(poker_protocol.Thirteen, "13"),
    #(poker_protocol.TwentyOne, "21"),
    #(poker_protocol.QuestionMark, "?"),
    #(Coffee, "coffee"),
  ]

  list.each(cards, fn(pair) {
    let #(card, wire) = pair
    assert poker_protocol.card_to_wire_string(card) == wire
    assert poker_protocol.card_from_wire_string(wire) == Ok(card)
  })
}

pub fn encode_state_test() {
  let message =
    State(
      phase: Voting,
      participants: [ParticipantView(ParticipantId("p1"), "Alice", True)],
      votes: [],
      round_id: 1,
    )

  assert poker_protocol.encode_server_message(message)
    == "{\"type\":\"state\",\"round_id\":1,\"phase\":\"voting\",\"participants\":[{\"participant_id\":\"p1\",\"display_name\":\"Alice\",\"has_voted\":true}],\"votes\":[]}"
}

pub fn encode_state_revealed_phase_test() {
  let message =
    State(
      phase: Revealed,
      participants: [ParticipantView(ParticipantId("p1"), "Alice", True)],
      votes: [],
      round_id: 3,
    )

  assert poker_protocol.encode_server_message(message)
    == "{\"type\":\"state\",\"round_id\":3,\"phase\":\"revealed\",\"participants\":[{\"participant_id\":\"p1\",\"display_name\":\"Alice\",\"has_voted\":true}],\"votes\":[]}"
}

/// Revealed中のjoinで、既に確定した投票値を受け取れることを固定する（#407）。
pub fn encode_state_revealed_phase_with_votes_test() {
  let message =
    State(
      phase: Revealed,
      participants: [ParticipantView(ParticipantId("p1"), "Alice", True)],
      votes: [
        RevealedVote(ParticipantId("p1"), "Alice", Some(Five)),
        RevealedVote(ParticipantId("p2"), "Bob", None),
      ],
      round_id: 1,
    )

  assert poker_protocol.encode_server_message(message)
    == "{\"type\":\"state\",\"round_id\":1,\"phase\":\"revealed\",\"participants\":[{\"participant_id\":\"p1\",\"display_name\":\"Alice\",\"has_voted\":true}],\"votes\":[{\"participant_id\":\"p1\",\"display_name\":\"Alice\",\"value\":\"5\"},{\"participant_id\":\"p2\",\"display_name\":\"Bob\",\"value\":null}]}"
}

pub fn encode_participant_joined_test() {
  let message =
    ParticipantJoined(ParticipantView(ParticipantId("p1"), "Alice", False))

  assert poker_protocol.encode_server_message(message)
    == "{\"type\":\"participant_joined\",\"participant\":{\"participant_id\":\"p1\",\"display_name\":\"Alice\",\"has_voted\":false}}"
}

pub fn encode_participant_left_test() {
  assert poker_protocol.encode_server_message(
      ParticipantLeft(ParticipantId("p1")),
    )
    == "{\"type\":\"participant_left\",\"participant_id\":\"p1\"}"
}

pub fn encode_vote_registered_test() {
  assert poker_protocol.encode_server_message(
      VoteRegistered(ParticipantId("p1")),
    )
    == "{\"type\":\"vote_registered\",\"participant_id\":\"p1\"}"
}

pub fn encode_revealed_with_vote_test() {
  let message =
    RoundRevealed(1, [RevealedVote(ParticipantId("p1"), "Alice", Some(Five))])

  assert poker_protocol.encode_server_message(message)
    == "{\"type\":\"revealed\",\"round_id\":1,\"votes\":[{\"participant_id\":\"p1\",\"display_name\":\"Alice\",\"value\":\"5\"}]}"
}

pub fn encode_revealed_without_vote_test() {
  let message =
    RoundRevealed(1, [RevealedVote(ParticipantId("p1"), "Alice", None)])

  assert poker_protocol.encode_server_message(message)
    == "{\"type\":\"revealed\",\"round_id\":1,\"votes\":[{\"participant_id\":\"p1\",\"display_name\":\"Alice\",\"value\":null}]}"
}

pub fn encode_round_reset_test() {
  assert poker_protocol.encode_server_message(RoundReset(2))
    == "{\"type\":\"round_reset\",\"round_id\":2}"
}

pub fn encode_error_test() {
  let message = ProtocolErrorMessage("invalid_card", "bad card")

  assert poker_protocol.encode_server_message(message)
    == "{\"type\":\"error\",\"code\":\"invalid_card\",\"message\":\"bad card\"}"
}

pub fn encode_rejected_vote_test() {
  assert poker_protocol.encode_server_message(
      poker_protocol.RejectedVoteMessage(
        "rate_limited",
        "slow down",
        poker_protocol.Eight,
      ),
    )
    == "{\"type\":\"error\",\"code\":\"rate_limited\",\"message\":\"slow down\",\"value\":\"8\"}"
}

pub fn encode_error_already_joined_test() {
  assert poker_protocol.encode_server_message(ProtocolErrorMessage(
      "already_joined",
      "This connection has already joined a room.",
    ))
    == "{\"type\":\"error\",\"code\":\"already_joined\",\"message\":\"This connection has already joined a room.\"}"
}

pub fn encode_error_room_full_test() {
  assert poker_protocol.encode_server_message(ProtocolErrorMessage(
      "room_full",
      "This room has reached its maximum number of participants.",
    ))
    == "{\"type\":\"error\",\"code\":\"room_full\",\"message\":\"This room has reached its maximum number of participants.\"}"
}

pub fn encode_error_not_joined_test() {
  assert poker_protocol.encode_server_message(ProtocolErrorMessage(
      "not_joined",
      "Join a room before sending this command.",
    ))
    == "{\"type\":\"error\",\"code\":\"not_joined\",\"message\":\"Join a room before sending this command.\"}"
}

pub fn encode_error_room_unavailable_test() {
  assert poker_protocol.encode_server_message(ProtocolErrorMessage(
      "room_unavailable",
      "The room is temporarily unavailable.",
    ))
    == "{\"type\":\"error\",\"code\":\"room_unavailable\",\"message\":\"The room is temporarily unavailable.\"}"
}

pub fn encode_error_binary_frame_test() {
  assert poker_protocol.encode_server_message(ProtocolErrorMessage(
      "binary_frame",
      "Binary frames are not supported.",
    ))
    == "{\"type\":\"error\",\"code\":\"binary_frame\",\"message\":\"Binary frames are not supported.\"}"
}

pub fn encode_error_rate_limited_test() {
  assert poker_protocol.encode_server_message(ProtocolErrorMessage(
      "rate_limited",
      "Too many messages. Please slow down.",
    ))
    == "{\"type\":\"error\",\"code\":\"rate_limited\",\"message\":\"Too many messages. Please slow down.\"}"
}

pub fn encode_error_frame_too_large_test() {
  assert poker_protocol.encode_server_message(ProtocolErrorMessage(
      "frame_too_large",
      "Message exceeds the maximum allowed size.",
    ))
    == "{\"type\":\"error\",\"code\":\"frame_too_large\",\"message\":\"Message exceeds the maximum allowed size.\"}"
}

pub fn encode_error_not_voting_phase_test() {
  assert poker_protocol.encode_server_message(ProtocolErrorMessage(
      "not_voting_phase",
      "This action is not allowed outside the voting phase.",
    ))
    == "{\"type\":\"error\",\"code\":\"not_voting_phase\",\"message\":\"This action is not allowed outside the voting phase.\"}"
}
