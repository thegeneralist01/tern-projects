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
python3 scripts/test_chat_launch.py                    # Requires Luau CLI 0.745
python3 scripts/test_recents.py                        # Requires Luau CLI 0.745; Recents scope, no model
python3 scripts/test_follow_cwd.py                     # Requires Luau CLI 0.745; panel folder follows the tab's terminal, no window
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
| `window.luau` | Window process: shortcuts, native settings, toggles, and the `tern-projects://launch` and `tern-projects://follow` routes. |
| `blocks/panel.luau`, `styles.css` | Projects, optional Workspaces, Search, and Settings UI. |
| `lib/backend.luau`, `lib/cli.luau` | Cargo builds, binary cache, request queue, CLI JSON, deletion/update coordination. |
| `lib/updates.luau` | Host-only update checks, consent-gated installation, recovery. |
| `lib/chat-launch.luau`, `lib/resume.luau` | Origin-targeted host tab/split launches and ACP resume command selection. |
| `lib/follow-cwd.luau` | Window-only: per-tab last focused terminal/agent, pushes its folder to the tab's panels; `follow?` route for Refresh. |
| `lib/workspaces.luau`, `lib/workspace-agents.luau`, `indexer/src/workspaces.rs` | Optional OVNFS view, lazy window agent bridge, guarded checkout operations. |
| `lib/input.luau`, `lib/textfield.luau` | Shortcuts, UTF-16 native edits, UTF-8 text fields. |
| `lib/ui.luau`, `lib/picker.luau`, `lib/project-editor.luau`, `lib/fmt.luau` | Shared widgets, selection sheets, project drafts/directory browser, formatting. |
| `indexer/src/main.rs`, `indexer/src/model.rs`, `indexer/src/text.rs`, `indexer/src/git.rs` | CLI entry, data types, quoting/timestamps, Git/worktree resolution. |
| `indexer/src/db.rs`, `indexer/src/library.rs`, `indexer/src/sessions.rs` | Disposable index, durable library, session projections/scopes/paging. |
| `indexer/src/transcript.rs` | Read-only chat preview: parses OMP/Claude Code transcripts, condenses tool calls, fits Tern's update budget. |
| `indexer/src/harnesses.rs`, `indexer/src/adapters/`, `indexer/src/delete*.rs` | Verified harness discovery/launch, session parsing, fail-closed source deletion. |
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

## Storage

- `index.sqlite` is rebuildable; index schema version bumps force reindexing. Never drop or clear durable `library.sqlite` during index rebuilds: it owns curated projects, folders, pins, chat assignments, and global settings.
- Library schema v2 retains automatic memberships in `project_chats(project_id,uid)`. When saving changed source folders, capture matching indexed chats (including archived chats) under the library write lock before replacing folders. Explicit `project`/`none` assignments override retention; old paths must not remain live matching rules.
- Retained membership survives index rebuilds, cascades on project removal, and is cleared for verified UIDs during permanent chat deletion. Upgrade schema v1 transactionally without overwriting projects, annotations, or settings.
- Library schema v3 adds `ignored_sources(path,resolved)`; the normalized path is each rule's removal identity. Upgrade v1/v2 transactionally. Ignores match whole path components of cwd, repository root, and worktree root, and filter before counts/paging in every projection. Never turn ignores into archive/assignment changes or source deletion; project-save retention reads unfiltered sessions.

## Workspace safety

