# Parallax

One Mac, several Claude and Codex accounts. Parallax shows how much of each account's limits you've used, opens a separate copy of an app for every account, and keeps your chats with you when you switch accounts.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/chats-dark.png">
  <img alt="The Chats page: Claude Code chats from every account, and where each one can be continued" src="docs/images/chats-light.png">
</picture>

## What it does

### Usage at a glance

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/usage-dark.png">
  <img alt="The Usage page: session and weekly limits for several Claude and Codex accounts" src="docs/images/usage-light.png">
</picture>

- Session and weekly limits for every Claude and Codex account, side by side.
- Shows when a Codex account has a limit reset available.
- Each account has its own private command-line login, separate from your app spaces. Removing an account signs it out on this Mac and moves its login folder to the Trash, unless a space uses that folder.
- Refreshes every 15 minutes, and every 5 minutes while the Usage page is open. Signed-out accounts are re-checked hourly, and an account is only marked signed out after the answer is confirmed.
- Uses the highest version of `claude` and `codex` it can find, and shows which one.

### A space for every account

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/spaces-dark.png">
  <img alt="A Claude app page with three spaces, one of them running" src="docs/images/spaces-light.png">
</picture>

A space is a separate copy of an app with its own sign-in and data. Open as many as you like at the same time.

| App | How each space is kept separate |
|---|---|
| Claude | `--user-data-dir` and `CLAUDE_CONFIG_DIR` |
| Codex (the ChatGPT app) | `--user-data-dir`, `CODEX_HOME` and `CODEX_ELECTRON_USER_DATA_PATH` |
| Chrome-family browsers and Electron apps | `--user-data-dir`. A few Electron apps choose their own folder and ignore this, so check that a new space asks you to sign in. |
| VS Code-family editors | `--user-data-dir` and `--extensions-dir` |
| Firefox | `-profile` and `-no-remote` |
| Anything else | Not isolated; opens the app as usual |

- A running space shows a green dot with **Show** and **Quit**. Parallax never starts the same space twice.
- **Edit Space** adds launch arguments or environment variables (`KEY=VALUE`, or `unset KEY`). A matching pair of quotes around a value is removed. Folder settings are checked before launch.
- When you delete a space you can keep its data folder. **Add Existing Folder…** in App Settings adds it back as a space.
- Codex works differently by default; see below.

### Your chats come with you

**Claude.** Opening a Claude space brings in the Claude Code chats and new messages from your other Claude spaces, so you can pick up where you left off in another account.

- **Carried over:** messages, including those from before you cleared or rewound a chat, the newest name you gave it, per-chat settings such as model, effort and memory turned off, sub-chats nested under their parent chat, forked chats, subagent conversations, saved tool outputs, the file checkpoints that rewinding restores, and chat approvals you already accepted.
- **Kept per account:** sign-ins, regular claude.ai chats and artifacts, account policies, workspace trust, and tool grants. A new copy starts with the chat's settings; after that, each space keeps its own. For a chat in the same project, each space keeps its own permission mode and worktree.
- **The normal Claude app:** the Claude you open without Parallax, such as from the Dock, only takes part once you turn on **Include the normal Claude app** on the Claude page. Then your chats are there too, however you open it, and its own chats come with you to your spaces. Parallax brings it up to date while it's closed: when you quit any Claude, every 5 minutes, and when Parallax starts. What's new while it's open shows up after you quit it and open it again. Parallax has to be running for this, so with this on, it keeps running when you close its window. Click its Dock icon to get the window back. To have it running after a restart too, add Parallax to your Login Items in System Settings.
- **Continue a specific chat:** pick it on the Chats page and choose **Continue Here** next to the space you want. That also brings it back to a space where it was deleted.
- **Signed out:** a space whose sign-in ended still gets your chats when you open it. Sign back in with the same account and they're there.
- **Deleted chats:** delete a chat in one space and it's deleted in your other spaces too, the next time each one opens through Parallax. A chat that was used again after you deleted it is kept.
- **Sidebar order:** every chat keeps the newest time Claude's sidebar sorts by (its last turn, or its last activity before Claude recorded turns), so the list is in the same order in every space.
- **Sidebar groups:** Claude keeps each account's groups, sections, pins and folder order itself, so make a group once in each space, with the same name. When you open a space, a chat that has no group there joins the group with the same name it's in, in the space you used most recently that has the chat. If only groups changed and the space is already open, Parallax doesn't close it for that; they come along the next time. Taking a chat out of a group, or moving it to another group, stays in the space where you did it, and Parallax doesn't put it back.
- **After deleting or archiving:** Parallax tells you how many chats it deleted or archived to match your other spaces.
- **Getting a chat back:** choose **Backups** on the Chats page to see the chats Parallax deleted or replaced in the last 14 days, pick one, and choose **Restore Here** next to the space you want. It then stays in that space, but doesn't return by itself to the spaces where you deleted it.
- **Archived chats:** archiving works the same way: archive a chat in one space and it's archived in your other spaces the next time each one opens through Parallax, unless it was used again after you archived it. Unarchiving stays in the space where you did it.

