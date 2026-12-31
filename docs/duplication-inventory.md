# Duplication inventory: buzzer vs Planning Poker

- Status: Informational (no code changes)
- Date: 2026-08-27
- Related: ADR 0009 (`docs/adr/0009-duplicate-before-extracting.md`), issue #284

## Purpose

Roadmap step 3 (Planning Poker) is done. Before step 4 (extracting reusable
room/presence/lifecycle primitives) starts, this document records what
actually turned out to be duplicated between the buzzer and Planning Poker
implementations, and what turned out to differ. ADR 0009 predicted where the
duplication would land; this inventory checks that prediction against the
real code and gives whoever picks up step 4 a starting classification.

This document does not implement any extraction. Per CLAUDE.md's
Generalization rule and ADR 0009's "Future triggers", step 4 should start
from this inventory rather than from the buzzer alone.

## How to read the classification

Each item below is marked:

- **抽出すべき** — logic is domain-independent and duplication is close to
  exact; low risk to generalize.
- **抽出すべきでない** — the two applications differ in shape here on
  purpose; forcing a shared abstraction would fight the domain.
- **判断保留** — duplication exists but generalizing it costs a real design
  change (e.g. losing Gleam's case-exhaustiveness checking, or introducing a
  function-value-injection boundary); worth a dedicated spike before step 4
  commits to an approach.

## 1. Actually duplicated

以下の行範囲は commit `9670769` 時点のもの。#352 のような後続変更で個々の
節がズレることがあり、1.1 は #381・#382・#513・#524、1.2 は #531、1.3 は
#383・#554、1.4 は #385・#556、1.5 は #542・#543・#544、1.6 は #386・#424・
#555、1.7 は #568 でそのズレ(または baseline からの誤り)を確認しており、
本コミット(2026-09-17)で全節(1.1〜1.7)を再検証・更新した。#387 を受けて
`scripts/check-duplication-inventory-refs.js`(`just check`/CI から実行)が
`file:line` 引用の範囲外参照と、直前に挙げた識別子がその範囲に存在するかを
機械的に検証するようになった。#891 で、挙げた識別子の定義を途中で切る引用も
検出するようにし、1.3〜1.5 の引用を直した。それでも識別子とcode行の対応関係
すべては検証できないため、次に着手する人は引用箇所を開いて内容が見出しと
一致するか目視でも確認すること。

### 1.1 Registry layer — `registry.gleam` vs `poker_registry.gleam`

**抽出すべき.**

The two registries were the same actor logic with the room message type
substituted. **Extracted in #586** into `room_registry.gleam`, generic over the
room message type `m`; `registry.gleam` / `poker_registry.gleam` keep only
their own `Message` type, `State` (`core` + `self`), the `Health`/`Release`
spawn glue (which calls the room-specific `get_snapshot` /
`shutdown_if_empty`), and the public `health`/`lookup` API:

- `RoomId` opaque type, its accessors, and `LookupError` — now one shared type
  (`registry.RoomId` / `poker_registry.RoomId` are aliases).
- Trapped-exit classification (`classify_exit`).
- Actor `build` (trap_exits, `select_trapped_exits`).
- `Lookup` capacity check, room startup, and `subject_owner` monitored
  registration (`room_registry.lookup`).
- `RoomDown` ABA-safe dict cleanup (`room_registry.room_down`).
- `Release`/`RoomEmptyChecked` ABA guard (`is_registered`, `close_if_empty`).
- `Health`/`RoomProbed` probe tracking with the `probe_in_flight` guard from
  #269 (`begin_probes`, `record_probe`).

Log strings keep their `poker ` prefix via a `label` argument.

