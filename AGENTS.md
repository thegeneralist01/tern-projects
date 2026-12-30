# AGENTS.md

`tern-projects` is a Tern plugin for curated projects, AI chat history search, and chat launch/resume. The Luau frontend invokes a Rust CLI over stdin/stdout JSON; SQLite stores the disposable history index and durable user library separately.

## Contribution workflow

When working in a fork, after completing a change that could benefit upstream, briefly suggest contributing it if the user hasn’t already discussed doing so. Explain that draft PRs are very welcome and the maintainer is happy to help refine the contribution. Offer a friendly invitation once per session, and respect the user’s decision.

AI-assisted bug-fix PRs (not enhancement PRs!) must reference an issue. Reuse an existing issue or open one before the PR to discuss scope.

- Describe changes and testing evidence in the PR. See [CONTRIBUTING.md](CONTRIBUTING.md) for setup and submission details.
- Prefer Jujutsu (`jj`) for version-control tasks; use Git if `jj` is unavailable. Do not run destructive version-control commands unless explicitly requested.
- Keep changes focused. Update this file when the code map, commands, conventions, or core invariants change; do not turn it into a change log or an exhaustive file inventory.
- Maintainers handle version bumps when publishing releases. Do not change `plugin.toml`'s version unless the maintainer requests a release; commits without a version increase do not trigger update notifications.

## Build and verification

Prerequisites: Tern, stable Rust, and the check tools listed below. Run commands from the repository root.

```sh
./scripts/build.sh                                    # Build release binary into bin/tern-projects
cargo test --locked --manifest-path indexer/Cargo.toml # Backend unit and integration tests
cargo clippy --locked --manifest-path indexer/Cargo.toml --all-targets -- -D clippy::correctness -D clippy::suspicious
python3 scripts/check-luau.py                          # Requires luau-compile 0.745
python3 scripts/test_i18n.py                           # Requires Luau CLI 0.745; catalog parity + locale adaptation
python3 scripts/test_cli_busy.py                       # Requires Luau CLI 0.745; requests wait for the shared index lock
python3 scripts/test_chat_launch.py                    # Requires Luau CLI 0.745
python3 scripts/test_recents.py                        # Requires Luau CLI 0.745; Recents scope and indexed chat unread actions
python3 scripts/test_live_agents.py                    # Requires Luau CLI 0.745; unread marks and tab acknowledgements
python3 scripts/test_follow_cwd.py                   # Requires Luau CLI 0.745; panel folder follows the tab's terminal, no window
luau scripts/test_open_chats.luau                    # Requires Luau CLI 0.745; Open chats terminal fallback, no window
python3 scripts/test_sidebar.py                      # Requires Luau CLI 0.745; per-tab sidebar panels, no moves or resizes on tab switch
python3 scripts/test-workspaces.py                     # Optional tab, launch, dialogs and mutation guards
python3 scripts/test-workspace-agents.py               # Lazy native Tern agent tracking
actionlint                                           # Requires actionlint 1.7.12
shellcheck scripts/*.sh                              # Requires ShellCheck 0.11.0
tern plugin types .                                  # Regenerate tern.d.luau after Tern updates
tern plugin link .                                   # Link plugin to local Tern instance
tern plugin reload                                   # Reload plugin in running Tern instance
```