**Codex.** Codex can switch accounts inside the app, so Parallax keeps one chat history for all Codex accounts. This is on by default for a newly added Codex app. Codex opens with all your chats in `~/.codex`; when an account runs out, switch accounts inside Codex and keep going in the same chat. Turn **One chat history for all Codex accounts** off on the Codex app page to give each account its own Codex window instead; chats then stay with the account that started them.

### Fast, careful carry-over

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/sync-dark.png">
  <img alt="Chats being carried over, with progress and a Stop button" src="docs/images/sync-light.png">
</picture>

- When you open a Claude space, Parallax first checks the other spaces without changing anything, which is safe while Claude runs.
  - Nothing new: the space opens, or comes to the front, right away.
  - New messages elsewhere: Parallax copies only the chats that changed, then opens the space.
  - The space is already open: Parallax makes sure there is something to bring in, then asks before closing it to update.
  - The space has no Code chats of its own yet: Parallax tells you to open the Code tab there once, because Claude creates the folder for them.
- Only Claude in the space you open, and any Claude using that space's folders, is closed. Your other accounts keep running.
- The normal Claude app's folders, `~/Library/Application Support/Claude` and `~/.claude`, are never written to unless you include that app. Even then, Parallax only carries, archives and deletes chats there. It never cleans up its caches or moves its data to the Trash, and it stops as soon as you open that Claude.
- Claude Code in the terminal uses `~/.claude` too, so once you include the normal Claude app, `claude --resume` also lists chats from your other spaces. A chat that's open in a terminal is left alone until you exit it there.
- Copying shows progress and can be stopped. It stops between chats, so a chat is never left half-copied.
- Anything that would be replaced or deleted is backed up first. Parallax only deletes or archives a chat you deleted or archived in another space.
- A chat that can't be carried over raises an alert once, also after a restart. It stays listed under **Last carry-over** on the Claude page until it's solved.
- A chat continued separately in two accounts is reported and left alone. **Continue Here** then lists each version, with when it was last used and how many messages only it has, and goes on with the one you choose. A version that gets replaced stays under **Backups** for 14 days.
- The first open of each Claude space checks every chat once, which can take a few minutes with a very large history. After that, Parallax only reads chats that changed in another space. If you reopen the space you used last, that's usually none. The full check comes back once after an update that changes how Parallax compares chats.
- When a chat has gone on, Parallax only writes its new messages to disk. What the copies have in common is stored once.

## Install

You need macOS 14 or later and Xcode 16 or later (Swift 6) to build. Usage tracking needs the `claude` and/or `codex` command-line tools, installed with Homebrew, npm, or the native installer.

```bash
git clone https://github.com/38st/Parallax.git
cd Parallax
./script/build_app.sh --install
```

`./script/build_app.sh` alone builds `dist/Parallax.app` without installing it. `--install` moves the app into `/Applications`, so only one copy remains. Quit Parallax before installing a new version.

### First steps