- Detect the OVNFS executable through `PATH` and official user-local installation directories, and invoke only that resolved path. Missing means no executable, not a stopped or broken daemon. Detection must not spawn OVNFS.
- Cache availability and its resolved path/search environment in host KV, not pane `save()`. Hide missing installations from navigation, cycling and keyboard help; re-detect once on panel open and explicit Refresh, never on the chat-index timer. The window bridge registers only a route until Workspaces requests it; no initial timers, pane scans or agent subscriptions.
- OVNFS owns checkout state; never persist a checkout list. Poll only the visible Workspaces view, probe `status` before `ls` (which otherwise auto-starts), inherit daemon environment, and use `diff --json` rather than `dirty` for source changes. Cache details by identity, touched and daemon pid; cap management requests at three.
- Bootstrap visibility with one window snapshot request. Hidden views must not request agent snapshots or resolve agent paths; agent payloads must not redraw Projects/Search/Settings. After a bounded wait without a window response, allow listing with unknown agent status, never bypass mutation authorization. KV read failures mean unknown agent results, not recurring native-hook errors.
- Canonicalize workspace and agent locations, resolving surviving ancestors for deleted agent cwds. Revalidate checkout identity, change tokens, Git history and fresh generic Tern agent snapshots before apply/removal; reject unsafe operations without replay. Use the OS operation lock across CLI requests and plugin reloads, recognizing platform-specific lock-contention errors.
- Workspace New chat uses Projects' default-harness/picker flow with a checkout `cwd`, never a hardcoded harness. Git subfolder captures must explicitly show and validate the repository root.

## Backend builds

- `lib/backend.luau` builds with Cargo at plugin load, caches the binary in `<plugin.data>/backend/`, and queues requests until the build settles.
- Resolve Cargo from absolute host `PATH` entries, then `CARGO_HOME/bin` (or `~/.cargo/bin`), then common Unix installation locations, with native executable lookup as the final fallback. Add the resolved Cargo directory to build `PATH` on every platform. Do not append Unix system directories on Windows or introduce empty segments when `PATH` is unset. `tern.process.run` extends the inherited environment.
- On macOS, use `/usr/bin/xcrun --sdk macosx --show-sdk-path` for `SDKROOT` and `/usr/bin/clang` for native C compilation and both supported Cargo target linkers. Other platforms keep Cargo's defaults.
- Retain complete Cargo output in Tern's log; summarize compiler errors ahead of progress/warnings in the UI. SDK discovery and asynchronous Cargo spawn failures must settle every queued caller.

## Plugin updates

- Start `lib/updates.luau` before the Rust backend. Automatic checks compare the official `main/plugin.toml` stable numeric version at most every 6 hours (`CHECK_INTERVAL`). Keep preferences, attempt/cache timestamps, and pending-install recovery in Tern KV, separate from the library/index.
- Installation requires explicit version-bound UI approval or opt-in automatic installation (off by default and dependent on automatic checks). Invoke only the resolved Tern executable with fixed `plugin install github.com/thegeneralist01/tern-projects --force` arguments, never shell commands from remote metadata. The installer fetches latest official `main`, not a pinned version; success requires disk confirmation of at least the last checked version.
- Discover the installer through absolute host `PATH` entries, user-local Unix CLI/macOS application locations, then native executable lookup. Discovery/spawn failures clear pending approval and release the installation guard. Automatic installation attempts each version at most once, never automatically retries failures, and leaves manual review available. Preserve Tern's protection of linked development checkouts.
- Pending installation status survives reload. On disk-confirmed success, persist `completed_version` and remove pending state. `window.luau` delivers the **Updated!** toast after reload without a panel, acknowledging it under `plugin-update-toast:v1`; the window must not rewrite host-owned updater preferences.
- At startup, clear a saved installation failure only when the installed version reaches its target `latest_version`. Keep check failures with no target and failures targeting newer versions.
- A shared host guard excludes installation and active permanent deletion, including queued deletions that become ready during installation. Update checks never modify the library/index.

## Deletion safety

