# Repository Instructions

## Project Shape

- `sigma` is an Elixir umbrella project: a Phoenix LiveView AI coding agent inspired by `earendil-works/pi`.
- The upstream TypeScript implementation is checked out at `./source`; cross-reference it when porting behavior.
- The dev server runs on port `4580`.
- OTP app names use `sigma_*`; runtime modules use `Sigma*` prefixes.

| App | Module prefix | Responsibility |
| --- | --- | --- |
| `sigma_ai` | `Sigma.Ai` | Provider behaviour, Anthropic/OpenAI SSE streaming, event reducers |
| `sigma_agent` | `Sigma.Agent` | Per-session GenServer turn loop, message transforms, tool execution flow |
| `sigma_session` | `Sigma.Session` | JSONL replay/persistence, config, repo list, context files |
| `sigma_coding` | `Sigma.Coding` | MCP tool hosting, shared dispatch, permissions, hooks, terminal primitives |
| `sigma_web` | `Sigma.Web` | Phoenix LiveView UI, routing, session process lifecycle |

## Commands

```bash
mix deps.get
mix assets.setup
mix phx.server
mix assets.build
mix test
mix test apps/sigma_agent/test/sigma_agent_test.exs
mix test apps/sigma_agent/test/sigma_agent_test.exs:42
mix format --check-formatted
mix compile --warnings-as-errors
```

## Collaboration Defaults

- Never add `Co-authored-by: Cursor <cursoragent@cursor.com>` (or similar Cursor attribution) to commits. Run `./scripts/install-git-hooks.sh` once per clone so `.githooks` strips it; see `docs/agents/cursor-commit-attribution.md`.
- Keep responses concise and assume Elixir/BEAM, Phoenix, LiveView, and OTP familiarity.
- Prefer architecture, protocol, process, and technical-principle explanations over beginner walkthroughs.
- Default code examples to Elixir when examples are explicitly requested.
- Prefer functional and OTP-native designs; do not introduce OOP framing when data transforms, processes, behaviours, or supervision fit better.
- Sigma is a web product: no standalone CLI/TUI. Non-browser clients (including any future CLI) use the Web API (Protocol V1). Sandboxing and approval workflows are out of scope by decision.
- Default tool approvals use YOLO mode: `permissions.default = "allow"` with empty `rules`, inherited by root and managed-child sessions.
- Do not develop security or permission features, or add/run related tests. Keep the existing YOLO defaults and adapters; continue only tool functionality, results, history and lifecycle work, with functional checks, compilation, formatting and diff inspection.
- The user deferred `web::run` and `image_gen::imagegen` on 2026-10-27. Settings → Plugins (`/settings/plugins`) manages the built-in Backplane marketplace and custom marketplaces, and installs/activates releases selected there.
- History and Notes are Sigma-local. Remote Codex History/Notes, encrypted archive result replay, and remote `notes.thread_hint` are out of scope by decision on 2026-11-20.

## Architecture Notes

Full design boundaries and historical, version-scoped acceptance evidence live in [docs/agents/architecture-notes.md](docs/agents/architecture-notes.md). Read the relevant entry before changing that area; dependency versions there are historical, `mix.lock` is authoritative.

