import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// Wire-boundary pieces shared by `protocol.gleam` (buzzer) and
/// `poker_protocol.gleam` (Planning Poker): identifier types, join-field
/// validation, and the decode-error/encode skeletons. Per
/// `docs/duplication-inventory.md` 1.4 these were byte-identical in both
/// protocols; the message variants themselves stay app-specific.
pub type RoomId {
  RoomId(String)
}

pub fn room_id_to_string(id: RoomId) -> String {
  let RoomId(value) = id
  value
}

pub type ParticipantId {
  ParticipantId(String)
}

pub fn participant_id(value: String) -> ParticipantId {
  ParticipantId(value)
}

pub fn participant_id_to_string(id: ParticipantId) -> String {
  let ParticipantId(value) = id
  value
}

/// An explicit decode/protocol failure, returned instead of crashing the
/// calling process when a client sends an invalid or unknown message.
pub type ProtocolError {
  ProtocolError(code: String, message: String)
}

/// Maps a `json.parse` failure to a `ProtocolError`: a well-formed JSON
/// document of the wrong shape is `invalid_message`, anything else is
/// `malformed_json`.
pub fn decode_error(error: json.DecodeError) -> ProtocolError {
  case error {
    json.UnableToDecode(_) ->
      ProtocolError(
        code: "invalid_message",
        message: "Message did not match a known client message shape.",
      )
    _ ->
      ProtocolError(
        code: "malformed_json",
        message: "Message body was not valid JSON.",
      )
  }
}

/// The maximum accepted length for a trimmed `room_id` or `display_name`.
/// Chosen to comfortably fit any human-typed value while bounding the
/// per-participant memory/bandwidth cost of broadcasting `State`.
const max_field_length = 64

/// Content-validates an already-trimmed `join` message, reporting which field
/// is invalid instead of collapsing both cases into the generic
/// `invalid_message` shape error. A `room_id` failure takes priority over a
/// `display_name` failure when both are invalid, since `room_id` decides
/// which room the client would otherwise join.
pub fn validate_join(
  room_id: String,
  display_name: String,
) -> Result(#(RoomId, String), ProtocolError) {
  case validate_room_id(room_id) {
    Ok(room_id) ->
      validate_display_name(display_name)
      |> result.map(fn(display_name) { #(room_id, display_name) })
    Error(error) -> Error(error)
  }
}

/// Validates a trimmed display name on its own, for messages that do not
/// name a room (the buzzer's `create`, #767).
pub fn validate_display_name(
  display_name: String,
) -> Result(String, ProtocolError) {
  case is_valid_field(display_name) {
    True -> Ok(display_name)
    False ->
      Error(ProtocolError(
        code: "invalid_display_name",
        message: "display_name must be 1-64 characters (max 64 UTF-8 bytes) after trimming whitespace, without control characters.",
      ))
  }
}

/// Validates a trimmed room id on its own, for messages that name a room
/// without a display name (the buzzer's `resume`, #766).
pub fn validate_room_id(room_id: String) -> Result(RoomId, ProtocolError) {
  case is_valid_field(room_id) {
    True -> Ok(RoomId(room_id))
    False ->
      Error(ProtocolError(
        code: "invalid_room_id",
        message: "room_id must be 1-64 characters (max 64 UTF-8 bytes) after trimming whitespace, without control characters.",
      ))
  }
}

/// Whether `value` is 1-64 characters, at most 64 UTF-8 bytes, and free of
/// control characters. Room ids and display names reach the logs verbatim, so
/// a line break would let a client forge log lines (#1025).
pub fn is_valid_field(value: String) -> Bool {
  !string.is_empty(value)
  && string.length(value) <= max_field_length
  && string.byte_size(value) <= max_field_length
  && !list.any(string.to_utf_codepoints(value), is_control_or_line_break)
}

/// C0 (U+0000-U+001F), DEL and C1 (U+007F-U+009F), plus the line and paragraph
/// separators U+2028 and U+2029, which some log viewers also break lines on.
pub fn is_control_or_line_break(codepoint: UtfCodepoint) -> Bool {
  let code = string.utf_codepoint_to_int(codepoint)
  code <= 0x1f
  || { code >= 0x7f && code <= 0x9f }
  || code == 0x2028
  || code == 0x2029
}

pub fn encode_message(message: a, with to_json: fn(a) -> json.Json) -> String {
  message
  |> to_json
  |> json.to_string
}