- Fail closed: verify source identity and idle store conditions before removing files or records. Never delete project files, repositories, or worktrees. Sole exception: after the user explicitly confirms in the Workspaces dialog, remove an OVNFS checkout (`ovnfs rm`) or apply its changes to the source folder (`ovnfs apply`), only after the revalidation in [Workspace safety](#workspace-safety).
- Use verified native CLI deletion commands for Codex/OpenCode. For OMP, Claude, Pi, and Cursor, remove only verified owned session files/artifacts; refuse if the process is running or store ownership cannot be proven.
- OMP cleanup accepts only verified table/FTS schemas and bounded indexing triggers. Delete exact binary-matched session IDs and verified owned dependents; preserve unattributed history. Refuse unknown triggers, foreign-key dependencies, or ambiguous indexed/unindexed dependent identities.
- Revalidate OMP confirmation after acquiring the history write lock with a 5000ms busy timeout. SQL deletion and FTS repair must succeed before transcript removal. Filesystem removal and SQLite commit are not crash-atomic: report partial failures without automatic retry.

## Keyboard shortcuts and chat launch

- Global shortcuts belong to Tern's `settings.json` `keybinds`. Report `cx.actions:keys()` effective bindings to Settings; never store a second keymap in the library, KV, or pane state. Keep panel-only actions/navigation as a separate fixed reference.
- `tern-projects://shortcuts?`, `keyboard?`, and `keyconfig?` require a live focused Projects panel in the calling window. They only report bindings or invoke fixed `preferences` / `open_config` commands; never accept arbitrary commands or file paths.
- `tern-projects://follow?` must not require a focused panel (Refresh and panel init ask from the background). It only answers the calling pane, with the folder of a shell in that pane's own tab.
- While Settings is open, request a keymap snapshot every second. Stop stale polling through pane/generation liveness; identical snapshots must not redraw or disturb dialogs. Tern's Keyboard editor may omit unbound plugin actions: expose copyable IDs and the native settings-file command without inventing defaults.
- Fresh chats use the primary project directory as `cwd`. Pass additional folders through supported harness flags (such as `--add-dir`), or warn before launching primary-only. Quote commands per OS: `shell_join` on Unix, Base64-encoded command blocks on Windows.
- Open tabs and splits through the host CLI, resolving the panel's exact window and session before creation and focus. Splits target the first non-Projects pane in the origin tab (the origin panel if alone). Never substitute the CLI's default window or session when the panel cannot be found.
- New chat and Resume have separate plugin KV placement preferences and both default to a tab. Each can split right/down or open a local desktop window; external app resumes retain their own placement.
- Create `launch:<nonce>` claims after the host CLI fails or when New window requires the desktop process. Store the pane, command, directory, placement and launch kind in the claim; pass only its nonce in the link. Require the exact live focused Projects panel on the local host, expire after 10 seconds, and consume before creation.
- Resolve Codex/Claude Resume commands at both launch boundaries: current persisted host ACP preferences for the CLI, and current window preferences for link fallback. Preserve backend/copy commands and `agents.auto_acp` / `agents.keep_tui` opt-outs.

## Chat preview

- The preview is read-only: the panel fetches the selected chat through the `transcript` library request and never launches an agent or adds a block. A selection moved by a reload or by search paging refetches it; a selection that is not a chat clears the drawer instead of leaving stale text. `Esc`, `Space` on the shown chat, or the close button closes it.
- Keep one transcript request in flight per panel: while it runs, remember only the newest wanted chat and fetch it when the answer lands, and drop answers for a cleared or superseded drawer.
- Open the transcript through the deletion-safe path check (`delete::safe_path`): a real file inside the harness's own history folder (`source` without its `agent:` prefix), with symlinked or escaping paths refused. Parse OMP and Claude Code only; other harnesses keep the backend's "not available" notice, and no preview affordance is offered for them.
- Stream the file line by line and retain only bounded state, over one consistent snapshot: bound the second pass by the first pass's file length, retry both passes once when the file is rewritten, then report that the chat changed instead of mixing versions. OMP sessions are trees, so render only the branch OMP resumes on and ignore abandoned entries: as OMP's loader, the last tree record selects itself (branch summaries, records after a `/tree` jump) unless its `activeLeafId` names the branch it was written beside (`null` clears it; a vanished id falls back to the newest self-selecting record). Files without parent links render in file order. Claude Code keeps the user's text beside tool output and shows human-queued prompts, but not task notifications or non-human origins.
- Return at most the newest 128 KiB of markdown from at most 400 turns, plus how many messages were omitted, so one canvas update stays inside Tern's limits even for a single oversized record. Hide thinking and tool output; condense consecutive tool calls to one line with clipped names and a capped summary.