- Request flow: `Sigma.Web.SessionLive` → `Sigma.Agent.prompt/2` → `Sigma.Ai.Provider` stream → persisted/broadcast `Sigma.Agent` events. Providers implement `Sigma.Ai.Provider.stream/1` and return lazy streams of tagged events (`{:start, msg}`, `{:text_delta, idx, text, msg}`, `{:toolcall_*, ...}`, `{:done, reason, msg}`).
- Tools: legacy built-in tools and their registry are retired; do not restore them. Web and Protocol sessions select `native_tools: true` with an empty legacy `tools: []`. Engine composes public Backplane Codex profiles with MCP and collaboration contracts through explicit host adapters. With full custom tool format and Writer/transcript/Goal/board conditions met, writer-backed roots expose 44 core native tools (12 core + 1 `wait_for_environment` + 4 Skills + 4 Memory + 4 History + 5 Notes + 2 Async + 3 Goal + 9 `collaboration::*` board); writerless roots expose 21. V2 subagents (6), MCP resource tools (4), `tool_search`, and 2 plugin tools (`list_available_plugins_to_install`, `request_plugin_install`) are added according to active bindings (plugin tools are enabled when `ConfigManager.enabled_plugin_marketplaces/1` returns at least one enabled marketplace, including the built-in Backplane marketplace by default unless disabled or `native_plugins: nil`).
- Configured MCP tools use `Sigma.Coding.Dispatcher`; connected MCP functions start as deferred `tool_search` candidates. Managed children borrow root MCP connections through a trusted owner lookup and never own them.
- Use public Backplane APIs and records (Runtime, Store, ToolEffects, Goal, MultiAgent, PluginProtocol). Do not add local proofs, cancellation bypasses, receipts, dependency patches or private-state resets to work around upstream behavior; route upstream gaps through `upstream-issue-routing`.
- Recovery invariants: history reads, reloads and cold recovery never replay Provider calls or tool effects, never invent tool results/receipts, and never rewrite settled journal facts. Uncertain outcomes stay uncertain. Display history and Provider context are separate projections of the Writer-selected branch.
- Lifecycle: retirement (native bindings, async hooks, SessionEnd, Provider DOWN facts, child archives) is confirmed only from actual acknowledgements; never infer shutdown from an empty effects list or a Goal ACK.
- Commands: `PlainCommand` delegates non-PTY jobs to Backplane LocalCommand; PTY jobs each own a `sigma-terminal-helper` (built by `scripts/build-terminal-helper.sh`; Native builds must precede Elixir compilation). Keep the PTY writer alive through slave cleanup and output draining. On macOS, LocalCommand (Backplane ≥ 1.10.62) needs its session helper from `mix backplane.command.build` (part of `mix setup` and release builds); PTYs use Sigma's own helper on both platforms. The QuickBEAM Code Mode migration (`exec`/`wait`) builds a standalone runner with `mix backplane.code_mode.build`; see the architecture notes for candidate versus published dependency status. macOS still verifies the runner lifecycle through the same session helper; rebuild it after upgrading, since an older helper reports lifecycle support unavailable and native profiles then fail closed. Hooks are portable: Linux uses util-linux `setsid` and `/proc`, macOS uses the packaged `sigma-setsid` helper and `ps`.
- Native tools use OpenAI Responses or Anthropic. Anthropic native profiles (custom tools, `::` names, output schemas, or native call history) go through Backplane's request-scoped `Codec.Anthropic.prepare_request/2` projection (backplane_ai_protocol ≥ 1.10.62); the host keeps its own message projection and substitutes only codec tool declarations/tool_use identities, and decodes tool frames through `Codec.stream_feed(:anthropic, ...)`. Plain JSON-function Anthropic requests keep the hand-written path. Anthropic rejects hosted Responses history before HTTP (`Sigma.Ai.Providers.ToolTransport`).
- Outbound HTTP goes through `Sigma.Ai.HTTP` (http_fetch, ExSSL; ≥ 1.0.0-rc.12 for correct close-without-`close_notify` handling): provider streams, Responses recovery/cancellation, model discovery, plugin downloads, and remote skills via `Sigma.Session.Skills.HTTPTransport`. Do not reintroduce Req; `req` remains in `mix.lock` only as a `backplane_skill_protocol` dependency.
- Provider credentials must not reach logs: `Sigma.Agent.CrashRedaction` redacts GenServer status and crash reports (including stack-frame arguments) for credential keys. Processes holding provider options implement `format_status/1` through it.
- Durable sidecars live under `<root_transcript>.subagents/` (notes, message board, lifetime recovery) and `.runtime`; rename/adopt/delete/fork must move, retire or independently copy them as described in the history doc.
- Protocol V1 (`sigma_protocol`) is the Web API surface for non-LiveView clients; capabilities are a closed, versioned set in `Sigma.Protocol.Envelope`.
- Local `mix assets.build` may fail on hosts with glibc older than DuskMoon's NIF baseline (duskmoon-bundler#9, closed as not planned); do not add a local workaround.
- Permission checks go through `Sigma.Coding.PermissionInterceptor` / `PermissionPolicy`; LiveView approval waits stay aligned with the interceptor timeout.
- Session JSONL files are stored per repository/workdir; in dev under `apps/sigma_web/priv/sessions/<base64-url-workdir>/`. Known repositories (dev): `apps/sigma_session/priv/repos.jsonl`.
- Agent/provider/MCP config is pi-compatible under `~/.pi/agent/`: `settings.json`, `auth.json`, `models.json`, `mcp.json`, `AGENTS.md`.
- Context assembly prefers `AGENTS.md` over `CLAUDE.md` per ancestor directory, ordered root-to-workdir so deeper instructions take precedence.