- Run checks relevant to the change. Rust tests and Clippy correctness/suspicious-pattern checks run on Linux, macOS (Intel), and Windows in CI. Formatting and existing style/dead-code warnings are not gates; avoid unrelated reformatting.
- Luau checks compile runtime files at the root and under `blocks/` and `lib/`, excluding generated declarations. They do not check SDK types or native UI behavior; verify UI changes in Tern.
- For PR inactivity automation, run `python3 -B -m unittest discover -s scripts -p 'test_pr_staleness.py'`. The scheduled workflow has label/comment write permissions; fork CI remains read-only. It tracks activity in one bot-owned PR comment so its own comments and labels do not reset the clock; never close PRs as part of stale labeling.
- Rust integration tests use real CLI executions and isolated temporary homes (`tests/fixtures/home/`). Keep fixtures cross-platform: select platform-specific storage paths, serialize paths into JSON, compare roots as paths, and generate synthetic Git metadata in the temporary home rather than relying on tracked nested `.git` files.
- CI runs on PRs, pushes to `main`, and manual dispatch. Preserve the stable `PR checks` aggregate: failure, cancellation, or skipped dependencies must fail it. Keep fork runs secret-free, permissions read-only, checkout credentials unpersisted, actions commit-pinned, and downloaded tools checksum-verified. See [CONTRIBUTING.md](CONTRIBUTING.md#pull-request-checks) for tool setup and branch protection.

## Repo layout

| Area | Responsibility |
| --- | --- |
| `host.luau` | Host process: start update checks, register the panel, manage shared state. |
| `window.luau` | Window process: shortcuts, native settings, toggles, and the `tern-projects://launch`, `follow`, `live` and `focus` routes. |
| `lib/sidebar.luau` | Window-only: omnipresent sidebar — keeps the Projects panel pinned left in the shown tab, open state and width, ⇧⌘B toggle. |
| `lib/sidebar-view.luau` | Pure row helpers: live agent state/elapsed, PR chips and tones, host badges. |
| `lib/live-agents.luau` | Window-only: publishes Tern agent state (working, needs input, unseen done/failed) to Projects panels. |
| `blocks/panel.luau`, `styles.css` | Sidebar home (Working, Pinned, Projects, Recents with PR chips and host badges), optional Workspaces, Search, Settings (GitHub PRs, Remote hosts). |
| `lib/backend.luau`, `lib/cli.luau` | Cargo builds, binary cache, request queue, CLI JSON, deletion/update coordination. |
| `lib/updates.luau` | Host-only update checks, consent-gated installation, recovery. |
| `lib/chat-launch.luau`, `lib/resume.luau` | Origin-targeted host tab/split launches and ACP resume command selection. |
| `lib/follow-cwd.luau` | Window-only: per-tab last focused terminal/agent, pushes its folder to the tab's panels; `follow?` route for Refresh. |
| `lib/workspaces.luau`, `lib/workspace-agents.luau`, `indexer/src/workspaces.rs` | Optional OVNFS view, lazy window agent bridge, guarded checkout operations. |
| `lib/input.luau`, `lib/textfield.luau` | Shortcuts, UTF-16 native edits, UTF-8 text fields. |
| `lib/ui.luau`, `lib/picker.luau`, `lib/project-editor.luau`, `lib/fmt.luau`, `lib/i18n.luau` | Shared widgets, selection sheets, project drafts/directory browser, formatting, localization wrapper. |
| `locales/` | Native Tern `tern.i18n` message catalogs (`en.json`, `zh-Hans.json`) including localized manifest metadata. |
| `indexer/src/main.rs`, `indexer/src/model.rs`, `indexer/src/text.rs`, `indexer/src/git.rs` | CLI entry, data types, quoting/timestamps, Git/worktree resolution. |
| `indexer/src/db.rs`, `indexer/src/library.rs`, `indexer/src/sessions.rs` | Disposable index, durable library, session projections/scopes/paging. |
| `indexer/src/transcript.rs` | Read-only chat preview: parses OMP/Claude Code transcripts, condenses tool calls, fits Tern's update budget. |
| `indexer/src/harnesses.rs`, `indexer/src/adapters/`, `indexer/src/delete*.rs` | Verified harness discovery/launch, session parsing, fail-closed source deletion. |
| `indexer/src/prs.rs` | `gh` discovery and per-repo pull request state, cached in `<data>/prs-cache.json`. |
| `indexer/src/remote.rs` | SSH/rsync mirror of remote chat stores, host-tagged indexing, remote resume wrapper. |
| `indexer/tests/` | Real-binary integration tests. |
| `scripts/build.sh`, `scripts/check-luau.py`, `.github/workflows/ci.yml` | Release build, Luau compilation, CI checks. |
| `scripts/test-workspaces.py`, `scripts/test-workspace-agents.py` | Optional-tab, workspace launch/safety, and lazy native-agent regressions. |
| `scripts/pr_staleness.py`, `scripts/test_pr_staleness.py`, `.github/workflows/pr-staleness.yml` | Daily PR inactivity labels, persistent activity clock, transition tests. |
| `plugin.toml`, `CHANGELOG.md`, `CONTRIBUTING.md`, `docs/` | Manifest, release notes, contributor workflow, technical guides and showcase assets. |
| `bin/tern-projects`, `tern.d.luau` | Gitignored build output and generated Tern declarations. |

For a new harness, follow [docs/adding-a-harness.md](docs/adding-a-harness.md) rather than inventing a second adapter pattern.

## Code conventions

- **Luau:** every runtime file starts with `--!strict`. Window scripts must not call host-only APIs (`tern.fs.*`, `tern.pane.list`). Guard nil execution contexts and pane/generation liveness before applying asynchronous CLI results. Use `lib/input.luau` for native UTF-16 edit conversion.
- **Rust:** keep adapters isolated in `indexer/src/adapters/` and use `anyhow` for consistent errors. Multi-table or multi-step database mutations require transactions and a 5000ms busy timeout. Use clean cutovers: no deprecated paths, dead feature flags, or compatibility shims.

## Invariants

Subsystem invariants live in [docs/invariants.md](docs/invariants.md). Before changing an area, read its section; when a change moves an invariant, update that section in the same change.

|Area|Section|
|---|---|
|Index and library databases, schemas, ignores|[Storage](docs/invariants.md#storage)|
|OVNFS Workspaces view, agent bridge, apply/remove|[Workspace safety](docs/invariants.md#workspace-safety)|
|Cargo build at plugin load, toolchain discovery|[Backend builds](docs/invariants.md#backend-builds)|
|Update checks and installation|[Plugin updates](docs/invariants.md#plugin-updates)|
|Chat and checkout deletion|[Deletion safety](docs/invariants.md#deletion-safety)|
|Shortcuts, `tern-projects://` routes, New chat and Resume|[Keyboard shortcuts and chat launch](docs/invariants.md#keyboard-shortcuts-and-chat-launch)|
|Read-only transcript drawer|[Chat preview](docs/invariants.md#chat-preview)|
|Omnipresent sidebar, ⇧⌘B, live agent state|[Sidebar](docs/invariants.md#sidebar)|
|`gh` PR state, cache, chips|[Pull requests](docs/invariants.md#pull-requests)|
|SSH/rsync mirrors, host-tagged index, remote resume|[Remote chats](docs/invariants.md#remote-chats)|

