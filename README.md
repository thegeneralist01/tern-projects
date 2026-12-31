<h1 align="center">tern-projects</h1>

<p align="center"><b>Every agent. Every project. Every machine. One sidebar.</b><br>
A native, keyboard-first command center for your AI coding life inside <a href="https://stencil.so/tern">Tern</a>.</p>

<p align="center">
  <a href="https://github.com/thegeneralist01/tern-projects"><img alt="GitHub stars" src="https://img.shields.io/github/stars/thegeneralist01/tern-projects?style=for-the-badge&logo=github&color=7c9cff"></a>
  <a href="https://github.com/thegeneralist01/tern-projects/blob/main/LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-2dd4bf?style=for-the-badge"></a>
  <a href="https://stencil.so/tern"><img alt="Made for Tern" src="https://img.shields.io/badge/made%20for-Tern-8ab4ff?style=for-the-badge"></a>
  <img alt="7 harnesses" src="https://img.shields.io/badge/harnesses-7-fbbf24?style=for-the-badge">
</p>

<p align="center">
  <img src="docs/showcase/hero.png" alt="tern-projects — every agent, every project, every machine, one sidebar" width="100%">
</p>

<p align="center">
  <a href="#quickstart"><b>Install</b></a> ·
  <a href="#the-tour"><b>Tour</b></a> ·
  <a href="#why-tern-projects"><b>Why tern-projects</b></a> ·
  <a href="#keyboard-first-controls"><b>Shortcuts</b></a> ·
  <a href="#supported-coding-harnesses"><b>Harnesses</b></a>
</p>

---

## Quickstart

Run this inside Tern:

```sh
tern plugin install github.com/thegeneralist01/tern-projects
```

Then press **`⇧⌘B`** (`Ctrl+Shift+B` on Windows/Linux) to show or hide the sidebar. Tern's preset owns `⇧⌘B` for browser picture-in-picture, so on first start Projects writes a one-time `shift+cmd+b` → `plugin.tern-projects.projects` binding to Tern's `settings.json` unless you already bound that chord — change it any time in **Tern Settings → Keyboard → Projects**.

Tern fetches the plugin and its background Rust engine builds automatically on first load. No manual compile step is needed; Cargo and your platform's native C build tools are required.

Using Tern's remote hosts? Install the plugin on each machine whose tabs should show the sidebar, too: run the same `tern plugin install github.com/thegeneralist01/tern-projects` in a pane on that host. The sidebar is a host block, so the remote host needs its host half; if it is missing, Projects shows the exact install command.

<details>
<summary><b>Build, Cargo discovery, and updates</b></summary>

- Cargo discovery checks absolute entries in Tern's host `PATH` first, then `$CARGO_HOME/bin` (or `~/.cargo/bin`) and common Unix installation locations, including Homebrew. The build environment includes the resolved Cargo directory so `rustc` and sibling tools remain available even when the GUI host has a limited `PATH`.
- On macOS, install Apple developer tools (`xcode-select --install` if needed) or select your Xcode installation. Automatic builds use the SDK selected by `xcrun --sdk macosx` and Apple's compiler/linker rather than mixing an unrelated `cc` from `PATH` with a different SDK.
- Projects checks the official GitHub repository at startup when its last check is at least 15 minutes old, then every 15 minutes while Tern is running. "Startup" means the Tern daemon loading the plugin (for example after a reboot, quitting Tern, or a plugin reload); opening the Projects panel does not check. Checks compare stable versions in `plugin.toml`. Disable **Automatic checks**, or use **Check now**, under **Settings → Plugin updates**.
- By default installation requires manual approval: choose **Review…** and explicitly confirm **Install update**. You can opt in to **Automatic installation** under Settings → Plugin updates (Off by default, requires Automatic checks). Automatic installation makes at most one attempt per version; if it fails, it is not retried automatically for the same version, and **Review…** remains available.
- Successful in-app updates show an **Updated!** toast with the installed version, including after the plugin reloads and when the Projects panel is closed. For a manual update:

```sh
tern plugin install github.com/thegeneralist01/tern-projects --force
```