1. Click **+** in the sidebar and choose an app, for example Claude or ChatGPT.
2. Click **New Space** for each account, open it, and sign in inside the app.
3. For Claude, open the Code tab once in each new space, then open the space again through Parallax to bring in your chats.
4. If you also open Claude without Parallax, turn on **Include the normal Claude app** on the Claude page.
5. Click **Track Usage** next to a space (Claude spaces know which account they're signed in to) and sign in to that account once more, or add accounts on the Usage page.

## Where Parallax keeps things

Everything lives in `~/Library/Application Support/Parallax/`:

| Item | What it is |
|---|---|
| `state.json` | Your apps, spaces and usage accounts |
| `state.backup.json` | A copy of `state.json` from before the last removal |
| `state.last-good.json` | The last successfully loaded state |
| `state.damaged-<timestamp>.json` | The damaged state kept when a saved copy is restored |
| `Profiles/` | Each space's data folder, including its sign-in |
| `AccountSessions/` | Private command-line logins used only to read usage |
| `ChatBackups/` | Chats from before Parallax updated, replaced, deleted or archived them, and each space's Claude settings file from before Parallax filed chats under its groups. **Backups** on the Chats page restores deleted and replaced ones. Deleted after 14 days |
| `ChatSyncCache.json` | Which chats are already up to date; safe to delete |

When Parallax starts, and every 6 hours while it's open, it also deletes caches that Claude spaces have stopped using: iOS simulator builds (`UserData/simulator-builds`) after 14 days, and the Claude VM image (`UserData/vm_bundles`, about 11 GB, which Claude downloads again the next time the space needs it) after 3 days. Spaces that are open are skipped, and so is the normal Claude app.

The same cleanup stores files that are identical in several spaces only once: carried chats, their staged copies, and the Claude Code builds each space downloads. In a closed space, such a file is replaced with an APFS clone of the other space's copy, which shares its disk blocks until one of them changes. Finder and the Storage page still count every clone in full.

The **Storage** page shows how much each space uses (VM image, chats, build caches, other), lets you remove a space's VM image right away, and has **Clean Up Now** to run the cleanup without waiting.

## Troubleshooting

- **"Restore saved spaces?"** `state.json` is damaged. **Restore** brings back the newest usable copy of it and keeps the damaged file next to it.
- **"This account's command-line login has ended."** The provider's login expired. Click **Sign In** on that account.
- **"Claude is also open without a space."** Claude reopened on its own, usually after updating itself or after a restart, so it shows Claude's default account. Quit it and open your space from Parallax. To have your chats there too, turn on **Include the normal Claude app** on the Claude page.
- **Nothing happens after Google sign-in in a Claude space.** The sign-in link went to another Claude window. Open the space from Parallax and choose **Quit Other Claude Windows and Open**, sign in, then open your other spaces again.
- **"Claude is still open in …"** Claude asked you to confirm quitting, or is waiting for its running Code sessions to finish. Answer it in Claude, then open the space again.
- **"This chat was continued separately in another account."** Use **Continue Here** on the Chats page to choose the version to go on with. If it replaces the space's own version, that one stays under **Backups** there for 14 days.
- **"This chat is archived in that account."** Continuing or restoring a chat doesn't unarchive it. Unarchive it in Claude in that space, then try again.
- **"Claude can't use thinking from another organization."** Claude shows this when you continue a chat in another account, and it's expected. Anthropic ties the earlier thinking of its newer models to [the account that produced it](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking#account-bound-thinking). Claude still sees every message and tool result, but the first reply takes longer and uses more tokens because it rereads the chat. Parallax leaves that thinking in the chat, so it works again when you continue the chat in the first account.
- **"Open Claude Code once in …"** That space hasn't been signed in to, or its Code tab hasn't been opened yet.
- **"… needs an absolute folder path."** Fix the space's folder settings in **Edit Space**.
- **"state.json was changed by another copy of Parallax."** Quit the other copy and reopen Parallax.

## Good to know

- Only Claude **Code** chats can move between accounts. Regular Claude chats live on Anthropic's servers under each account.
- Parallax doesn't copy Codex chats between separate Codex windows. Codex keeps its chat list in its own databases, so the shared history is the reliable way to keep Codex chats together.
- Deleted, archived, SSH and WSL chats, and routine runs, aren't carried over automatically.
- Carry-over reads Claude Desktop's own chat files, and usage reads the providers' command-line output. Neither format is a public API, so an update to Claude or a CLI can stop them working until Parallax is updated. When that happens, Parallax reports it and leaves your files alone.
- Spaces are separate data folders, not a security boundary between accounts. Copying a chat into another account copies its content, so keep work and personal accounts apart if your organization requires it, and use your accounts as the providers' terms allow.
- A locally built app is signed ad hoc. To share it with others, sign it with a Developer ID and notarize it.

## Development

```bash
swift build -c release
swift test
```

- Set `PARALLAX_SUPPORT_DIR=/some/scratch/folder` to make a development run use that folder instead of your real data.
- Tests use temporary folders and synthetic data only; they never touch your real Parallax data, `~/.claude`, `~/.codex`, or the Keychain.
- Code layout: `Sources/Parallax/Chats` (chat carry-over), `Launch` (spaces), `Providers` (usage), `Model` (state), `Views` (SwiftUI).
- See [AGENTS.md](AGENTS.md) for the project's conventions and [CONTRIBUTING.md](CONTRIBUTING.md) for how to contribute.

## Upgrading from Parallax 1.x

On first launch, Parallax 2 reads the 1.x library, usage accounts and Codex history setting, and keeps using the same space folders, so sign-ins and chats carry over. It never changes the 1.x files. The 1.x source is in the git history up to commit `569ed34`.

## License

[MIT](LICENSE)
