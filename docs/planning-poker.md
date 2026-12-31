# Planning Poker

## Objective

Build the second concrete real-time multi-user application on this
repository's Gleam/BEAM architecture. Planning Poker is chosen because it
shares the buzzer's shape (one room, multiple WebSocket clients, a
server-authoritative round) while introducing a requirement the buzzer never
needed: **secrecy until reveal**.

Per ADR 0009, Planning Poker initially duplicated the buzzer's registry/
transport/client rather than sharing code with it. Once both apps worked, the
common parts were extracted (ADR 0009 Updates, #586〜#589): `room_registry`,
`wire`, `ws_guard` and `client_js` are now shared by both apps. The registry
actors stay independent per app; domain modules, phase machines, wire message
vocabularies and per-app HTML/client logic remain app-specific. No general
room framework has been extracted (see `docs/duplication-inventory.md`).
This document, plus [`docs/mvp.md`](mvp.md) for the buzzer, are the two data
points any further generalization should be judged against.

## Primary user flow

1. A user opens the Planning Poker web client.
2. The user enters a room ID and display name.
3. The browser establishes a WebSocket connection to `/poker/ws`.
4. The server joins the participant to the room in the `Voting` phase.
5. Multiple participants can be present concurrently.
6. Each participant casts (or changes) a vote from a fixed card set while the
   round is `Voting`.
7. Other participants see *that* a participant has voted, not the vote value.
8. Any connected participant can trigger reveal, transitioning the room to
   `Revealed`.
9. On reveal, all connected participants receive every cast vote.
10. A reset command clears the current round's votes and returns the room to
    `Voting`.
11. Leaving/disconnecting updates room presence, same as the buzzer.

## Functional requirements

### Room join

- A room is identified by a compact `RoomId` supplied by the client, same as
  the buzzer (ADR-compatible: no auth for the MVP).
- Joining an unknown room may create it lazily, in the `Voting` phase with no
  votes cast.
- A participant supplies a display name.
- The server assigns a `ParticipantId`, transient per connection — the
  buzzer's MVP identity model. (The buzzer has since moved to resumable
  participants, #766; Planning Poker deliberately keeps the transient model.)

### Presence

- The room tracks currently connected participants.
- Connected clients receive enough information to render current presence
  and, per participant, whether they have voted in the current round
  (without revealing the value).
- A clean disconnect removes the participant. Abrupt disconnect is handled at
  the WebSocket lifecycle level, same as the buzzer.

### Voting phase

- The room starts a round in the `Voting` phase.
- A participant can cast a vote from a fixed card set (see wire protocol).
- A participant may change their vote any number of times while the round is
  `Voting`. This is the key divergence from the buzzer's buzz-once semantics.
- Votes are not broadcast to other clients while `Voting`; only the fact that
  a participant has voted is broadcast.
- Casting a vote after `Revealed` (before the next reset) is rejected.

### Reveal

- Any connected participant can request reveal (Planning Poker has no host
  role). The buzzer MVP let anyone reset in the same way; the current buzzer
  gives its round controls to a host (#768, see "Differences from the
  buzzer" below).
- Reveal transitions the room from `Voting` to `Revealed`.
- On reveal, the room broadcasts every participant's vote, including
  participants who did not vote (represented explicitly, not omitted).
- Reveal is idempotent while already `Revealed`: a repeat request never
  changes `state.phase` or any cast vote, and does not accept new votes.
  A repeat reveal's broadcast can still differ from the first one, though,
  because `Join` is not rejected while `Revealed` (see Reconnect below): a
  participant who joins between two reveal requests appears in the second
  reveal's participant list, unvoted (its own `has_voted` reads `False`),
  lengthening the list (participants are ordered oldest-joined-first
  throughout).

### Reset

- A reset clears all cast votes and returns the room to `Voting`, regardless
  of whether it was called from `Voting` or `Revealed`.
- Any connected participant can reset; no host privileges are required. The
  buzzer MVP took the same stance, but the current buzzer has no
  anyone-may-reset command: only its host can move to the next question (see
  "Host, players and displays" in [`docs/mvp.md`](mvp.md)).

### Reconnect

Transient identity, as in the buzzer before #766: a dropped connection is a
`Leave`, and a reconnect is a new `Join` with a new `ParticipantId`, not a
resumption of the previous connection's identity. On join/rejoin, the server
sends the current room snapshot, including the current phase (`Voting` or
`Revealed`) and, if `Revealed`, every already-cast vote.

Same idle heartbeat timeout as the buzzer's "Idle heartbeat timeout" section
in `docs/mvp.md`: a participant who has voted and is only waiting for reveal
stays connected (and the vote is kept) because the client sends a keepalive
`ping` every 15 seconds and the server replies `pong` (#764). Room broadcasts
no longer count as liveness; a connection that stops responding is closed
within 30–60 seconds. Ping rate rules are the same as the buzzer's.

## Suggested wire protocol

The exact JSON shape can evolve during implementation. As with the buzzer,
wire messages must be decoded into typed domain commands/events immediately,
not passed through as untyped maps.

As with the buzzer, `room_id` is trimmed and uppercased server-side before
use as the room identifier, so `"abcd"`, `"ABCD"`, and `"AbCd"` all resolve
to the same room.

Client messages:

```json
{"type":"join","room_id":"ABCD","display_name":"Alice"}
{"type":"vote","value":"5"}
{"type":"reveal"}
{"type":"reset"}
```

The browser adds a unique `request_id` to each vote, for example
`{"type":"vote","value":"5","request_id":"1"}`. A valid ID is a string
of 1–64 characters, unique across votes on that connection (including resets).
Missing, empty, overlong, or non-string IDs use the legacy response format.
The ID is transport metadata; it never enters the room actor.

The vote card set for the MVP is a fixed enumeration:
`"0"`, `"1"`, `"2"`, `"3"`, `"5"`, `"8"`, `"13"`, `"21"`, `"?"`, `"coffee"`.

Server messages:

```json
{"type":"state","round_id":1,"phase":"voting","participants":[{"participant_id":"...","display_name":"Alice","has_voted":true}],"votes":[]}
{"type":"state","round_id":1,"phase":"revealed","participants":[{"participant_id":"...","display_name":"Alice","has_voted":true}],"votes":[{"participant_id":"...","display_name":"Alice","value":"5"}]}
{"type":"participant_joined","participant":{"participant_id":"...","display_name":"Alice","has_voted":false}}
{"type":"participant_left","participant_id":"..."}
{"type":"vote_registered","participant_id":"..."}
{"type":"revealed","round_id":1,"votes":[{"participant_id":"...","display_name":"Alice","value":"5"}]}
{"type":"round_reset","round_id":2}
{"type":"error","code":"...","message":"..."}
```

For a vote with a valid `request_id`, the **direct reply to the sender** is
wrapped instead of sent as a bare `vote_registered` or `error`:

```json
{"type":"vote_reply","request_id":"1","result":{"type":"vote_registered","participant_id":"..."}}
{"type":"vote_reply","request_id":"2","result":{"type":"error","code":"rate_limited","message":"...","value":"8"}}
```

The same envelope covers validation errors, domain rejection, `not_joined`,
and `room_busy`. Oversized frames still close the connection without a
correlated reply. The room broadcast remains a bare `vote_registered`, even
for the sender: it contains neither the request ID nor the card value. Old
clients that omit IDs keep their existing replies unchanged.

`reset` takes the same optional `request_id` and the same envelope
(`{"type":"vote_reply","request_id":"r1","result":{"type":"round_reset","round_id":2}}`, or
an `error` result when rejected). The sender's room broadcast stays a bare
`round_reset`. The browser counts one self-echo per successful direct reply and
drops that many broadcasts, so rapid or rejected resets cannot swallow another
participant's reset (#681).

For `vote`, `reveal`, and `reset`, every broadcast the room produced before
handling the command reaches the sender before its direct reply, and the
sender's own broadcast follows the reply (#908). So a `reveal` that the room
processed after someone else's `reset` ends on the revealed screen.

`round_id` starts at 1 and increases on every `reset`; `round_reset` carries the
new round's number. The browser ignores a `revealed` whose `round_id` is older
than the latest one it has seen, so two rounds with identical results (for
example, nobody voted) are still told apart (#910). It also ignores a
`round_reset` whose `round_id` is not newer than that number, so a late or
duplicate reset cannot clear the current round (#957). A `round_id` that is
present but not a positive safe integer is discarded without changing state
(#989); an omitted one is still accepted.

Because of that delivery order, a vote still unanswered when another
participant's `round_reset` arrives was handled after the reset. The browser
keeps its selection and lets the direct reply settle it (#688). A `round_reset`
without `round_id` (older servers) still clears unanswered votes.

The browser settles only the matching pending vote. Selection reflects the
newest pending vote newer than the last accepted vote, or that accepted vote
when none remains. Duplicate/unknown replies and replies from before a
reset/rejoin do not settle another vote. Ordinary card changes do not wait
for an acknowledgement. To bound memory if replies stop, at 64 outstanding
votes further card clicks send nothing until a reply arrives or the room view
is reset (the browser logs the stall). Until the first correlated reply
arrives (older servers never send one), the oldest outstanding vote is
dropped instead so clicks keep working. The value-based rollback path is retained only as a best-effort
fallback for older servers; exact correlation requires the updated server.

Note the deliberate asymmetry: `vote_registered` carries only
`participant_id` (presence of a vote, not its value); `revealed` carries
every participant's `value`, including participants who never voted
(represented with an explicit `null` value rather than omitted from the
list). `state`'s `votes` field is always `[]` while `phase` is `"voting"`
(pre-reveal, only `has_voted` on each participant is visible); once `phase`
is `"revealed"`, `votes` carries the same list a `revealed` message would,
so a participant who joins after reveal sees the same result everyone else
already has (#407).

Error codes reuse the buzzer's shared codes where the underlying condition is
identical, and add phase-specific ones:

| Code | Meaning |
|---|---|
| `invalid_message` | The payload was JSON but did not match a supported client-message shape. |
| `malformed_json` | The payload was not valid JSON. |
| `invalid_room_id` | A `join` request's `room_id` was empty/whitespace-only after trimming, exceeded 64 characters/bytes, or contained a control character (U+0000-U+001F, U+007F-U+009F) or U+2028/U+2029. |
| `invalid_display_name` | A `join` request's `display_name` was empty/whitespace-only after trimming, exceeded 64 characters/bytes, or contained a control character (U+0000-U+001F, U+007F-U+009F) or U+2028/U+2029. |
| `already_joined` | This connection sent `join` after already joining, or the domain layer rejected a `join` for a `ParticipantId` already present (that domain-layer branch is a defensive one, unreachable from the current websocket layer because each connection gets a fresh `ParticipantId`). |
| `room_full` | The room rejected a `join` because it already holds the maximum number of participants (64). |
| `not_joined` | This connection sent `vote`, `reveal`, or `reset` before joining a room. |
| `invalid_card` | The `vote` message's `value` is not a member of the fixed card set. |
| `voter_not_joined` | A `vote` was rejected because the domain layer could not find this connection's `ParticipantId` in the room (a defensive branch unreachable from the current websocket layer, e.g. a vote arriving just after this session left). |
| `round_already_revealed` | A `vote` was rejected because the round is `Revealed`; the client must wait for `reset`. |
| `not_voting_phase` | Reserved for a command restricted to the `Voting` phase; unused until a phase-gated command beyond `vote` exists. |
| `room_unavailable` | The room could not be started, the server is at its `MAX_ROOMS` capacity (the `message` then says so; retrying will not help until another room ends), or a `join` did not get a reply in time. The connection is *not* closed when the room could not be started; it *is* closed (by the server) when a `join` reply timed out — clients must rely on the actual close event, not this code, to detect disconnection. |
| `room_busy` | An already-joined connection's `vote`/`reveal`/`reset` did not get a reply in time. The connection is kept open, but the server has reset this session to "not joined" — the client must reconnect and re-join before sending another `vote`/`reveal`/`reset` (see the buzzer's Reconnect section in `docs/mvp.md`, #570). |
| `binary_frame` | The connection sent a binary WebSocket frame. The connection stays open. Binary frames count toward the message rate, and the checks run in this order: `frame_too_large` (over 2048 bytes, closes the connection), then `rate_limited`, then `binary_frame`. |
| `rate_limited` | This connection exceeded the maximum number of messages allowed within a heartbeat window (30 messages per 30-second window). |
| `frame_too_large` | An incoming text or binary frame exceeded the maximum accepted byte size (2048 bytes). This is checked before the message rate, so it applies even while the connection is rate-limited. The connection is closed afterward (WebSocket close code 4000, reason `frame_too_large`, for logs/proxies; clients should still decide by this `code`). |

Do not treat these examples as a reason to expose untyped maps throughout the
codebase.

## Differences from the buzzer

These are the requirements that justify Planning Poker as a genuinely
different second application, not a relabeled buzzer:

- **Secrecy until reveal.** The buzzer never withholds information from
  connected clients; Planning Poker's core mechanic depends on it.
- **Vote changes before reveal.** The buzzer accepts at most one buzz per
  round per participant; Planning Poker allows unlimited re-votes while
  `Voting`.
- **Two-phase round state (`Voting` / `Revealed`) driven by any
  participant.** Planning Poker's domain state models phase explicitly and
  rejects/allows commands based on it (`vote` only in `Voting`; `reveal` is
  idempotent in `Revealed`). The buzzer MVP, by contrast, had an implicit
  "open round" whose only transition was a reset anyone could send. The
  current buzzer also models phase explicitly, with four phases (`waiting` /
  `open` / `locked` / `finished`) controlled by a host (#768, #769; see
  [`docs/buzzer-session.md`](buzzer-session.md#roles-and-permissions)).

## Health check

`GET /health` queries the poker room registry alongside the buzzer one and
reports `200 ok buzzer_rooms=<n> buzzer_stuck=<n> poker_rooms=<n>
poker_stuck=<n>` when both answer, or `503` with a per-registry reason
(`buzzer: ...` / `poker: ...`, `;`-joined if both fail) otherwise. This keeps
the poker registry's health from being silently invisible to whatever is
polling `/health` (see `docs/mvp.md` and README.md for the full format).

## Non-functional requirements

Same as the buzzer's non-functional requirements in `docs/mvp.md`:
domain logic unit-testable without opening sockets, no shared mutable state
across rooms, one room crashing must not terminate unrelated rooms, invalid
wire messages must not crash the room process, and the implementation should
stay small enough to understand as a learning project.

## Acceptance scenario

Using three browser tabs/windows:

1. All three join room `ABCD` with different display names.
2. All three see the other participants, none marked as having voted.
3. A and B cast votes; all three clients see A and B marked as having voted,
   with no vote values shown. C is not marked as having voted.
4. B changes their vote before reveal; the marked-as-voted state is
   unaffected (still true) and no client observes the intermediate value.
5. Any participant triggers reveal.
6. All three clients display the same revealed votes: A's and B's final
   values, and C's explicit "no vote" value.
7. A repeat reveal request has no visible effect.
8. Reset clears the round; all three clients return to `Voting` with no
   participant marked as having voted.
9. Close one client; remaining clients eventually reflect that participant
   leaving.

## Explicit non-goals

- Estimation statistics (average, consensus detection, outlier highlighting).
- Multiple concurrent estimation items/backlog integration.
- Timers/auto-reveal.
- Host/admin authorization for reveal or reset.
- User accounts.
- Persistent rooms/history.
- Cross-node room routing.
- Mobile-native apps.
- Custom/configurable card sets.

These may become later product features, but are not part of validating the
architecture against a second application with genuinely different
requirements.