**Copy command** in Plugin updates copies that same command, including when a check or installation fails. Tern's installer replaces plugin files, not your project library or plugin data; the history index remains a rebuildable cache. Tern refuses to overwrite linked development checkouts, so update the linked checkout instead. The in-app installer refuses to run while permanent chat deletion is active, and deletion cannot start during installation.

</details>

---

## The tour

<p align="center">
  <img src="docs/showcase/open-chats.png" alt="Open chats — live, colorful, across sessions and tabs" width="100%">
</p>

<p align="center">
  <img src="docs/showcase/hybrid-projects.png" alt="Hybrid projects — local and remote folders in one project" width="100%">
</p>

<p align="center">
  <img src="docs/showcase/search-preview.png" alt="Full-text search and read-only chat preview" width="100%">
</p>

<p align="center">
  <img src="docs/showcase/start-anywhere.png" alt="New chat place picker — local folders and remote hosts" width="100%">
</p>

<p align="center">
  <img src="docs/showcase/custom-profiles-flow.png" alt="Custom profiles — add commands, choose a default, pick a profile on the fly" width="100%">
</p>

<p align="center">
  <img src="docs/showcase/remote-hosts.png" alt="Remote hosts — SSH config, Tailscale, or any destination you type" width="100%">
</p>

---

## Why tern-projects?

Standalone agent apps such as **T3 Code** give one agent a polished home in one window. `tern-projects` lives where your terminals already are and treats every harness, folder, machine, and session as one searchable, resumable workspace.

| | **tern-projects** | Standalone agent apps (e.g. T3 Code) |
|---|---|---|
| **Where it lives** | Native sidebar inside **Tern** — beside your shells, splits, and files, following every tab | A separate app/window away from your terminal workflow |
| **Harnesses** | **OMP · Claude Code · Codex · Pi · OpenCode · Cursor · Antigravity CLI** — one unified index | Typically one or two vendors' agents |
| **Projects** | Curated multi-folder projects, **hybrid local + remote folders**, icons, primary folder, retained memberships | Project lists scoped to local folders |
| **Remote** | `~/.ssh/config` (with `Include` globs), **Tailscale peers**, Tern saved hosts, or any `user@host` / IP / `host:port`; mirror + resume over `ssh -t` | Varies; often local-only or cloud-hosted |
| **Live awareness** | **Open chats** across sessions and tabs, colorful per chat, Working / Needs you / Done / Failed, one-click focus, fuzzy switcher and cycling | Thread list, usually limited to one window/workspace |
| **Pull requests** | PR chips on chats and projects (`#128 ✓`, `draft`, `merged`, `closed`) from `gh`, cached and refreshed on demand | Not usually surfaced per thread |
| **Search** | **FTS5 full-text search** across every harness, scoped to worktree / repository / all history | Per-app search, not across tools |
| **Preview** | **Read-only chat preview** in a drawer without launching an agent | Opening a thread usually starts a runtime |
| **Workspaces** | Optional **OVNFS** disposable checkouts with preview, apply, and remove safety | Built-in worktrees in some apps |
| **Deletion** | Verified, fail-closed permanent deletion with previews and revalidation | Varies; deleting often loses history with no preview |
| **Cost & source** | **MIT, open source, local-first** | Proprietary app or cloud service |

*Comparison reflects typical standalone agent UIs such as T3 Code Alpha at the time of writing; features change. Tern Projects is complementary: it organizes and resumes the agents you already run.*

### The features other agent UIs don't give you together

