# Operations runbook (single BEAM node)

Status: for the usage trials of #770. Covers one server process on one
machine; nothing here is a production deployment.

## Requirements

- Erlang/OTP and Gleam, at the versions CI uses: `otp-version` and
  `gleam-version` in `.github/workflows/ci.yml`.
- One process serves everything: the buzzer (`/`, `/r/<code>`,
  `/r/<code>/display`, `/ws`), Planning Poker (`/poker`, `/poker/ws`) and
  `/health`. No database, no other service.

## Configuration

All settings are environment variables. An invalid value logs a warning and
falls back to the default; the server still starts.

| Variable | Default | Meaning |
|---|---|---|
| `BIND` | `localhost` | Interface to listen on: `localhost` or an IP address. `0.0.0.0` listens on every IPv4 interface (LAN, containers); a single address such as a Tailscale IP limits it to that network. Any other value falls back to `localhost`, the side that does not expose the server |
| `PORT` | `4000` | TCP port, 1–65535 |
| `MAX_ROOMS` | `1000` | Room cap, applied separately to buzzer and poker rooms |

The startup log line shows what is in effect:
`gleamroom started: bind=0.0.0.0 port=4000 max_rooms=1000`.

## Start, stop, update

```sh
git switch main && git pull --ff-only
gleam build
BIND=0.0.0.0 PORT=4000 gleam run   # foreground; logs go to the terminal
```

- **Stop:** press `Ctrl+C` twice in that terminal (the first one opens the
  BEAM break menu).
- **Update:** stop, pull, start again. **A restart ends every room**
  (state is in memory, [ADR 0003](adr/0003-no-persistence-for-mvp.md));
  reconnecting buzzer clients get `room_gone`. Planning Poker clients rejoin
  the same code as a new, empty room: the connection succeeds but earlier
  votes are not restored. Update only between sessions.
- **Health:** `curl -s http://<host>:<port>/health` answers
  `200 ok buzzer_rooms=<n> buzzer_stuck=<n> poker_rooms=<n> poker_stuck=<n>`
  or `503` with the failing registry (details in the README). The page
  routes are checked by `test/http/buzzer-invite.hurl`:
  `hurl --test --variable base=http://localhost:4000 test/http/buzzer-invite.hurl`.
- **Logs:** room crashes, rejected WebSocket handshakes and supervisor
  restarts are logged. Tokens are never logged; display names may be.

## Constraints a host or proxy must respect

- **One instance only.** Rooms live in this process; a second instance
  would not see them. Do not load-balance or autoscale.
- **WebSocket.** `/ws` and `/poker/ws` must be proxied as WebSocket
  upgrades. The page uses `wss:` when served over `https:`.
- **Host and Origin.** The handshake is rejected with `403` unless the
  `Origin` header's host equals the request's `Host`
  ([architecture](architecture.md#websocket-handshake-origin-check)). A
  proxy must pass the public `Host` through unchanged.
- **Idle timeouts.** The browser pings every 15 s and the server closes a
  connection after up to 60 s of silence (#764). A proxy idle timeout must
  be longer than 15 s (60 s or more is safe).
- **Invite URL.** The invite URL and QR code use the address in the host's
  address bar, so the host must open the page at the address guests can
  reach, not `localhost`.
- **No access control.** Anyone who can reach the server can create rooms.
  Rooms are limited by `MAX_ROOMS`; room codes are not secrets.
- **No limit on incomplete WebSocket frames.** Anyone who can reach the server
  can make it buffer a large unfinished frame
  ([architecture](architecture.md#abuse-controls), #941). Resolve this before
  offering a public URL.

## Trial environments

| Environment | Reach | Cost | Status |
|---|---|---|---|
| LAN: `BIND=0.0.0.0`, open `http://<LAN IP>:4000/` | reach depends on routing and the host firewall; restrict sources to the trial participants (e.g. macOS firewall or `pf`) | none | usable now |
| Tailscale: `BIND=<this machine's Tailscale IP>` | devices signed in to the same tailnet | none | usable now for developer checks; guests would need to join the tailnet, so not for the trials |
| Public URL (tunnel or hosted single instance) | anyone with the URL | depends | **needs separate approval** (#770): cost, URL, TLS/WebSocket proxy, `Host` handling and the single-instance limit have to be agreed first |

Over plain `http` (LAN, Tailscale) the browser has no clipboard API; the copy
buttons fall back to selecting the text.

## Trial materials

- [Host guide](trial/host-guide.md): what the host does, in Japanese.
- [Script](trial/script.md): a 20-minute run with 10 questions.
- [Participant help](trial/participant-help.md): joining and reconnecting.
- [Observation record](trial/observation-record.md): what to record per
  trial, without names or tokens.
