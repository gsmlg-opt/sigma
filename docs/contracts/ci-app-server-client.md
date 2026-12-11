# Sigma CI Thin Client (`/app-server`)

`scripts/sigma-ci-run` is a zero-dependency Python 3 thin client for driving non-interactive CI tasks against Sigma's `samgita_protocol` 1.0 WebSocket endpoint (`/app-server`). It does **not** use Protocol V1 dotted events (`/agent/websocket`); it strictly speaks `/app-server` (`sessions.v1` + `streaming.v1`).

## Prerequisites

- A running Sigma server with `SIGMA_PROTOCOL_TOKEN` set (≥ 32 bytes).
- Target repository already registered in Sigma (for `thread/start`), or an existing `thread_id` (for `thread/resume`).
- Python 3 (standard library only; no `pip install` needed).

## Usage

Start a new thread and run one turn:

```bash
SIGMA_PROTOCOL_TOKEN="..." ./scripts/sigma-ci-run \
  --url ws://127.0.0.1:4580/app-server \
  --repository /abs/path/to/registered/repo \
  --title "CI Check" \
  --prompt "Run the test suite and report any failures."
```

Resume an existing thread and read the prompt from a file or stdin:

```bash
SIGMA_PROTOCOL_TOKEN="..." ./scripts/sigma-ci-run \
  --thread-id "<base64url-repo>.<session-id>" \
  --prompt-file ./ci-prompt.txt
```

## Streams & Output Format

- **`stdout`**: Strictly JSON Lines (JSONL), one UTF-8 JSON object per line:
  - `{"type":"connected","connection_id":...,"capabilities":[...]}`
  - `{"type":"thread_ready","action":"started"|"resumed","thread_id":...}`
  - `{"type":"turn_started","thread_id":...,"turn_id":...,"command_id":...}`
  - `{"type":"notification","method":...,"stream_id":...,"cursor":...,"params":...}` (filtered strictly to this `thread_id` and `turn_id`, deduplicated by cursor)
  - `{"type":"reconnected","attempt":...,"thread_id":...,"turn_id":...,"resumed_from_cursor":...}`
  - Final line: `{"type":"result","outcome":"completed"|"failed"|"interrupted"|"unknown","exit_code":...,"thread_id":...,"turn_id":...,"command_id":...,"last_cursor":...}`
- **`stderr`**: Human-readable connection, reconnect, and error diagnostics.

## Exit Codes

| Exit Code | `outcome` | Meaning |
| --- | --- | --- |
| `0` | `completed` | Received `turn/completed` with `status == "completed"` for this `thread_id` and `turn_id`. |
| `1` | `failed` | Received `turn/completed` with `status == "failed"`, or definite pre-turn rejection (auth, invalid params, unregistered repo). |
| `2` | `interrupted` | Received `turn/completed` with `status == "interrupted"`. |
| `3` | `unknown` | Terminal state could not be proven (replay gap after restart, reconnect exhausted, timeout, or uncertain reply loss). |
| `64` | — | Invalid CLI arguments. |

## Recovery & Idempotency Boundaries

- Only `turn/completed` matching both this run's `thread_id` and `turn_id` is accepted as terminal.
- On disconnect after `turn/start`, the client preserves its `command_id` and last consumed stream cursor, reconnects, calls `thread/resume`, and replays missed events with `stream/resume` without starting a second turn.
- If the start acknowledgement was lost, the client recovers the turn ID only from a receipt for the same thread, command ID and submitted input. Each receipt includes the SHA-256 digest of the input’s UTF-8 text blocks, each prefixed by its four-byte big-endian length. Sigma reconstructs receipts from the original admitted user messages and its in-memory command table. When neither `thread/resume` nor `thread/read` supplies a matching receipt, the client exits `3` with `unknown`, including when another turn is streaming.
- If the server restarted or discarded the in-memory replay buffer (`replay_gap`), the client inspects the known session with `thread/read`, attaches `thread_snapshot` to the final JSONL result, and exits `3` (`unknown`) rather than guessing or launching a duplicate turn.