- 🪟 **Omnipresent sidebar, T3-style** — The panel stays pinned left in every tab, and switching tabs never moves or reflows it or your terminals. It opens at a comfortable 64-column default, remembers the width you drag the divider to across hide/reopen, and hides with `⇧⌘B`. Every section (**Open chats**, **Pinned**, **Projects**, **Recents**) is collapsible with chevrons and remembers its state.
- 🌈 **Open chats, live and in color** — Every chat pane open in this Tern window across sessions and tabs, with a stable color per chat, harness glyph, status (`Working 12s`, `Needs you 12s`, `Done`, `Failed`, `Idle`), a `current` marker, and click-to-focus that switches session and tab automatically.
- 🧩 **Hybrid projects** — A project can mix local folders and remote folders (`ssh://host/path`). Use **Add remote folder…** in the project editor, pick a host and a folder seen in its chats or type an absolute path. Local rules never match remote chats and remote rules never match local chats; explicit assignments and retained memberships work across both.
- 🖥️ **Bring your own machines** — Add remote hosts from `~/.ssh/config` (including `Include` globs), **Tailscale** peers (`tailscale status --json`: MagicDNS name, online state, IP), Tern's saved hosts, or type any destination yourself: `user@host`, an IP, `host:port`, `[ipv6]:port`. Projects mirrors only harness history folders over non-interactive SSH with `rsync`, indexes them with a full `@host` badge, and resumes a remote chat in a local tab through `ssh -t [-p port] host 'cd … && <resume>'`. **Forget** removes only the local mirror and index rows.
- 🔀 **Pull requests in the sidebar** — With the [GitHub CLI](https://cli.github.com) (`gh`) installed and signed in, chats show their branch's PR state (`#123 ✓`, `✗`, `◔`, `draft`, `merged`, `closed`), projects show their current-branch PR and up to three open PRs when expanded, and Settings gets a **Pull requests** card. PR state is cached per repo for two minutes (`<data>/prs-cache.json`) and refreshed on Refresh; clicking opens the PR in your browser. Without `gh` the list stays quiet.
- 🚀 **Start a chat anywhere** — The sidebar **New chat** button or `⇧⌘N` (`Ctrl+Alt+N`) opens a fuzzy place picker even when the sidebar is hidden (the command shows it): **This folder** (the followed folder), **Choose another folder…**, every configured **remote host** (pick a folder seen in its chats or type a remote path), and **Add remote host…** right there if none exist yet. Project rows keep their project-targeted New chat; hybrid projects ask **This machine** vs **@host**.
- 🔄 **Open chats switcher & cycling** — **Open chats…** (`⌥⌘O` / `Ctrl+Alt+O`) fuzzy-searches every chat pane open in this Tern window across sessions and tabs; Enter switches session/tab and focuses the exact pane. **Next open chat** (`⌃⌥⌘]` / `Ctrl+Alt+Shift+]`) and **Previous open chat** (`⌃⌥⌘[` / `Ctrl+Alt+Shift+[`) cycle without opening the sidebar. Pickers use fuzzy matching (substring matches first, then ordered subsequences).
- 🎛️ **Custom commands & profiles** — Under **Projects Settings → Custom commands**, add named commands such as `omp-astra` or `omp-work --profile work`. They appear alongside the built-in harnesses in **Default harness** and **New chat with…** (`⌥⌘M` / `Ctrl+Alt+M`), so you can pick a different profile every time without editing settings. Choose **Terminal** to open a plain shell in the folder and pick your own agent or profile manually. A custom OMP wrapper set as the default is also used when resuming OMP chats.
- 🎯 **Primary Launch Directories** — Pick one folder as **Primary** (where fresh agent sessions spawn), while additional directories are automatically supplied via `--add-dir` to harnesses that support multi-folder workspaces (OMP, Claude Code, Codex).
- 🔍 **Instant Full-Text Search** — FTS5-powered search across all your past sessions. Filter by **Worktree**, **Repository**, or **All history** with live keyword highlighting.
- 👁️ **Read-only Chat Preview** — Select an OMP or Claude Code chat and choose **Preview** (or press `Space` in Projects) to read it in a drawer inside the panel without starting the agent: your messages on the right, the agent's on the left, tool calls condensed to one line, the newest part of long chats. The drawer follows your selection; `Esc`, `Space` or its close button closes it.
- 📌 **Global Pins & Recents** — Keep critical threads pinned to the top of your sidebar. Recents keeps your 15 most recent chats one click away; by default it shows **This folder** — chats started in the panel's folder (the same matching as Search's Worktree scope) — and **All** switches to every folder. The choice is remembered.
- 📂 **Follows Your Terminal** — The panel's folder (used by **New chat**, Recents' **This folder** and Search's **Worktree** / **Repository**) follows the terminal or agent you last focused in the same tab, like Tern's Files pane: `cd` there, or click another terminal, and the panel updates without reopening. Open dialogs and the current page stay; **Refresh** reads the folder again.
- **New chat & Resume placement** — Under **Projects Settings**, choose **New tab** (default), **Split right**, **Split down**, or **New window** (local desktop only) independently for new chats and resumed chats. Chats that use an external app still open there.
- **Unread chats** — Right-click a chat → **Mark as unread** to keep it visible as unread. Indexed chats retain the flag across refreshes and reindexing; open, resume, preview, or **Mark as read** to acknowledge them. Open chat panes use the existing unseen-result indicator and acknowledge when their tab is focused.
- **Correct a project's folder matches** — Changing source folders keeps previously matched chats by default. Right-click the project → **Re-match project chats…** to match its current folders instead; hover the info icon in the editor or confirmation for a plain explanation. Chats moved here manually stay; transcripts, pins, archive state, and unread state are unchanged.
- 🗄️ **Local Archiving & Safe Deletion** — Archive threads to hide them without losing data, or permanently delete sessions via verified native CLI calls with previews and revalidation.
- 🧰 **Workspaces (optional)** — Install [OVNFS](https://github.com/stencil-hq/ovnfs) to add a **Workspaces** tab for disposable checkouts grouped by your Projects folders, with source-change previews, apply, fork, and guarded removal.

---

## Keyboard-First Controls

Default controls are listed below. Tern's preset and your overrides can change global shortcuts; **Settings → Global shortcuts** shows the bindings actually in effect. Tern's own preset uses `⌘N` for **New window** and `⌥⌘N` for **New note**, so Projects binds New chat to `⇧⌘N` (macOS) / `Ctrl+Alt+N` elsewhere and New chat with… to `⌥⌘M` (macOS) / `Ctrl+Alt+M` elsewhere; rebind any of these in Tern Settings → Keyboard under **Projects**.

| Action | macOS | Windows / Linux |
|---|---|---|
| **Toggle Projects sidebar** | `⇧ ⌘ B` | `Ctrl + Shift + B` |
| **Search everywhere** | `⌃ ⌥ ⌘ S` | `Ctrl + Alt + Shift + S` |
| **Cycle views** (Projects ➔ Found ➔ Search ➔ Settings) | `Tab` / `Shift + Tab` | `Tab` / `Shift + Tab` |
| **Quick Search** from Projects or Settings | `/` | `/` |
| **New chat** (place picker, works with sidebar hidden) | `⇧ ⌘ N` | `Ctrl + Alt + N` |
| **New chat with…** (choose harness) | `⌥ ⌘ M` | `Ctrl + Alt + M` |
| **Open chats…** (quick switcher) | `⌥ ⌘ O` | `Ctrl + Alt + O` |
| **Next / previous open chat** | `⌃ ⌥ ⌘ ]` / `⌃ ⌥ ⌘ [` | `Ctrl + Alt + Shift + ]` / `Ctrl + Alt + Shift + [` |
| **Resume chat** | `Enter` | `Enter` |
| **Preview chat** (OMP, Claude Code) | `Space` | `Space` |
| **Fold / unfold project** | `←` / `→` | `←` / `→` |
| **Context menu / Actions** | `Shift + F10` | `Shift + F10` |
| **Copy resume command** | `⌃ Y` | `Ctrl + Y` |
| **Dismiss / Clear search / Close modal** | `Esc` | `Esc` |

Inside any text field, standard terminal editing shortcuts just work (`⌘A`/`Ctrl+A` select all, `⌘⌫`/`Ctrl+U` delete line prefix, `⌥⌫`/`Ctrl+⌫` delete word).

### Customize global shortcuts

In Projects Settings, scroll to **Global shortcuts** and choose **Edit in Tern**. In Tern Settings, choose **Keyboard** and search for **Projects**. Use Tern's shortcut recorder to add or remove bindings. Projects refreshes the displayed bindings while its Settings page is open, including multiple shortcuts and key sequences.

Tern currently omits some unbound plugin commands from its Keyboard page. For those, use the copy button beside the command, then **Open settings.json**. Merge the desired entries into your existing `keybinds` object, for example:

```json
{
  "keybinds": {
    "ctrl+alt+p": "plugin.tern-projects.projects",
    "ctrl+alt+shift+p": "plugin.tern-projects.search",
    "ctrl+alt+shift+o": "plugin.tern-projects.settings"
  }
}
```

These are examples, not new defaults. User bindings replace an occupied chord, so choose keys deliberately. Tern owns persistence and keymap precedence; Projects does not keep a separate shortcut configuration. See [Tern's keymap layering](https://docs.stencil.so/tern/guides/commands.html#keymap-layering).

**Panel controls** such as arrows, Tab, New chat, and Refresh remain fixed, apply only inside the panel, and are listed separately from editable global shortcuts.

---

## Supported Coding Harnesses

| Agent | Fresh Launch Command | Native Resume | Multi-Folder Support | Deletion Support |
|---|---|---|---|---|
| **OMP** | `omp --cwd <primary> [--add-dir <extra>...]` | `omp --resume <path>` | ✅ Multiple `--add-dir` | Transcript, artifacts, and session-attributed prompt history |
| **Claude Code** | `claude [--add-dir <extra>...]` | `claude --resume <id>` | ✅ Multiple `--add-dir` | Exact session history filtering |
| **Codex** | `codex --cd <primary> [--add-dir <extra>...]` | `codex resume <id>` | ✅ Multiple `--add-dir` | `codex delete <uuid> --force` |
| **Pi** | `pi` | `pi --session <path>` | Single root | Exact file unlinking |
| **OpenCode** | `opencode <primary>` | `opencode --session <id>` | Single root | `opencode session delete <id>` |
| **Cursor** | `cursor-agent` / native CLI | Resumes in directory | Directory | Clean database record pruning |
| **Antigravity CLI** | `agy [--add-dir <extra>...]` | `agy --conversation <id>` | Repeated `--add-dir` when supported | Read-only |

Antigravity CLI history comes from `~/.gemini/antigravity-cli/conversation_summaries.db`. Projects indexes top-level conversations with a local CLI session file and searches the user and assistant text available in the local search index. Conversations without indexed text use their title and preview. The IDE store is separate.

OMP keeps one history entry per distinct prompt and associates it with the most recent session that used it. Deleting a chat removes entries currently attributed to that session; entries attributed to another session or with no recorded session are retained.

Permanent deletion refuses unknown history schemas or triggers, ambiguous source identities, busy stores, and stale confirmations. History cleanup is checked under a write transaction before transcripts are removed; unrelated chats, unattributed prompt history, and project files are retained. Filesystem removal and SQLite commit are not crash-atomic: a process crash or later filesystem/commit failure can leave partial cleanup. Such failures are reported, and the plugin does not automatically retry.

Remote chats are never deleted from the local sidebar: **Delete permanently…** is refused for remote UIDs; use **Forget** on the host to remove only the local mirror and index rows.

---

## Workspaces (optional)

Install [OVNFS](https://github.com/stencil-hq/ovnfs) to add a **Workspaces** tab for disposable checkouts, grouped by your Projects folders. The tab is hidden when OVNFS is not installed; after installing it, press **Refresh** (`Ctrl+R`) without reopening the panel. Discovery checks `PATH`, `~/.local/bin`, and Windows `%LOCALAPPDATA%\Programs\ovnfs`.

Create or fork workspaces, inspect source changes and unreturned commits, preview applying changes, save commits as a new branch, and remove checkouts. Unassigned workspaces offer **Add as project**. Git subfolder projects explicitly capture the whole repository. **New chat** uses your default harness or the same harness picker as Projects, starting in the checkout.

OVNFS is never started automatically: a stopped daemon offers **Start**, and errors show their reason. Workspaces polls only while its view is visible; agent status comes from Tern's native agent model, not a specific harness. Applying or removing is blocked while agents are working or waiting for input; removal also requires closing live agent panes. Preview and removal confirmations are revalidated, and operations are never replayed after a plugin reload. Removal also deletes ignored, cached, and oversized files that are not counted as source changes.

After one initial visibility check, the window agent bridge is queried only while Workspaces is visible. If window agent data is unavailable, the checkout list still loads after a short wait and shows an agent-status notice; apply and removal still require a fresh Tern agent check.

The workspace UI has been verified on **Linux only**. macOS and Windows have not been tested interactively.

---

## How It Works

- **Read-only indexing**: indexing and search never alter project files or original transcripts. Only explicitly confirmed permanent chat deletion removes verified harness-owned data.
- **Fast SQLite FTS**: Full-text indexing runs in a separate local SQLite database (`index.sqlite`), refreshing in the background every two minutes.
- **Durable Library**: Your custom projects, icons, pins, and preferences are stored in an independent `library.sqlite` so reindexing the cache never wipes your setup.
- **Local-first remote mirrors**: remote history is mirrored only for harness history folders, over non-interactive SSH with `rsync`, and is never required to open the sidebar. Remote chats resume through `ssh -t` in a local Tern tab.

---

## Contributing

Contributions are welcome! AI-assisted bug-fix PRs require an issue; enhancement PRs do not. See [CONTRIBUTING.md](CONTRIBUTING.md) for setup and submission details, and [docs/invariants.md](docs/invariants.md) for the project's core safety and behavior contracts.

---

## Contributors

Thanks to everyone who has contributed to tern-projects.

<p>
<a href="https://github.com/flosrn"><img src="docs/contributors/flosrn.png" width="48" height="48" alt="@flosrn" title="@flosrn"></a>
<a href="https://github.com/lumiarna"><img src="docs/contributors/lumiarna.png" width="48" height="48" alt="@lumiarna" title="@lumiarna"></a>
<a href="https://github.com/Zestful-ss"><img src="docs/contributors/Zestful-ss.png" width="48" height="48" alt="@Zestful-ss" title="@Zestful-ss"></a>
<a href="https://github.com/panosAthDBX"><img src="docs/contributors/panosAthDBX.png" width="48" height="48" alt="@panosAthDBX" title="@panosAthDBX"></a>
<a href="https://github.com/mtardal"><img src="docs/contributors/mtardal.png" width="48" height="48" alt="@mtardal" title="@mtardal"></a>
<a href="https://github.com/122yjs"><img src="docs/contributors/122yjs.png" width="48" height="48" alt="@122yjs" title="@122yjs"></a>
<a href="https://github.com/chrisro320"><img src="docs/contributors/chrisro320.png" width="48" height="48" alt="@chrisro320" title="@chrisro320"></a>
<a href="https://github.com/theLastOfCats"><img src="docs/contributors/theLastOfCats.png" width="48" height="48" alt="@theLastOfCats" title="@theLastOfCats"></a>
<a href="https://github.com/NikolaiUgelvik"><img src="docs/contributors/NikolaiUgelvik.png" width="48" height="48" alt="@NikolaiUgelvik" title="@NikolaiUgelvik"></a>
<a href="https://github.com/zeroxsama"><img src="docs/contributors/zeroxsama.png" width="48" height="48" alt="@zeroxsama" title="@zeroxsama"></a>
<a href="https://github.com/TodoSomeThingM"><img src="docs/contributors/TodoSomeThingM.png" width="48" height="48" alt="@TodoSomeThingM" title="@TodoSomeThingM"></a>
<a href="https://github.com/TurabiOzturk"><img src="docs/contributors/TurabiOzturk.png" width="48" height="48" alt="@TurabiOzturk" title="@TurabiOzturk"></a>
<a href="https://github.com/ChiThang-50Cent"><img src="docs/contributors/ChiThang-50Cent.png" width="48" height="48" alt="@ChiThang-50Cent" title="@ChiThang-50Cent"></a>
<a href="https://github.com/ltx15382710886-png"><img src="docs/contributors/ltx15382710886-png.png" width="48" height="48" alt="@ltx15382710886-png" title="@ltx15382710886-png"></a>
<a href="https://github.com/ElderOrb"><img src="docs/contributors/ElderOrb.png" width="48" height="48" alt="@ElderOrb" title="@ElderOrb"></a>
<a href="https://github.com/Anarki247"><img src="docs/contributors/Anarki247.png" width="48" height="48" alt="@Anarki247" title="@Anarki247"></a>
<a href="https://github.com/lucasmen9527"><img src="docs/contributors/lucasmen9527.png" width="48" height="48" alt="@lucasmen9527" title="@lucasmen9527"></a>
<a href="https://github.com/DanielAltamirano"><img src="docs/contributors/DanielAltamirano.png" width="48" height="48" alt="@DanielAltamirano" title="@DanielAltamirano"></a>
</p>

---

## Changelog

See [CHANGELOG.md](CHANGELOG.md) for release notes.

---

## License

[MIT](LICENSE) © 2026 thegeneralist01