Update (#391 / PR #399, superseded by #586): `poker_registry.gleam` still does
`import gleamroom/registry` solely for `registry.get_default_max_rooms()`
(`poker_registry.gleam:82,90,131`), a narrow one-value dependency on the
default capacity.

Resolution of the open question: `RoomId` became one shared type. Mixing a
buzzer id into a poker registry call is not a type error any more, but the two
registries are separate processes with separate subjects, so a mix-up can only
come from calling the wrong registry, which the `Subject(Message)` type
already prevents.

### 1.2 `call.gleam` — already shared

**対象外（既に共有済み）.** `call.try_call`, `call.try_call_classified`,
`classify`, and `Failure` live in one module and are imported by both sides
(`registry.gleam:9`, `poker_registry.gleam:7`, `room.gleam:11`,
`poker.gleam:7`). This is the existing precedent for how a shared boundary
in this codebase looks; use it as the template when extracting the registry
layer in 1.1.

### 1.3 Session lifecycle inside the room actor — `room.gleam` vs `poker.gleam`

**判断保留.**

Duplicated infrastructure (not domain state machine):

- The `select_monitors`-based `SessionDown` wiring in `start` (the buzzer's
  is in `start_room`) (`room.gleam:1164-1208`, `poker.gleam:333-358`).
- Monitor bookkeeping. Poker keeps `sessions: Dict(process.Pid, List(#(String,
  process.Monitor)))` with `update_sessions` (`poker.gleam:462-516`). **Since
  #766 the buzzer diverged**: it keeps one monitor per participant
  `Attachment`, set and released by `attach`/`release_attachment`
  (`room.gleam:1645-1676`), because a participant can now outlive and change
  its connection.
- Broadcasting: Poker's `broadcast_all` (`poker.gleam:519-526`) vs the
  buzzer's `broadcast_to_attached` (`room.gleam:1881-1898`), which skips
  participants within the resume grace (#766).
- `SessionDown` handler (`room.gleam:1346-1378`, `poker.gleam:381-427`) and
  `ShutdownIfEmpty` handler (`room.gleam:1379-1391`, `poker.gleam:428-439`).
  The buzzer's `SessionDown` now marks the participant disconnected and
  starts a grace timer instead of removing them (#766).
- Public `dispatch`/`shutdown_if_empty` API delegating through
  `call.try_call` (`room.gleam:1908-2027`, `poker.gleam:590-653`).
- `apply_join` validation shape: same `max_display_name_length = 64` /
  `max_participants = 64` constants and the same three-way branch
  (`room.gleam:688-751`, `poker.gleam:146-182`); `is_valid_display_name` is
  identical.

Why this is deferred rather than classified "抽出すべき": generalizing it
means expressing "this event is a join/leave" independently of each
application's full event type. Gleam's `case` exhaustiveness check today
guarantees that adding a new event variant to `RoomEvent`/`PokerEvent` forces
every consumer to handle it. A generic session-lifecycle module would need
either a conversion function (`event -> Option(JoinedOrLeft)`) injected per
application, or some other indirection — either way, that guarantee weakens
for whoever adds the next event variant.

To resolve before committing to an approach:

- Check whether an event was ever added to one room type without the
  corresponding session-lifecycle update landing in the other (git/issue
  history) — evidence that the current duplication is already causing
  drift, not just LOC duplication.
- Estimate the actual line count this would remove (roughly 100 lines per
  module today) against the design cost of the injected conversion.

Investigated (2026-09-17, #406):

- **No drift found.** Every session-lifecycle-related fix in git/issue
  history landed in both files in the same commit: the ghost-participant
  rejoin fix (#507, commit `7a874a5`) and the `SessionDown` `Error(Nil)`
  debug-log fix (#492, commit `18ffb10`) both touched `room.gleam` and
  `poker.gleam` together. No case was found where a session-lifecycle
  change landed in one room type without the corresponding update in the
  other. `room.gleam`-only commits in this area either predate
  `poker.gleam`'s creation (#287/#288, 2026-08-26) or are buzzer-domain-only
  changes with no poker equivalent to drift against (e.g. `GetState`/#240's
  atomic buzz-snapshot read, `GetBuzzSnapshot` removal/#362).
- **LOC estimate was off.** Summing the cited ranges above gives ~316 lines
  in `room.gleam` and ~225 lines in `poker.gleam`, not the "roughly 100
  lines per module" this section previously estimated (~2-3x understated).
- **Conclusion: stays 判断保留.** The absence of drift so far is evidence
  the duplication hasn't caused a *maintenance* problem yet, but it doesn't
  change the design cost argument above (a generic session-lifecycle module
  still needs an injected `event -> Option(JoinedOrLeft)` conversion that
  weakens Gleam's `case` exhaustiveness guarantee for future event
  variants). The corrected, larger LOC count is a data point in favor of
  extracting if/when someone does a dedicated design spike for the
  conversion-function approach, but on its own it doesn't resolve the
  question this section defers.

### 1.4 Wire protocol boundary — `protocol.gleam` vs `poker_protocol.gleam`

**抽出すべき（部分的）**, for the parts listed below only. **抽出済み (#587)**:
all of the following now live in `gleamroom/wire.gleam` and both protocol
modules use it.

- `RoomId`/`ParticipantId` types and accessors (`wire.gleam:11-31`).
- `max_field_length = 64` and `is_valid_field` (trim, 1-64 char/byte check,
  no control characters) (`wire.gleam:60,110-115`).
- `validate_join` (room_id-first error precedence) (`wire.gleam:62-77`,
  including the comment).
- The `json.UnableToDecode`/error branching shape and `ProtocolError` type
  (`wire.gleam:33-37`, `wire.gleam:39-55` for `decode_error`).
- The json-to-string skeleton behind `encode_server_message`, now
  `encode_message` (`wire.gleam:127-131`).

This is pure string validation with no domain knowledge attached, which
makes it the lowest-risk extraction candidate alongside the registry layer.

**抽出すべきでない** for `ClientMessage`/`ServerMessage` variants themselves
(`Join`/`Buzz`/`Reset` vs `Join`/`Vote`/`Reveal`/`Reset`), `Card`, and
`RoundPhase` — these are the wire-level expression of each application's
actual domain and are the reason the two protocols exist separately.

### 1.5 WebSocket transport — `websocket.gleam` vs `poker_websocket.gleam`

**抽出すべき** for the domain-independent transport-guard functions;
**判断保留** for the room-interaction skeleton.

Extracted in #588 into `src/gleamroom/ws_guard.gleam` (pure functions and
constants only, no `ConnectionState`): `default_heartbeat_interval_ms`,
`origin_allowed`/`origin_header_allowed`, `heartbeat_outcome`,
`frame_size_outcome`/`frame_size_outcome_for_byte_size` (`max_text_frame_bytes
= 2048`), `message_rate_outcome` (`max_messages_per_heartbeat_window = 30`),
the `binary_frame`/`frame_too_large`/`rate_limited` code-and-message pairs,
`connection_tag`, and `new_participant_id`.

Still duplicated because they read or update `ConnectionState` (whose
`ConnectionEvent`/registry types differ per app), left in place by #588:

- `on_init` heartbeat subject + `send_after` scheduling
  (`websocket.gleam:130-150`, `poker_websocket.gleam:116-139`).
- `mark_active`/`record_message` (`websocket.gleam:258-269`,
  `poker_websocket.gleam:228-239`).
- `handle_heartbeat_tick` (`websocket.gleam:274-298`,
  `poker_websocket.gleam:242-269`).

Judgment-deferred, larger-scope duplication:

- `release_room` (`websocket.gleam:1405-1420`,
  `poker_websocket.gleam:836-854`) and the `with_existing_room`/`with_join_reply`/
  `with_room_reply` family (`websocket.gleam:1459-1600`,
  `poker_websocket.gleam:876-972`; poker's counterpart of
  `with_existing_room` is `with_room`) — these encode "how to talk to a room
  actor" but reference the concrete `room.Message`/`poker.Message`,
  `room.ParticipantId`/room event subject types via `ConnectionState`.
  Generalizing this needs a room-operations interface (dispatch function,
  leave-command constructor, `shutdown_if_empty`) injected as function
  values, similar in shape to the registry work in 1.1 but larger because it
  spans the `mist.websocket` callback shape (`on_init`/`on_close`/
  `handle_message`). Treat as a follow-up spike, not bundled with the
  low-risk transport-guard extraction above.

**抽出すべきでない**: `handle_join`'s constructed `State` payload shape,
`handle_buzz`/`handle_reset` vs `handle_vote`/`handle_reveal`/`handle_reset`
themselves, `room_event_to_server_message`'s variant mapping, and
`VoteRejectReason`'s `RoundAlreadyRevealed` (no buzzer equivalent) — these
are the actual command/event surface of each application.

### 1.6 Embedded browser client JS — `web.gleam` vs `web_poker.gleam`

**抽出すべき, as a separate concern from 1.1–1.5** — this duplication is not
expressible in Gleam's type system since it is duplicated JS string
literals, not Gleam code.

**解消済み** (#589): the following were extracted to the `shared` constant in
`src/gleamroom/client_js.gleam` and are spliced into both pages' `<script>`
with Gleam's `<>`, so the pages stay single static HTML documents with no
build step:

- `cancelReconnect`/`scheduleReconnect` with `RECONNECT_DELAY_MS` /
  `MAX_RECONNECT_ATTEMPTS`.
- `log` with `MAX_LOG_ENTRIES`.
- `connect`'s WebSocket setup/event-registration skeleton (the page supplies
  `WS_PATH`, `setConnected`, `resetRoomView`, `handleServerMessage`).
- `joinForm` submit handler and `byteLength`.
- `sendIfOpen` (the page supplies `afterSend`; poker records `lastSentType`).
- `handleConnectionError(code)`: the `room_full`/`invalid_room_id`/
  `invalid_display_name`/`room_unavailable` reset and the `room_busy` branch
  that closes the socket without clearing `lastJoin` (#570). The poker-only
  `round_already_revealed`/`voter_not_joined` rollback of the optimistic
  `ownVote` stays in `web_poker.gleam` — buzzer has no equivalent.

`test/client/extract.mjs` resolves the same `<>` concatenation, so the client
JS tests run against the spliced script.

**抽出すべきでない**: card-selection UI (`cards` array,
`updateCardButtons`), vote/reveal rendering (`renderVotes`, `has_voted`
display), and phase-driven UI state (`voting`/`revealed`) — Planning
Poker-specific, no buzzer equivalent.

### 1.7 Client-side tests — `test/client/*.mjs`

**対象外（既に共有済み）** for `extract.mjs`/`harness.mjs` — already
parameterized via `{modulePath, functionName}` and reused from both
`reconnect.test.mjs` and `poker-reconnect.test.mjs` (`startClient` takes
`{ modulePath, functionName }` at `harness.mjs:30-32`, `POKER_MODULE` at
`poker-reconnect.test.mjs:8`). This is a second existing
precedent for how a shared boundary should look.

**解消済み**: the `flapWithoutJoining` helper was byte-identical between
`reconnect.test.mjs:14-24` and `poker-reconnect.test.mjs:11-21`. It has been
extracted to `test/client/harness.mjs`, and both test files now import it
from there (#298, `0323a93`).

**解消済み**: `reconnect.test.mjs` (116 lines) had two test cases not
present in `poker-reconnect.test.mjs` (108 lines) — "error events don't
throw" and "no pending reconnect timer while connected". This coverage gap
has been backfilled; `poker-reconnect.test.mjs` now has matching test cases
for both (#295).

## 2. Actually not duplicated

- **Domain state machine itself.** `room.gleam`'s `apply_buzz` (first-buzz-
  wins, `AlreadyBuzzed`) and `poker.gleam`'s `apply_vote`/`apply_reveal`
  (votes are overwritable pre-reveal, phase-gated) are different state
  machines. `RoomState` holds `participants` + `buzzes`; `PokerState` holds
  `participants` + `votes: Dict` + `phase: RoundPhase` (`poker.gleam:55-64`).
- **Wire message types.** `ClientMessage`'s `Buzz` and host commands
  (`OpenAcceptance`/`NextQuestion`/..., #768) vs
  `Vote(Card)`/`Reveal`/`Reset`; `ServerMessage`'s
  `State(participants, buzzes)` vs
  `State(phase, participants: List(ParticipantView))`.
- **The phase concept.** Both apps now have a phase, but different ones:
  Poker's `RoundPhase` (`Voting`/`Revealed`) is driven by anyone, the
  buzzer's `Phase` (`Waiting`/`Open`/`Locked`/`Finished`, #768) only by the
  host and the first buzz. Same word, different state machine and
  permissions; not a shared abstraction.
- **The vote-secrecy design.** `ParticipantView`'s `has_voted: Bool` (no
  vote value exposed, `poker_protocol.gleam:78-83`) and the
  `VoteRegistered` event's "deliberately carries no vote value" comment
  (`poker.gleam:109-112`) — this asymmetry is the whole point of Planning
  Poker and has no buzzer equivalent to extract against.
- **`RevealedVote.value: Option(Card)`** including non-voters as explicit
  `None` (`poker_protocol.gleam:85-94`) — poker-only.
- **`Card` type and its wire string mapping**
  (`poker_protocol.gleam:22-64`) — poker-only, 10 variants.

## 3. Summary table

| Item | Verdict |
|---|---|
| Registry layer (`registry.gleam`/`poker_registry.gleam`) | 抽出すべき |
| `call.gleam` | 対象外（既に共有） |
| Room actor session lifecycle (`update_sessions`/`broadcast_all`/`SessionDown`/`ShutdownIfEmpty`) | 判断保留 |
| Room actor domain transitions (`apply_*`, state types) | 抽出すべきでない |
| Protocol: `RoomId`/`ParticipantId`/`max_field_length`/`validate_join` | 抽出すべき |
| Protocol: `ClientMessage`/`ServerMessage`/`Card`/`RoundPhase` | 抽出すべきでない |
| WebSocket: heartbeat/frame size/rate limit/origin/`connection_tag`/`new_participant_id` | 抽出すべき |
| WebSocket: `release_room`/`with_room*` room-interaction skeleton | 判断保留 |
| Embedded JS: reconnect/log/`sendIfOpen`/error handling | 解消済み（#589、`client_js.gleam` へ共有化） |
| Embedded JS: card/vote UI | 抽出すべきでない |
| `test/client/extract.mjs`/`harness.mjs` | 対象外（既に共有） |
| `test/client`: `flapWithoutJoining` helper | 解消済み（#298） |
| `test/client`: reconnect test coverage asymmetry | 解消済み（#295） |

Whoever starts step 4 should read this table alongside the cited line
ranges in section 1 before deciding what to extract first. The lowest-risk,
highest-confidence starting points are the registry layer (1.1), the
protocol validation helpers (1.4), and the transport guard functions (1.5);
the session-lifecycle and room-interaction-skeleton items are judgment
calls that likely deserve their own spike before committing to a shared
abstraction shape.
