# sigma

`sigma` is an Elixir umbrella implementation of a `pi`-style AI coding agent. It combines a Phoenix LiveView chat UI, per-repository BEAM processes, streaming LLM providers, pi-compatible JSONL persistence, MCP and hook support, and Backplane agent execution.

The original TypeScript `pi` project is [earendil-works/pi](https://github.com/earendil-works/pi). A local checkout at `./source` is optional and gitignored; it is a porting reference, not part of the published tree.

## Applications

| App | Module prefix | Role |
| --- | --- | --- |
| `sigma_ai` | `Sigma.Ai` | Provider behaviour plus Anthropic and OpenAI-compatible streaming parsers |
| `sigma_protocol` | `Sigma.Protocol`, `Sigma.Agent.Message` | Versioned command/event envelopes, bounded JSON codec, and shared message types |
| `sigma_agent` | `Sigma.Agent` | Repository/session supervisors, turn loop, context building, compaction, and tool-call orchestration |
| `sigma_session` | `Sigma.Session` | pi-compatible config, repository list, context files, skills, slash commands, and JSONL replay/persistence |
| `sigma_coding` | `Sigma.Coding` | MCP tool hosting, shared dispatch, permissions, hooks, and terminal primitives |
| `sigma_logs` | `Sigma.Logs` | Per-session in-memory debug log buffers for LLM, tool, and permission events |
| `sigma_web` | `Sigma.Web` | Phoenix LiveView UI, routes, settings, and repository/session lifecycle |

## Features

- Phoenix LiveView UI for repositories, sessions, global settings, project settings, skills, hooks, MCP servers, interactive permission prompts, and a session debug-log drawer.
- Per-repository and per-session OTP processes for agent runtime lifecycle.
- Streaming Anthropic and OpenAI-compatible chat providers.
- Append-only JSONL session journals with deterministic branch replay, compaction, serialized switch/fork operations, stable dump/export, and explicit relocation.
- New sessions can run in the project directory, an existing git worktree, or a newly created worktree.
- Context-file assembly from `AGENTS.md`/`CLAUDE.md`, ordered from filesystem root to the active workdir. `AGENTS.md` wins when both files exist in the same directory. Bounded imports, path scopes, sticky rules, provenance, diagnostics, preview traces, and explicit idle-only reload are supported by [Context Rules V2](docs/contracts/context-rules-v2.md).
- Native Backplane Codex tools (44 writer-backed / 21 writerless core native tools under full custom tool format, plus V2 subagents, MCP resources, deferred `tool_search`, and multi-marketplace plugin installation tools). Code Mode (`exec` / `wait`) runs on Backplane's standalone QuickBEAM runner. Legacy built-in coding tools have been retired. See [tool availability](docs/features/tools.md).
- Multi-marketplace plugin management at `/settings/plugins` (built-in Backplane marketplace + custom marketplaces, pinned-release requests, bulk activation, and plugin Skills / MCP / Hooks integration).
- Optional [Backplane Memory](docs/features/tools.md#shared-backplane-memory) for sharing records across agents and hosts.
- Global and project MCP server selection, plus hook discovery for Pi, Codex, and Claude-style hook files.
- Skills from `~/.agents/skills`, `<repo>/.agents/skills`, remote skill sources, and enabled plugins.
- Protocol V1 (`/agent/websocket`) and `samgita_protocol` 1.0 (`/app-server`) WebSocket endpoints for headless and external orchestrator clients.
- DuskMoon UI components via `duskmoon_phoenix` and the matching [DuskMoon Web packages](https://github.com/duskmoon-dev/duskmoon-web).

## Requirements

- Elixir `~> 1.18` (CI uses 1.18.4)
- Erlang/OTP 28 (CI uses 28.5)
- Rust (`rustc` / `cargo`) for the terminal helper in `native/sigma_terminal_helper`
- A C compiler for Backplane's command helper and plugin MCP stdio guardian
- Node.js or Bun for web assets (`mix assets.setup`)
- API credentials for Anthropic or an OpenAI-compatible provider

## Setup

```bash
mix setup
mix phx.server
```

`mix setup` fetches dependencies and builds the platform command helper, plugin MCP stdio guardian, Code Mode runner, and web assets. `mix phx.server` and its alias `mix sigma.run` prepare the command helper and stdio guardian before starting Phoenix so installed plugins can start their local MCP servers.

`mix sigma.rel-run` builds the frontend assets, overwrites the `sigma` release for the current Mix environment, and runs it in the foreground.

The QuickBEAM build hooks and macOS pipe broker use the published Backplane
Runtime version recorded in `mix.lock`.

Code Mode uses Backplane's standalone QuickBEAM runner. Setup builds it under
`_build/<env>/backplane_code_mode_runner`; every `mix release sigma` builds a
separate runner under the assembled release root. macOS release assembly also
builds the host process-observation helper before copying application files. Keep
the whole runner directory, including ERTS, bootstrap and native libraries, when
moving an installation. Deno, Mix
and a system Elixir installation are not required by the packaged runner. After
updating Runtime, rerun `mix setup` or assemble a fresh release so the runner and
host package match. For a test build, run
`MIX_ENV=test mix backplane.code_mode.build` after removing the previous generated
`_build/test/backplane_code_mode_runner` directory.

Root and managed-child sessions use Runtime's same packaged runner lookup and
start independent OS processes for their cells. A yielded cell survives turns
only within the running host; reopening saved history never restarts JavaScript
or replays tool effects. Drain or close active cells before replacing an installed
release. `python3 scripts/verify-release-code-mode-smoke.py /path/to/sigma` checks
a relocated runner with an empty `PATH`, including yield/resume and EOF shutdown.

Open <http://localhost:4580>.

## Installing a release

GitHub Release archives include user-level service definitions for Linux and
macOS under `sigma/service/`. Install Sigma under `~/.local/share/sigma`, then
follow the [user service installation guide](rel/service/README.md) to run it as
a systemd user service or macOS LaunchAgent. No root-level service is required.

Provider settings are managed in the UI under `/settings/providers` and are saved in pi-compatible files under `~/.pi/agent/`:

- `settings.json`
- `auth.json`
- `models.json`
- `mcp.json`
- `hooks.json`
- `AGENTS.md`

To import Backplane's Sigma model selection, save a provider with connection kind
**Backplane** and its LLM Base URL, then open `/settings/models`, select that
provider and click **Discover candidates**. The Backplane base may include or
omit the final `/v1`. Sigma preserves any gateway prefix and uses one `/v1` for
discovery and model requests (`/v1/responses` or `/v1/messages`). Discovery uses
`/v1/model-catalog/sigma` and adds `protocol=anthropic_messages` for Anthropic.
This dedicated endpoint uses
the Codex `ModelsResponse` format with a `models` array. Sigma uses each `slug`
as the invocation ID and imports its display name, context window, input modalities
and supported reasoning efforts. Explicit output limits and reasoning support
are retained when present. New candidates are selected
for a single **Add selected** action, with **Select all new** and **Clear selection**
controls available. Imports preserve existing model settings and the global
default. A model's context window and its default session context budget remain
separate settings.

Providers using a named Backplane endpoint such as `/endpoints/team/v1` discover
its restricted `/models` list. Custom providers keep their own model discovery
with the existing `data` response format.
An empty or unavailable Sigma catalog leaves configured models intact.

Sigma intentionally uses an allow-all permission policy by default. Missing or
legacy settings resolve to:

```json
{
  "permissions": {
    "default": "allow",
    "rules": {}
  }
}
```

This YOLO-style mode runs newly discovered MCP tools without an
approval prompt. Guarded mode is opt-in through per-tool `ask` or `deny` rules:

```json
{
  "permissions": {
    "default": "allow",
    "rules": {
      "write": "ask",
      "edit": "ask",
      "bash": "ask",
      "dangerous_mcp_tool": "deny"
    }
  }
}
```

Only `allow`, `ask`, and `deny` are valid actions. An `ask` rule blocks that
tool call until the LiveView user allows or denies it. Headless callers without
an approval resolver receive a typed `approval_required` error; the default
allow-all path remains non-interactive.

Direct provider calls can also read environment fallbacks, but the LiveView flow resolves credentials from the saved settings above:

- Anthropic: `ANTHROPIC_AUTH_TOKEN`, optional `ANTHROPIC_BASE_URL`
- OpenAI-compatible: `OPENAI_API_KEY` or `OPENROUTER_API_KEY`, optional `OPENAI_BASE_URL`

## Usage

1. Add a repository from the home page or visit `/repository/new`.
2. Open the repository session list.
3. Create or open a session. New sessions can target the project directory or a git worktree.
4. Prompt the agent; tool calls stream back through LiveView and may request approval depending on policy.
5. Fork a session when you want a new branch of the same conversation history.

During an active turn, **Steer current turn** sends a correction at the next
provider or tool boundary. Choose **Queue for next turn** to run a follow-up
afterwards. The composer shows both queue counts as work arrives and is consumed.
If another client starts a turn before **Send** arrives, the draft stays in the
composer. **Steer current turn** and **Stop** target the displayed turn. A stale
correction stays in the draft. If an accepted correction expires in the queue,
the sending page shows a warning and leaves any newer draft intact.

The **By turn** diff view follows the latest turn until you select one. It
shows a saved net diff only when the selected history covers the recorded
patches. Otherwise, it shows paths supported by tool results and flags missing
outcomes. See the [session regression scenarios](docs/features/session-behavior.md).

Session lifecycle changes are serialized through `Sigma.Agent.Runtime`.
Switching, forking, or adopting a session during an active provider, tool,
permission, or MCP elicitation phase returns `session_busy` and mutates nothing.
The repository session list uses bounded journal summaries and keeps sessions
whose recorded working directory is missing visible with an explicit adoption
action.

For programmatic read-only artifacts, `Sigma.Session.Log.dump/3` publishes a
versioned JSON document and `Sigma.Session.Log.export/3` publishes Markdown.
Both capture the accepted journal length at operation start, publish atomically,
and refuse to overwrite an output unless `replace: true` is supplied.

The session input supports `/init`, which expands into the built-in setup prompt for creating or updating project/user `AGENTS.md` files and related Sigma Agent setup.

Headless clients use the same command boundary as LiveView. Protocol V1 supports
direct Elixir integration through `Sigma.Agent.PublicRuntime`, JSON Lines through
`Sigma.Agent.Stdio`, and Phoenix WebSockets at `/agent/websocket`. External
orchestrators and CI scripts can also connect to `/app-server` using
`samgita_protocol` 1.0 (`Authorization: Bearer <SIGMA_PROTOCOL_TOKEN>`). See the
[Protocol V1 guide](docs/contracts/protocol-v1.md) and
[PublicRuntime integration notes](docs/contracts/public-runtime-integration.md)
for the envelope, `/app-server`, and adapter contracts.
Both WebSockets are disabled unless `SIGMA_PROTOCOL_TOKEN` is configured with a
capability token of at least 32 bytes.

Repository routes use a Base64 URL-encoded absolute path without padding:

```text
/repository/:repository
/repository/:repository/settings
/repository/:repository/hooks
/repository/:repository/skills
/repository/:repository/sessions/new
/repository/:repository/sessions/:id
```

Global settings routes:

```text
/settings
/settings/appearance
/settings/credentials
/settings/hooks
/settings/mcp
/settings/memory
/settings/models
/settings/plugins
/settings/providers
/settings/session-titles
/settings/skills
/settings/system_prompt
```

WebSocket API endpoints:

```text
/agent/websocket   (Protocol V1)
/app-server        (samgita_protocol 1.0)
```

Runtime state is stored locally in the pi-compatible agent directory:

- Repository list: `~/.pi/agent/repos.jsonl`
- Session logs: `~/.pi/agent/sessions/<base64url-workdir>/<session-id>.jsonl`
- Session metadata: `~/.pi/agent/sessions/<base64url-workdir>/<session-id>.meta.json`

`Sigma.Session.ConfigManager.sessions_dir/1` uses a Base64-URL encoding of the absolute workdir (no padding). Older `--<pi-safe-path>--` directories are migrated on first use.

## Development

```bash
mix test
mix test apps/sigma_agent/test/sigma_agent_test.exs
mix test apps/sigma_agent/test/sigma_agent_test.exs:42
mix format --check-formatted
mix compile --warnings-as-errors
mix assets.build
```

For focused LiveView or umbrella-app work, run the relevant app test path directly, for example:

```bash
mix test apps/sigma_web/test/sigma_web/live/session_live_test.exs
```

The web app uses DuskMoon UI. Keep UI work on `duskmoon_phoenix` components and the configured Tailwind/DuskMoon pipeline; do not add DaisyUI or Phoenix `core_components.ex`.
See [DESIGN.md](DESIGN.md#datagrid-actions) for the icon-only DataGrid Actions column and confirmation behavior.

Architecture contracts, ADRs, feature plans, and archived historical docs live under [docs/](docs/README.md).

## License

MIT. See [LICENSE](LICENSE).

[Duskmoon UI icons](https://github.com/duskmoon-dev/design/tree/main/icons/ui)
by Duskmoon design / OpenAI are licensed separately under
[CC BY-NC-ND 4.0](https://creativecommons.org/licenses/by-nc-nd/4.0/).

### Protocol credentials from SecretHub

Set `SIGMA_PROTOCOL_TOKEN_SECRET` to a SecretHub path and field separated
by `#`, for example `samgita.sigma.protocol#value`. Give the local SecretHub
Agent read access and set `SECRET_HUB_AGENT_SOCKET_PATH` for a nondefault
socket. Use the same 32–8192 byte bearer value on the client. Both protocol
hosts read it on handshake. A missing managed value fails the handshake.
Omit the reference to retain the existing protocol token configuration.
Reconnect clients after rotation.
