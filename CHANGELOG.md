# Changelog

 All notable changes to `tern-projects` will be documented in this file.

## [0.2.41] — 2027-01-02

### Fixed
- **Sidebar divider**: width preferences now work on ultrawide windows, including widths above 72 columns. Projects saves the width on release, not while you're still dragging. Fixes [#52](https://github.com/thegeneralist01/tern-projects/issues/52).
- **Shared sessions**: if another Tern window clamps the sidebar to a different width, Projects stops retrying the same resize without overwriting your preferred width. Fixes [#56](https://github.com/thegeneralist01/tern-projects/issues/56).
- **Open chats**: unchanged idle rows and heartbeat updates no longer redraw the panel; running timers redraw only when the elapsed label changes. Fixes [#54](https://github.com/thegeneralist01/tern-projects/issues/54).
- Thanks to [@DanielAltamirano](https://github.com/DanielAltamirano) for [#53](https://github.com/thegeneralist01/tern-projects/pull/53) and [@ElderOrb](https://github.com/ElderOrb) for [#55](https://github.com/thegeneralist01/tern-projects/pull/55) and [#57](https://github.com/thegeneralist01/tern-projects/pull/57).

## [0.2.40] — 2026-12-31

### Added
- **Windows folder picker**: use **Browse…** or **Ctrl+O** in Add folder or New chat to pick a folder with File Explorer, including on another drive. Confirm the folder in Projects before adding it or starting a chat. Manual browsing starts in the current folder or home directory and still works if Explorer fails.

### Fixed
- **Windows Codex deletion**: Projects now recognizes a valid `\\?\C:\…` rollout even when Windows and Codex spell the home directory differently. The preview lists the rollout once and still refuses paths that escape the store or traverse links. Fixes [#49](https://github.com/thegeneralist01/tern-projects/issues/49).
- Thanks to [@DanielAltamirano](https://github.com/DanielAltamirano) for [PR #50](https://github.com/thegeneralist01/tern-projects/pull/50) and [PR #51](https://github.com/thegeneralist01/tern-projects/pull/51).

## [0.2.39] — 2026-12-30

### Fixed
- **Shared index lock waits**: when another tab's panel is scanning or deleting, requests wait and retry instead of flashing an "Index operation busy" error; a lock still held after about 30 seconds is reported as before. A waiting deletion keeps holding back plugin updates.
- Thanks to [@lucasmen9527](https://github.com/lucasmen9527) for [PR #48](https://github.com/thegeneralist01/tern-projects/pull/48).

## [0.2.38] — 2026-12-29

### Fixed
- **Windows in-app updates**: plugin child processes (installer, backend CLI, Cargo/xcrun, Tern helper commands and host checks) now run with `cwd = tern.plugin.data` instead of inheriting the plugin directory. Previously the in-app installer started with its working directory inside the plugin directory it replaces, failing on Windows with `os error 32` (used by another process). Fixes [#45](https://github.com/thegeneralist01/tern-projects/issues/45).
- Thanks to [@ElderOrb](https://github.com/ElderOrb) for [PR #46](https://github.com/thegeneralist01/tern-projects/pull/46).

## [0.2.37] — 2026-12-29

### Fixed
- **Windows path normalization**: local paths are grouped and compared by normalized identity on Windows, so discovered folders no longer split by `/` vs `\` or case, repository/worktree search scopes and Recents "This folder" match across separator spellings, project labels use either separator, and the GUI renders local Windows paths with backslashes without duplicating folders in the project editor. Fixes [#41](https://github.com/thegeneralist01/tern-projects/issues/41).
- **Codex rollout assistant replies**: Codex chats indexed from rollout files now read assistant replies from `payload.content` (`output_text`) as well as the older `payload.output`; commentary stays searchable without counting as a reply, Windows rollout-only paths are recognized, and a Codex cache revision refreshes existing entries once. Fixes [#43](https://github.com/thegeneralist01/tern-projects/issues/43).
- Thanks to [@ElderOrb](https://github.com/ElderOrb) for [PR #42](https://github.com/thegeneralist01/tern-projects/pull/42) and [@Anarki247](https://github.com/Anarki247) for [PR #44](https://github.com/thegeneralist01/tern-projects/pull/44).

## [0.2.36] — 2026-12-27

### Fixed
- **OpenCode v2 history and deletion follow-ups**: mixed v1/v2 stores recover legacy history when the v2 session has no assistant rows or user text, message counts use message IDs instead of role adjacency, and v2 assistant text follows OpenCode's `withParts` order (session parts then inline content). OpenCode source versions include a parser revision so existing index rows refresh even when the OpenCode timestamp is unchanged. Permanent deletion now snapshots and verifies OpenCode v2 session-owned tables (`session_inbox`, instructions, blob refs, codemode repl, jobs, and optional asset/blob-ref-v2 tables) when present, not only the three core tables. Fixes [#39](https://github.com/thegeneralist01/tern-projects/issues/39).
- Thanks to [@ElderOrb](https://github.com/ElderOrb) for [PR #40](https://github.com/thegeneralist01/tern-projects/pull/40).

## [0.2.35] — 2026-12-27

### Fixed
- **OpenCode v2 history and deletion**: OpenCode v2 chats are indexed from the v2 store (`session_v2`, `session_message`, `session_part`) while v1 stores keep working. Permanent deletion now verifies the same store generation the CLI deletes from, refuses when the CLI and store generations differ, and runs v2 deletion with `--standalone` so no background service is left behind. Fixes [#38](https://github.com/thegeneralist01/tern-projects/issues/38).

## [0.2.34] — 2026-12-26

### Fixed
- **OpenCode v2 is recognized**: OpenCode v2 CLI is recognized by harness discovery and launch planning, while older OpenCode CLI help remains supported. Permanent deletion from Tern stays unavailable for OpenCode v2 until deletion verifies the v2 store ([#38](https://github.com/thegeneralist01/tern-projects/issues/38)).
- Thanks to [@ElderOrb](https://github.com/ElderOrb) for [PR #37](https://github.com/thegeneralist01/tern-projects/pull/37).

## [0.2.33] — 2026-12-26

### Fixed
- **Sidebar stays open with a remote host attached**: a Projects panel that is still listed is no longer mistaken for one the user closed, so the sidebar stays open instead of hiding itself and splitting a second panel into the tab. A panel that was really closed or parked still hides the sidebar everywhere, and a panel replaced by another client is not treated as a user close.
- Thanks to [@ltx15382710886-png](https://github.com/ltx15382710886-png) for [PR #35](https://github.com/thegeneralist01/tern-projects/pull/35).

## [0.2.32] — 2026-12-26

### Fixed
- **One Projects panel per tab**: when two windows can add a panel to the same new tab, every window keeps the lowest pane id and closes the duplicate, so a tab no longer ends up with two sidebars. Closing a duplicate never hides the sidebar, and a panel replaced this way is re-synced in the shown tab.
- Thanks to [@ChiThang-50Cent](https://github.com/ChiThang-50Cent) for [PR #33](https://github.com/thegeneralist01/tern-projects/pull/33).

## [0.2.31] — 2026-12-26

### Fixed
- **Open chats stays on one window's list**: when two windows are attached to the same host, each panel now keeps one window's Open chats list instead of flipping between them. A window on the panel's own machine wins; another window takes over after 15 seconds of silence, and a window-half reload or reopened window keeps its list immediately. Row links carry the publishing window, folder and title, so a click or Mark as unread focuses the right chat on either machine.
- Thanks to [@ChiThang-50Cent](https://github.com/ChiThang-50Cent) for [PR #32](https://github.com/thegeneralist01/tern-projects/pull/32).

## [0.2.30] — 2026-12-24

### Added
- **Re-match project chats**: curated projects now offer **Re-match project chats…** in their context and keyboard menus, with an info icon in the project editor and confirmation explaining retention and re-matching. Changing a project's source folders keeps previously matched chats by default; re-matching clears only that project's retained matches after checking its creation identity, so chats match the project's current folders again. Chats moved here manually stay; pins, archive and unread state, other annotations, and source transcripts are unchanged.
- Thanks to [@TurabiOzturk](https://github.com/TurabiOzturk) for [PR #29](https://github.com/thegeneralist01/tern-projects/pull/29).

## [0.2.29] — 2026-12-24

### Added
- **Unread chats**: right-click a chat → **Mark as unread** to keep it marked unread. Indexed chats retain the flag across refreshes and reindexing, with **Mark as read** or opening, resuming, or previewing to clear it. Open chat panes reuse the existing unseen-result indicator and acknowledge when their tab is focused.
- Thanks to [@TurabiOzturk](https://github.com/TurabiOzturk) for [PR #28](https://github.com/thegeneralist01/tern-projects/pull/28).

## [0.2.28] — 2026-12-23

### Added
- **Antigravity CLI support**: choose `agy` for New chat or as the default harness, launch multi-folder projects, resume chats, search local CLI history, and see running chats in Open chats. History indexing is read-only and excludes desktop-only, child, and archived conversations.
- Thanks to [@TodoSomeThingM](https://github.com/TodoSomeThingM) for [PR #27](https://github.com/thegeneralist01/tern-projects/pull/27).

### Fixed
- **Windows Open chats**: ordinary terminals running `.exe` harness commands are now recognized, including commands with arguments and full or quoted executable paths.
- **Antigravity search stays current**: resuming a chat refreshes its indexed messages even when the CLI rewrites existing history entries.

## [0.2.27] — 2026-12-23

### Added
- **Follows Tern's language**: Projects now uses Tern's configured language, with English and Simplified Chinese translations for the panel, dialogs, menus, commands and plugin metadata. Open pickers and dialogs update without losing input or selection, and saved update messages use the active language.
- Thanks to [@zeroxsama](https://github.com/zeroxsama) for [PR #24](https://github.com/thegeneralist01/tern-projects/pull/24).

### Fixed
- **Sidebar works on remote hosts**: opening Projects on a remote-host tab no longer fails with "Local host required". The sidebar follows tabs of the current host and creates its panel there; each remote host needs `tern-projects` installed there too, and Projects shows the install command if its host half is missing. Remote panel widths are requested from that host's host half, and hiding or closing the sidebar closes panels across hosts.

## [0.2.26] — 2026-12-23

### Fixed
- **Sidebar width stays stable when switching tabs**: the window now remembers its derived column total in `sidebar-window.json`, so visiting a background tab after resizing the sidebar no longer re-derives the total from that tab's stale width and resizes the window. Terminal width stays put on the first visit to each tab.

## [0.2.25] — 2026-12-23

### Fixed
- **Sidebar stays put on tab switches**: each open local tab now keeps its own Projects panel at the saved width and share instead of moving one panel between tabs and stepping the split with repeated resizes. Terminals and agent panes keep their width when switching tabs; a dragged divider propagates to other tabs, and search mode and query follow across tabs.
- **Rapid sidebar toggling no longer jams closed**: window-owned sidebar state (`open`, width, share) now lives in `<data>/sidebar-window.json` instead of sharing `kv.json` with the panel VM, preventing stale writes from resurrecting `open=false`. Old KV values migrate once, and panel width settles from the block's reported columns.
- **Sidebar cleanup**: closing a panel now unmounts it cleanly so late backend replies no longer throw; remote-host tabs are ignored when creating panels, and hiding or closing a panel hides it across all local tabs.

## [0.2.24] — 2026-12-22

### Added
- **Fuzzy harness picker search**: type to filter and rank harnesses and custom commands in the New chat / Default harness picker; arrow keys move, Enter starts the selected harness.

## [0.2.23] — 2026-12-22

### Added
- **Cached harness checks**: the New chat harness picker probes installed CLIs in parallel and caches the result for five minutes (`<data>/harnesses-cache.json`, keyed by home + `PATH`). **Retry tool check** bypasses the cache; launch still verifies the chosen CLI live.
- **Custom OMP wrappers on resume**: when the default harness is a custom OMP command (for example `omp-astra --profile work`), resuming an OMP chat uses that wrapper prefix instead of plain `omp`.

### Changed
- **Faster update checks**: automatic plugin update checks now run every 15 minutes instead of every 6 hours. Automatic installation remains opt-in; with it enabled, new releases land while Tern is running.

## [0.2.22] — 2026-12-22

### Added
- **Custom commands and profiles**: add named commands such as `omp-astra` or `omp-work --profile work` under **Settings → Custom commands**. They appear alongside the built-in harnesses in **Default harness** and **New chat with…** (`⌥⌘M` / `Ctrl+Alt+M`), so a different profile can be picked on the fly without changing settings. Commands run verbatim in the primary folder; extra folders warn before launching. Remote launches wrap custom commands in `ssh -t`.
- **Terminal choice**: choose **Terminal** as the default or in **New chat with…** to open a plain shell in the folder and pick your own agent or profile manually. Works for local and remote folders.
- **Simpler one-off harness shortcut**: **New chat with…** now uses `⌥⌘M` / `Ctrl+Alt+M` instead of `⌥⇧⌘N` / `Ctrl+Alt+Shift+N`, avoiding Tern's **New note** chord; **New chat** stays `⇧⌘N` / `Ctrl+Alt+N`.

## [0.2.21] — 2026-12-21

### Fixed
- **Open chats elapsed timer** now survives plugin reloads and keeps counting through repeated agent progress updates instead of restarting at zero.

## [0.2.20] — 2026-12-21

### Added
- **Omnipresent sidebar**: the Projects panel is now a left sidebar that follows the shown tab — it moves with you on tab switches, opens at a comfortable 64-column default, keeps the width you drag the divider to across hide/reopen, and `⇧⌘B` (`Ctrl+Shift+B` elsewhere) shows or hides it. Because Tern's preset owns `⇧⌘B`, the first start writes a one-time `shift+cmd+b` → `plugin.tern-projects.projects` binding to Tern's `settings.json` unless you already bound that chord. A panel lost to a plugin reload or a closed tab is recreated; closing it with `⌘W` hides it until you toggle it back.
- **T3-style chat sidebar**: an **Open chats** section lists every chat pane open in this window across sessions/tabs (agent blocks and harness-running terminals) with colorful per-chat icons/rails, status (`Working 12s`, `Needs you 12s`, `Done`, `Failed`, `Idle`) and a `current` marker on the focused chat; clicking switches session/tab and focuses the pane. The focused chat row also gets a tinted background and stronger rail/title weight, and project names in open-chat rows are bolded and brightened for quick scanning. Section headers (**Open chats**, **Pinned**, **Projects**, **Recents**) are collapsible with chevrons and persist their collapsed state in KV. Single-clicking a chat row selects it; double-clicking (or Enter) opens it — resuming it, or focusing the live pane already showing it. Chat rows are two-line (project, then `· @host` for remote chats only, then PR chip) with tabular ages. Remote folders in **Found** are grouped per host, show the host badge, and do not offer local New chat or Delete.
- **GitHub pull requests**: with `gh` installed and signed in, chats show their branch's PR state (`#123 ✓/✗/◔`, `draft`, `merged`, `closed`), projects show their current-branch PR and up to three open PRs when expanded (click opens the PR), and Settings gains a **Pull requests** card. Results are cached per repo for two minutes (`<data>/prs-cache.json`) and refreshed on Refresh; missing or unauthenticated `gh` stays silent in rows and is explained only in Settings.
- **Global Projects commands**: `Projects: New chat` (`⇧⌘N` / `Ctrl+Alt+N`) opens the place picker even when the sidebar is hidden (it shows the sidebar); `Projects: New chat with…` (`⌥⌘M` / `Ctrl+Alt+M`); `Projects: Open chats…` (`⌥⌘O` / `Ctrl+Alt+O`); `Projects: Next open chat` / `Previous open chat` (`⌃⌥⌘]` / `⌃⌥⌘[`). Tern owns `⌘N` (New window) and `⌥⌘N` (New note), so `⌘N` no longer opens Projects' picker and the one-off harness picker avoids `⌥⌘N` / `Ctrl+Alt+Shift+N`. All appear in Tern Settings → Keyboard under Projects and in Projects Settings → Global shortcuts.
- **Open chats switcher & cycling**: lists every open chat pane in the current Tern window across sessions and tabs (agent blocks plus harness terminal panes), fuzzy-filters, and switches session/tab and focuses the exact pane; Next/Previous cycle without opening the sidebar. Live Working rows and focus links now switch sessions too.
- **Fuzzy picker search**: picker filtering matches ordered subsequences and multi-token queries, ranking substring matches first then closer subsequence matches.
- **New chat place picker**: sidebar New chat / `⇧⌘N` now asks where to run — **This folder**, **Choose another folder…**, configured remote hosts (then remote folder suggestions or a typed path), and **Add remote host…** inline when no hosts exist. Right-click a project or panel options → **New chat on a host or folder…** opens the same picker. Add remote folder / New chat host pickers also show an actionable **Add remote host…** row and explain where hosts come from instead of an empty "No hosts yet".
- **Remote hosts**: Settings → **Remote hosts** now discovers Tailscale peers (`tailscale status --json`, including the app-bundled CLI), keeps `~/.ssh/config` (following `Include` globs) and Tern's saved hosts, and accepts any typed destination (`user@host`, IP, `host:port`, `[ipv6]:port`). Explicit ports are honored by ssh, rsync and remote resume/launch commands.
- **Hybrid projects**: discovered remote folders can start a chat on their host (New chat / New chat with…) and be saved as projects; project source folders may include remote folders stored as `ssh://<host><absolute path>` (editor → **Add remote folder…** → host → pick a folder seen in its chats or type a path). Chats under those remote folders match the project alongside local-folder chats, with host badges; **New chat** asks **This machine** or one of the project's remote folders and starts the chosen harness on that host over SSH. Local rules never match remote chats and remote rules never match local ones; folder edits retain previously matched remote chats too.
- **Remote chats**: Settings → **Remote hosts** adds SSH hosts from `~/.ssh/config` (following `Include` globs) or Tern's saved hosts. Projects mirrors only harness history folders with `rsync --delete --prune-empty-dirs` over non-interactive SSH, indexes them with a host badge (`uid` suffixed `@host`), and resumes a remote chat through a local `ssh -t host 'cd … && <resume>'` tab. Remote chats appear in global recents, `all` search, pins, archive and explicit assignments; they never match local project folder rules or folder scopes. Remote folders discovered in **Found** group per host and are read-only (no local New chat, no PR lookup). Deleting a remote chat is refused and the action is hidden; **Forget** removes only the local mirror and its index rows. SQLite-backed OpenCode/Cursor stores and Codex state databases are not mirrored (Codex JSONL sessions are).
- Index schema v2 adds `sessions.host` and host-scoped `sources`; existing indexes are rebuilt automatically and `library.sqlite` is untouched.

### Fixed
- Reopening the sidebar no longer raises a timer error while the panel mounts, so it reliably settles at its remembered width.
- **Open chats** elapsed times keep counting through repeated working updates instead of resetting every few seconds.

## [0.2.19] — 2026-12-17

### Fixed
- **Create project** and other dialogs now have a solid background on macOS. The selected icon and primary button label are visible again ([#20](https://github.com/thegeneralist01/tern-projects/pull/20), fixes [#19](https://github.com/thegeneralist01/tern-projects/issues/19)).
- Thanks to [@NikolaiUgelvik](https://github.com/NikolaiUgelvik) for the report and fix.

## [0.2.18] — 2026-12-08

### Fixed
- **Workspaces dialogs**: **New workspace**, branch, apply preview, removal and the workspace actions menu now open as a dialog over a dimmed list, with their title, instead of drawing their text, name field and buttons straight over the Workspaces page ([#18](https://github.com/thegeneralist01/tern-projects/issues/18)).

## [0.2.17] — 2026-12-02

### Added
- **Chat placement**: choose where **New chat** and **Resume** open — **New tab** (default), **Split right**, **Split down**, or **New window** on the local desktop — under Projects Settings. The two choices are independent; splits open beside the tab's work pane instead of dividing the sidebar, and external-app resumes still open in their app.
- Thanks to [@theLastOfCats](https://github.com/theLastOfCats) for [PR #14](https://github.com/thegeneralist01/tern-projects/pull/14).

### Fixed
- **Symlinked folders**: Recents' **This folder** and Search's **Worktree** / **Repository** scopes now find chats started in a folder reached through a symlink, such as `/tmp` on macOS ([#15](https://github.com/thegeneralist01/tern-projects/issues/15)).

## [0.2.16] — 2026-11-18

### Added
- **Optional OVNFS Workspaces**: a hidden-when-uninstalled tab for creating and forking checkouts, native Tern agent status, source-change and commit inspection, guarded apply previews and removal, branch preservation, and adding unassigned workspaces as projects. Commit warnings cover all checkout refs; save-before-remove requires all unreturned commits to be reachable from HEAD. Apply is disabled when Git history is unreadable. New chat follows the normal default-harness/picker flow in the checkout. Discovery includes official installer locations; Refresh picks up installation or removal without reopening. Workspace UI verified on Linux only; macOS and Windows have not been tested interactively.
- **Read-only chat preview**: **Preview** (dock button, actions menu, or `Space` in Projects) opens the selected OMP or Claude Code chat in a drawer over the lower part of the panel, as a chat view (your messages right, the agent's left), without starting the agent or adding a block to the layout. Thinking and tool output stay hidden, consecutive tool calls condense to one line, prompts you queued while the agent worked appear as your messages, an OMP session shows only the branch OMP resumes on (including one you returned to with a branch summary), and long chats show their newest part. The drawer follows the selection and keeps the selected row visible above it; `Esc`, `Space` on the shown chat, or its close button closes it. Settings and Workspaces hide the drawer.
- Thanks to [@chrisro320](https://github.com/chrisro320) for [PR #11](https://github.com/thegeneralist01/tern-projects/pull/11) and [PR #13](https://github.com/thegeneralist01/tern-projects/pull/13).

## [0.2.15] — 2026-11-14

### Added
- **Sidebar position memory**: closing Projects with its shortcut remembers which side of its neighbor it sat on (left, right, above or below), and the next panel opens on that side instead of always on the left. Only a panel that lands beside its neighbor is narrowed to the sidebar width. The Projects shortcut on a focused panel also closes it right after a plugin reload, instead of first only refocusing it; Search and Settings still switch it.
- **Recents folder scope**: a **This folder** / **All** toggle beside Projects' Recents header narrows the 15 most recent chats to those started in the panel's folder, using the same matching as Search's Worktree scope (so a repository's subfolders count as one folder). **This folder** is the default; **All** shows the previous global list. Ignored source folders stay hidden from both scopes. The choice is remembered across panel reopen and plugin reload, a panel retargeted to another folder keeps that folder across reload until the tab's terminal is followed again (see below), an empty folder shows its own empty state, a scope switch never shows the previous scope's chats, and the same scopes are reachable from Panel options (`Shift + F10`). Search is unchanged.
- **Panel folder follows the terminal**: the folder behind **New chat**, Recents' **This folder** and Search's **Worktree** / **Repository** scopes (unless Search is pinned to a discovered folder) now follows the terminal or agent last focused in the panel's tab, as Tern's Files pane does. A `cd` there or a click on another terminal updates it in place without closing open dialogs or leaving the Recents page (a row menu for a chat from the old folder closes with its row); **Refresh** re-reads it. After a plugin reload, until you click a terminal, the panel follows the tab's focused or only terminal. Previously the panel kept the folder it was opened with until reopened.
- Thanks to [@chrisro320](https://github.com/chrisro320) for [PR #10](https://github.com/thegeneralist01/tern-projects/pull/10) and [PR #12](https://github.com/thegeneralist01/tern-projects/pull/12).

## [0.2.14] — 2026-11-13

### Fixed
- **Remote chat launches**: start and resume chats through the host CLI in the originating panel's window and session, preserving ACP preferences. Link fallback receives a fresh authorization lifetime after CLI failure.

## [0.2.13] — 2026-11-12

### Added
- **Source-folder ignores**: Discovered folders offer a reversible **Ignore source folder…** action; Settings lists ignored paths with **Unignore**. Rules cover existing and future descendant/worktree chats consistently across projects, recents, pins, search, and archived browsing, before counts and pagination. Library schema v3 preserves rules across index rebuilds without changing transcripts, assignments, retained memberships, pins, or archive state.
- **Pull request checks**: GitHub Actions runs backend tests and Clippy correctness/suspicious-pattern checks on Linux, macOS (Intel), and Windows, compiles runtime Luau and enforces strict headers, and validates workflows and shell scripts. A stable **PR checks** status aggregates the results; fork runs require no secrets and use read-only permissions and pinned, verified tools.

### Changed
- **Library compatibility**: source-folder ignores upgrade library schema v1/v2 to v3. Older builds cannot open v3; they refuse it without overwriting data. Back up the library before upgrading if rollback is required.
- **Portable integration fixtures**: select Cursor storage by platform, JSON-escape Windows worktree paths, compare folder and repository roots without platform-specific spelling assumptions (including concurrent first-open checks), and generate synthetic Git metadata inside the temporary home for clean CI checkouts.

### Fixed
- **ACP resumes**: Codex and Claude Code Resume open Tern’s ACP interface when automatic ACP is enabled, while respecting each agent’s own-interface preference. Copied resume commands remain portable CLI commands.

## [0.2.12] — 2026-11-06

### Fixed
- **Rust toolchain discovery and builds**: honor Cargo installations selected through the host's `PATH` before checking Cargo home and common Unix installation locations, including Homebrew. Add the resolved Cargo directory to the build `PATH` across platforms so Cargo can find `rustc` and sibling tools, while preserving Apple's SDK/compiler overrides on macOS.
- Thanks to [@lumiarna](https://github.com/lumiarna) for their first contribution in [PR #1](https://github.com/thegeneralist01/tern-projects/pull/1).

## [0.2.11] — 2026-11-05

### Added
- **Native shortcut customization**: Projects Settings shows Tern’s actual global bindings, including user overrides, unbound commands, multiple shortcuts, and key sequences. **Edit in Tern** opens native Settings; copyable action IDs and **Open settings.json** cover unbound commands absent from Tern’s Keyboard page. Panel-only controls remain a separately labeled reference, with no second shortcut configuration.

## [0.2.10] — 2026-11-04

### Added
- **Update confirmation toast**: successful manual and automatic in-app updates show **Updated!** with the installed version, even if the Projects panel closes during reload. Failed or unconfirmed installations stay silent; acknowledged successes are not repeated on subsequent reloads.

### Fixed
- **Chats survive project folder changes**: existing indexed chats remain associated with their project when its source folders are changed or renamed, including archived chats and overlapping projects. Retained associations survive reindexing and apply to project-scoped search; explicit assignment choices still take precedence. Reusing the old path does not pull unrelated new chats into the project. Historical missing paths resolve through surviving parents, including macOS filesystem aliases. Original transcripts are unchanged.

## [0.2.9] — 2026-11-03

### Changed
- **Update checks every 6 hours**: automatic checks now run at startup when the last check is at least 6 hours old, then every 6 hours, instead of daily. With Automatic installation enabled, new releases arrive within about 6 hours.

## [0.2.8] — 2026-11-03

### Added
- **Automatic installation**: opt-in automatic updates under Settings → Plugin updates (off by default). When enabled alongside automatic checks, newly checked official versions install without manual review. Automatic installation attempts at most once per version without automatic retry on failure, defers while permanent chat deletion is active, and preserves manual review after a failed attempt.

## [0.2.7] — 2026-11-03

### Fixed
- **Stale update errors**: after a terminal update installs the version a failed in-app installation targeted (or newer), Settings shows the plugin as current instead of keeping the old installer error. Check failures and failures for versions still newer than the installation remain visible.

## [0.2.6] — 2026-11-03

### Fixed
- **In-app installer discovery**: resolve the Tern executable from the host's PATH or standard user-local CLI and macOS application locations before starting the approved installation. Updates no longer depend on the GUI host finding a bare `tern` command. Installation consent, deletion exclusion, disk verification, and the single-attempt policy are unchanged.
- Older installations that cannot launch the installer can bootstrap this fix with the README's manual update command from a terminal.

## [0.2.5] — 2026-11-03

### Fixed
- **macOS backend builds**: use the selected Apple SDK and compiler/linker together. An older linker inherited through `PATH` can otherwise fail on newer Command Line Tools SDK architecture entries even when Rust and Cargo are installed.
- **Build diagnostics**: surface compiler errors instead of leading progress/warning output, keep complete Cargo output in Tern's log, and distinguish SDK discovery, Cargo startup, and compilation failures.

## [0.2.4] — 2026-11-03

### Added
- **Plugin update checks**: checks the official stable manifest version at startup when due and every 24 hours, with a persistent opt-out, Check now, and available-update notice.
- **Consent-based installation**: Settings shows installed/latest versions, offers Cancel-first installation review, and always provides the README's manual command. Installation uses Tern's supported installer, verifies the resulting version from disk, recovers status after plugin reload, and never overwrites a linked checkout.
- **Deletion-safe updates**: the in-app installer and permanent chat deletion exclude one another, including deletion requests queued during an installation. Checks remain independent of the Rust backend.

### Fixed
- **OMP permanent deletion**: removes prompt history attributed to the selected session and verified owned dependents, while preserving other sessions and unattributed prompts. Unsupported schemas, trigger side effects, ambiguous identities, busy stores, and stale confirmations refuse before source removal; SQL statement failures roll back before unlinking transcripts.
- **Projects commands and New chat on Tern 0.9.5**: `Projects`, `Projects: Search` and `Projects: Settings` now open the panel, and **New chat** opens its tab. Tern 0.9.5's `cx.session:pane(id)` and `cx.layout:split(id, …)` can return nil for a live pane id, so the window now looks panes up through `cx.session:panes()` and opens the panel with `cx:new_block(…, "split")` when `split` finds no target.
- Thanks to [Florian Séran (@flosrn)](https://github.com/flosrn) for this fix, imported from [commit `abcdcdf`](https://github.com/flosrn/tern-projects/commit/abcdcdfc87f85868d38835e5d7fbaa0fb7b3648e).
- **Responsive New chat**: a configured default harness skips the full tool survey. Preparation shows progress and Cancel, with 15-second launch-plan and 65-second survey deadlines. Timed-out launch plans retain verified alternatives; failed surveys offer an explicit retry without enabling unverified tools.
- **Request lifecycle**: spawn failures reach callers, failing build callbacks no longer strand other requests, and cancelled or superseded launches cannot start queued processes or apply late results.
- **Launch authorization**: short-lived, pane- and payload-bound claims isolate concurrent launches, reject changed commands and replay, and preserve the focused local Projects-panel requirement. Cancel now works while a picker is open.
- **Windows paths**: launch plans, OMP overlays, saved project folders, and folder browsing use normal drive/UNC spellings instead of `\\?\` prefixes. Unsupported device paths and non-Unicode paths are preserved rather than silently redirected.
- Thanks to [Shengfu Zhao (@Zestful-ss)](https://github.com/Zestful-ss) for the [Windows launch fix](https://github.com/Zestful-ss/tern-projects/commit/adb7395f50fdd5331e015a8fecb7b1e76fdbd85c), [folder-storage fix](https://github.com/Zestful-ss/tern-projects/commit/7470c81b6dd21dfebc200dbfd4c7e77ba5619947), [New-chat improvements](https://github.com/Zestful-ss/tern-projects/commit/cca6635cb7081fc1c43e74ec39ab60d2c07cdcba), and [OMP history cleanup](https://github.com/Zestful-ss/tern-projects/commit/f70784911f20fb04e22a92e6c3bd5467ec6a4a6d). Original authorship is preserved; upstream safety and interaction corrections are recorded separately.

## [0.2.3] — 2026-10-16

### Added
- **Visual hierarchy**: title-case section headings (`Pinned`, `Projects`, `Folders`, `Recents`), aligned margins, and an inline `+` button on the Projects header for immediate project creation.
- **Multi-folder workspaces**: projects group multiple source folders with a designated **Primary** launch directory; automatic `--add-dir` flag passing for supported harnesses (OMP, Claude Code, Codex).
- **One-handed keyboard navigation**: 4-stop `Tab` view cycling (`My projects` ➔ `Discovered` ➔ `Search` ➔ `Settings`), `Shift+F10` options menu, keyboard-navigable archived pages (`Ctrl+P` / `Ctrl+N`), and `Esc` hide for in-flight mutations.
- **Inspectable dock**: dedicated branch indicators (`⎇ main`) that don't truncate when directory paths are long.
- **Safe operation lifecycle**: operation errors stay inside their active sheet; in-flight tasks can be dismissed (`Esc`) without cancelling background execution.

### Changed
- Overlay cards, dialogs, and menus now use solid backgrounds (`var(--card)`) to eliminate background bleed-through.
- Unified primary buttons to match native Tern sheet styling in both light and dark appearances.

### Fixed
- Serialized SQLite first-open initialization lock to eliminate database busy errors during concurrent first launches.
- Preserved nearby row selection when an active project, pin, or chat is archived, unpinned, or deleted.

---

## [0.2.2] — 2026-10-15

### Added
- **Automatic backend build**: compiles the Rust indexer in the background on first plugin load without manual steps.
- **Product rename**: clean migration from legacy `tern-sessions` namespace to `tern-projects`.

### Fixed
- Serialized index schema migration in a single SQLite transaction with lock re-checks to prevent startup races.

---

## [0.2.0] — 2026-10-15

### Added
- Curated **My Projects** view alongside automatic **Discovered** folder groups.
- Durable project metadata storage in `library.sqlite`, isolated from the disposable search cache.
- Fresh chat launching directly into installed agent CLIs (`omp`, `claude`, `codex`, `pi`, `opencode`, `cursor`).
- Global pinned chats and 15-chat recents list.
- Local chat archiving and verified native deletion across all 6 supported harnesses.