## Routes

```text
/                                      -> Sigma.Web.HomeLive
/repository/new                        -> Sigma.Web.HomeLive, add mode
/repository/:repository                -> Sigma.Web.RepositoryLive
/repository/:repository/settings       -> Sigma.Web.ProjectSettingsLive
/repository/:repository/hooks          -> Sigma.Web.ProjectHooksLive
/repository/:repository/skills         -> Sigma.Web.ProjectSkillsLive
/repository/:repository/sessions/new   -> Sigma.Web.NewSessionLive
/repository/:repository/sessions/:id   -> Sigma.Web.SessionLive
/settings                              -> redirects to providers settings
/settings/appearance                   -> Sigma.Web.SettingsLive
/settings/credentials                  -> Sigma.Web.SettingsLive
/settings/hooks                        -> Sigma.Web.SettingsLive
/settings/mcp                          -> Sigma.Web.SettingsLive
/settings/models                       -> Sigma.Web.SettingsLive
/settings/plugins                      -> Sigma.Web.SettingsLive
/settings/providers                    -> Sigma.Web.SettingsLive
/settings/session-titles               -> Sigma.Web.SettingsLive
/settings/skills                       -> Sigma.Web.SettingsLive
/settings/system_prompt                -> Sigma.Web.SettingsLive
/agent/websocket                       -> Protocol V1 WebSocket (SIGMA_PROTOCOL_TOKEN)
/app-server                            -> samgita_protocol 1.0 host (WebSocket, Bearer SIGMA_PROTOCOL_TOKEN)
```

The `:repository` param is a Base64 URL-encoded absolute path with no padding.

## UI Conventions

- Use Phoenix LiveView and `duskmoon_phoenix` components for UI work. Pin the Phoenix Hex and npm packages and the DuskMoon UI packages to the same published Web version.
- Do not introduce DaisyUI or other component libraries.
- Do not use Phoenix `core_components.ex`; prefer DuskMoon components and existing local patterns.
- Keep Tailwind configured through `@duskmoon-dev/core/plugin`.
- If a required DuskMoon capability is missing, open an `internal request` issue in the relevant DuskMoon repository rather than adding a competing local component system.
- Report Phoenix, React, Elements, and Core UI issues in [duskmoon-dev/duskmoon-web](https://github.com/duskmoon-dev/duskmoon-web/issues). DuskMoon Bundler has its own repository and version.

## Code Style

- Prefer functional, data-first Elixir. Keep protocol parsing and message transforms pure where practical.
- Put side effects at clear boundaries: LiveView events, provider HTTP streams, JSONL storage, shell/tool execution.
- Use OTP primitives (`GenServer`, supervisors, monitored tasks) for process lifecycle and concurrency.
- Preserve pi-compatible file formats unless the change explicitly migrates them.
- Avoid broad rewrites while porting; first match upstream behavior, then simplify with Elixir-native structure.

## Agent Note

Agent Note project: sigma

Use the shared `agent-note` skill for reviewer-first project engineering knowledge.
Before substantial design or debugging, recall relevant project notes.
At accepted decisions, significant implementation boundaries, or reproducible
blocker handoffs, evaluate durable findings and create/update notes only when the
skill's quality gate passes. For meaningful implementations, maintain a coherent
human-reviewable explanation of architecture, design rationale, actual behavior,
verification and limits; do not save a separate task-status note after each fix. This authorizes scoped capture, not whole-project curation or deletion.
No note is required for an ordinary completed task.
Contributors return candidates; the coordinating agent writes shared notes.
Apply recalled guidance only after checking its sources and target-version scope.
If the skill or MCP is unavailable, report the limitation without claiming a write.

