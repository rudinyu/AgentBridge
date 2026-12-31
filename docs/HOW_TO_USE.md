# AgentBridge: How to Use

[Traditional Chinese](HOW_TO_USE.zh-TW.md)

This guide covers setup, sign-in, project-independent discussions, creating/linking projects, switching providers and accounts, shared memory, and enabling Claude API when needed. The app and CLI share a saved user-selected workspace data folder, while private settings, account profiles, session/audit metadata, and usage/budget ledgers stay in Application Support.

### 1. Set up and launch the app

Requirements: macOS 14 or later, Swift 6, and an Xcode toolchain. For full provider readiness, install the official CLI you plan to use and sign in to its subscription account:

- Codex CLI: [official installation and sign-in guide](https://developers.openai.com/codex/cli)
- Claude Code: [official installation guide](https://code.claude.com/docs/en/quickstart)

Run these commands from the AgentBridge repository:

`Assets/AppIcon-1024.png` is the source app icon. Packaging converts it to a macOS `.icns` and bundles it in the app.

```sh
cd /path/to/AgentBridge
./.codex/ci.sh
./scripts/package-app.sh --app-name AgentBridge-0.26.0-dev.app
open build/AgentBridge-0.26.0-dev.app
```

The CI script builds the CLI and app and runs core tests. The packaging script creates an unsigned local app. These steps do not sign in to a provider, call a model, or incur Claude API charges. If you have already built this development version, open `build/AgentBridge-0.26.0-dev.app` again. To distribute it to other Macs, complete the Developer ID signing and Apple notarization steps at the end of this guide.

The first time the app opens, choose or create a folder for workspace data. AgentBridge requires this selection before it can create sessions; it does not silently choose a folder under Application Support. The app and CLI use the same saved location. The selected folder contains isolated session workspaces and shared memory:

```text
<your chosen folder>/
  workspaces/<session-id>/   # one isolated Git copy per session
  shared-memory/             # shared App/CLI conversation memory
  handoffs/<repo-key>/<commit>.md # redacted same-commit continuation history
```

Private app data remains under `~/Library/Application Support/AgentBridge`, including app settings, account-profile data, dedicated provider CLI profile folders (where those CLIs store their profile credentials), session and audit records, unsent messages, change requests and diff comments, and usage/budget ledgers. Built-in accounts continue to use the provider CLI's existing login folders. To change the selected folder in the app later, click **Change…** beside **Data root** in the **Project** panel. From the CLI, run `agentbridge workspace set /absolute/path/to/folder`; use `agentbridge workspace show` to see the saved folder. The CLI gives this setup command as an actionable error if no folder has been selected.

Changing the selected folder copies existing workspace folders, shared memory and handoff histories to the new location, then updates existing session records to use those copies. The original folders and files remain intact; new sessions use the newly selected folder. If a destination already contains different data for an existing workspace, memory or handoff file, AgentBridge stops and reports the conflict without overwriting either copy. Changing the folder does not change shared-memory identity: memory remains scoped by the canonical source repository path and the commit pinned for a session.

The setup wizard opens automatically when the app has no usable workspace folder. It walks through language and provider selection, the required data folder, optional CLI discovery or path selection, optional sign-in checking, account memory consent, and local usage settings. The workspace folder is required to continue. Missing CLI installation or unconfirmed sign-in can be skipped; the final review reports both clearly. The wizard does not install software, run a provider task, send a model request, or configure an API key. Saving account or default settings can prepare a local session. Sign-in and status checks start the official CLI only after you click those controls. Subscription login is the setup default. If you quit before finishing, the wizard resumes on the next launch. Existing installations with a usable folder are not interrupted; click **Setup Wizard** in the header to reopen it. Reopening keeps saved provider settings and existing memory consent unchanged unless you explicitly save a change.

**Check for Updates…** in the AgentBridge menu asks GitHub once for the latest release and shows whether yours is older, with the release notes as plain text and **Open Release Page**. `agentbridge version --check-updates` does the same. AgentBridge never checks by itself, and it does not download or install anything. The request carries no sign-in, no cookies and nothing about you or this Mac beyond what any web request shows, such as your network address.

### 2. Choose a language and check CLI sign-in

For Local models, use the local backend and model controls instead of CLI sign-in. Start your existing server, configure its loopback endpoint, refresh models and select a model. Context and output limits determine the conservative input budget; **Context preview** shows the exact prepared history and any refusal. If Ollama is not set up yet, **Guided Ollama setup** at the top of the Local model settings checks whether it is installed and running, opens its download page or starts the app when you click, recommends a code model for this Mac's memory and downloads it only when you click **Download model**. See [Local Models and Context](LOCAL_MODELS_AND_CONTEXT.md) for the supported scope.

Fresh installs use English. Choose **English** or **Traditional Chinese** in the setup wizard or from the app header; the selection is saved and takes effect immediately. For an explicit sign-in check, choose Codex or Claude under **Assistant**, then click **Check Sign-in and Plan** in the upper-right corner. The app displays only account and plan fields confirmed by the official CLI. If the Codex CLI does not report a plan name, AgentBridge does not guess one.

You can also check the environment and sign-in status from the CLI:

```sh
CLI=build/swiftpm/debug/agentbridge
"$CLI" doctor
"$CLI" profiles list
```

If a CLI cannot be found, enter its executable path under **CLI Executables**, or set it with `agentbridge settings binary codex|claude /absolute/path/to/cli`. The official CLI manages its own login data; AgentBridge does not copy existing credentials.

### 3. Start with a discussion, before Git

Open **Chats** and choose **New Chat**. Select a provider/account and send the first message; no repository is required. Discussion chats always use subscription login, keep their own bounded transcript, and apply account sharing consent to future context. When ready, choose **Create Git Project** or **Link Existing Project**, select exactly which completed turns to transfer (including none), inspect the destination and digest, and explicitly confirm. A new local repository starts with an empty commit; transferred context stays in AgentBridge memory. The original chat remains available. Chats and project conversations show the last 20 turns; choose **Show earlier messages** at the top for 20 more. See [Chat-first Workflow](CHAT_FIRST_WORKFLOW.md).

**Images and formatting.** Paste a screenshot with ⌘V, drag images onto the message box, or click the paperclip to attach up to four PNG, JPEG, GIF, WebP or HEIC images (HEIC and very large images are converted and scaled to at most 2,048 pixels on the longer side). Return sends and Shift-Return starts a new line; Return that confirms a Zhuyin or Pinyin candidate never sends. Images go to Codex with `--image`, to Claude as stream-json image blocks with all tools still disabled, and to Local as Ollama `images` or OpenAI-compatible `image_url` parts. A Local model must be able to read images, such as `qwen2.5vl`, `gemma3` or `llava`: when Ollama or LM Studio reports that the selected model has no vision support, the message is refused before anything is sent. Images are sent only with the message they were attached to; later turns see a note that they existed. They are stored privately with the chat and removed when the chat is removed. Replies are shown as formatted Markdown, with headings, lists, tables and code blocks that each have a **Copy** button.

### 3a. Open a read-only project conversation

1. Choose Codex or Claude under **Assistant**. Codex only offers official CLI subscription login.
2. Confirm the account under **Official CLI Accounts**. To use another account, add and sign in to it first as described below.
3. Enter the Git repository path under **Project**, or click **Choose Repository…**.
4. Under **New session access mode**, choose **Read-only** (the default is **Native interactive terminal**) and click **Create a New Session for This Project**. This creates a read-only chat session.
5. Enter a prompt on the right and click **Send**. A successfully completed turn is saved to shared memory for this repository and pinned commit. Unsent text belongs to its session and is kept on this Mac until you send it, clear it or remove the session; a failed or cancelled run keeps it.

Model and reasoning effort: above the create button, **Model** and **Reasoning effort** choose what the new Codex or Claude session runs with. The model is free text, with a few suggestions in the list button; any name the CLI accepts can be typed. Effort starts with **CLI default**, followed by the levels the CLI accepts (Codex: low, medium, high, xhigh, max, ultra; Claude: low, medium, high, xhigh, max). Leaving both empty means the CLI's own default, and AgentBridge does not guess which model that is. The choice is bound to the session like its account: it applies to read-only runs, change runs and the native terminal, cannot be changed later, and is shown as, for example, "gpt-x · high" or "CLI default" next to the session's provider and account. If the CLI rejects the model, the run fails and shows the CLI's message; AgentBridge never retries with another model. The usage terminal never sets a model, and local models keep their own model setting. Defaults for new sessions and chats are under **Assistant** > **Default model for new sessions**. New chats take the same two controls; a chat that switches to another provider goes back to the CLI default. In the CLI: `session create … --model NAME --effort LEVEL`, `chat new … --model NAME --effort LEVEL` and `settings model codex|claude [--model NAME] [--effort LEVEL]`.

Each session pins the source `HEAD` at creation and runs in its own isolated clone under `<chosen folder>/workspaces/<session-id>/`. Uncommitted and untracked files are not copied. If the source commit later changes, an existing session keeps its original snapshot. A new session uses the new source commit and a separate memory scope. AgentBridge does not merge or push workspace changes automatically; it commits and pushes only through the confirmed pull request action in section 9.

New session like this: to try another model, effort or account on the same task, right-click a session in either session list and choose **New Session Like This…**. When a Codex or Claude run fails with the CLI's error, the error alert offers **Try Another Model…**, and a failed session shows the same button next to its title. The sheet starts from the source session's model, effort and account (only accounts of the same provider are listed) and keeps its provider, repository and access mode (read-only, isolated changes or interactive terminal). Choose **Same commit** to pin the source session's commit, or **Current HEAD of the source repository** to pin what the repository has now. Approvals, verification results, changes and enabled extensions are not copied. An isolated-changes session's change plan (title, summary, steps and its shared-memory choice) is saved on the new session unapproved, so it must be reviewed and approved again; if it cannot be saved, for example because the chosen account does not allow shared memory, the new session is still created and the error says the plan was not copied. For a read-only conversation, the prompt you last sent in the source session during this App launch is placed in the new session's composer; it is never sent automatically. The source session can be one that failed, was cancelled or was removed. In the CLI: `session create --like SESSION-ID [--model NAME] [--effort LEVEL] [--latest-commit] [--profile PROFILE-ID]`; `--provider`, `--repo`, `--changes` and `--interactive` cannot be combined with `--like`, and a missing `--model` or `--effort` keeps the source's value.

Project instructions: Codex reads the repository's `AGENTS.md` itself. For Claude (read-only, change, API and native terminal sessions) and local models, AgentBridge passes the `AGENTS.md` at the root of the session's workspace, at the session's pinned commit, so all three follow the same instructions. Only the root file is used, up to 32 KiB; CLAUDE.md, parent folders and subfolders are not read. For a local model the file is shortened or left out when it does not fit the context window. Because the session pins a commit, an edit to `AGENTS.md` takes effect only after you commit it and create a new session. The activity log records whether the file was included, its size and SHA-256, or why it was skipped.

**Images and project files in requests.** The project conversation, and **What should change?** and **Run request** under **Changes**, take images the way Chats do: paste, drag or click the paperclip, up to four per request. A Local model must be able to read images. The images are sent with that request only; later turns see a note that they existed. They are not written to shared memory, handoffs, audit events or the workspace, and temporary copies made for Codex are removed after the run, also when it fails or is cancelled. Codex and Claude keep their own history of a session, as they do for its text. Images you have not sent stay with their session while the App is open: a failed run keeps them, but unlike unsent text they are not kept after you quit. When a plan is drafted from images, they are also added to **Run request** if there is room. A note beside the plan's approval says how many go along with the change run; remove any you do not want there.

Type `@` to name a file of the session's workspace. The list shows up to eight matching files: choose with the arrow keys and Return or Tab, or click one, and close it with Esc. It offers the files of the pinned commit and, in an isolated-changes session, files added there; ignored files and symbolic links are never offered. A path with spaces is written `@"docs/my notes.md"`. Codex and Claude are told which files you named and read them with their own tools. A Local model has no tools, so a conversation includes the contents of those files, marked as untrusted, and a change run adds them to the selected files, where it may change them; when a file is too large, is not UTF-8 text or does not fit, nothing is sent and the App says why. When a Local model drafts a plan it still gets paths only. Text that names no file, such as an email address or `@Observable`, stays as it is. One request can name up to 32 files.

### 4. Add accounts, sign in, and switch plans

Adding an account does not sign in again to or change the current local account:

1. Enter a display name under **Official CLI Accounts**. **Allow shared project memory after creation (on by default)** is checked by default. Clear it first if this account should not load or save project memory, then click **Add and Switch Account**.
2. Under the new account, click **Sign In to This Account in the App** and complete the provider's official sign-in flow in the embedded terminal.
3. After sign-in, click **Check Sign-in and Plan**. The app shows the account and plan information reported by the official CLI.
4. New sessions are bound to the selected account when created. To switch accounts, select the other account and create or switch to a session bound to it.

The built-in “Current local login” profile uses the existing official CLI login. Each new account has a separate CLI configuration directory and must be signed in separately. Changing the selected account does not change the account bound to an existing session; select the original account to continue that session.

CLI account commands:

```sh
CLI=build/swiftpm/debug/agentbridge
"$CLI" profiles create --provider claude --name work
"$CLI" profiles list claude
# Use the PROFILE_ID shown in the output to sign in in an interactive terminal:
"$CLI" profile-login PROFILE_ID
"$CLI" profiles select --provider claude PROFILE_ID
```

New accounts are allowed to use shared memory by default. To stop sharing for an account, clear **Allow this account to load and save shared project memory** in the app or run `agentbridge profiles memory PROFILE_ID off`. This stops that account from automatically loading or saving turns, but does not delete existing memory. Updating the app does not change existing accounts' saved preference.

### 5. Switch between Codex and Claude with shared memory

Shared memory is stored in `<chosen folder>/shared-memory/` and scoped by canonical source repository path and pinned commit. Its scope does not depend on where the isolated workspace copies are stored. Successful read-only conversations from the app or CLI are added when the account allows sharing. When you switch from Codex to Claude or back, both can use the same completed App/CLI conversations and notes if the sessions use the same source path and commit. New accounts share memory by default; sharing can be disabled per account.

Use **Shared Project Memory** to review chat turns. Memory Notes remain general shared notes. Use **Quick continue in another provider** in Project Conversations for a same-commit provider handoff. Successful read-only App and CLI turns are added automatically when the account has consented. Native Codex and Claude TUI input and output are not captured. **Clear Memory for This Commit** removes chat turns, general notes and the saved same-commit provider handoff Markdown for that canonical repository and pinned commit. Separate cross-commit handoff records and provider-owned session data are not changed.

For quota-independent quick continuation, close any active in-app provider terminal and open **Quick continue in another provider**. This switch does not call the source model or API. Choose the target provider and account. Shared memory is on for every account unless you turned it off. If it is off for the target account, the button reads **Turn on shared memory and continue** instead of **Switch and continue**: it turns shared memory on for that account and continues in one click, and if the handoff cannot be saved, the setting goes back to off. **Optional handoff details** lets you enter Done, Next step and the suggested next prompt. You can leave them blank; AgentBridge then creates conservative fallback text locally, asking the next assistant to inspect shared memory, repository files, the target session's worktree and Git state, avoid repeating completed work, and ask you if the original intent is unclear. No model is called to write the fallback. The target provider uses its own session workspace; switching does not copy uncommitted files from the source workspace. If work depends on such files, the next assistant is instructed to ask you for a diff or manual transfer before proceeding. The app saves a redacted Markdown handoff under `<chosen folder>/handoffs/<repository-key>/<pinned-commit>.md`, preserving earlier entries and existing memory notes separately. It records source/target provider and account, repository and commit context, then saves the target as the default provider and selects or creates its same-commit session with the access mode of the conversation you continue: read-only stays read-only, isolated changes stay isolated changes, and an interactive terminal stays one. In API mode the target is read-only, and for a local model an interactive terminal becomes read-only. An isolated-changes session created this way starts from the pinned commit, without the source's plan, approval or files. **New session access mode** does not matter here and is used only by a new session or a provider switch in the sidebar. The suggested prompt fills the message of a read-only target, or the **Run request** of an isolated-changes target, only when it is blank; review and edit it before sending. Nothing is sent automatically. When reopening a same-repository, same-commit conversation, the saved history is available to reveal in Finder and copy, but it does not fill the composer. **Copy saved suggested next prompt** copies the redacted prompt from the latest saved entry. **Copy complete handoff for terminal** copies that latest entry (bounded to 16 KiB), including Done, Next step, suggested prompt and source/target provider/account/repository/commit context, for manual paste and review. Managed AgentBridge App and CLI chats load the latest persisted entry as untrusted historical context only when the session's bound account allows shared memory. Native Codex and Claude TUI do not receive automatic handoff injection and their input/output are not captured; use the copy action for manual paste when needed. If saving succeeds but switching fails, the Markdown file remains available for this repository and commit.

### 6. Use the native interactive terminal

To use the native interactive Codex or Claude interface:

1. Make sure subscription login is selected. Claude API mode does not support the interactive terminal.
2. Keep **New session access mode** at **Native interactive terminal (default)** and click **Create a New Session for This Project**.
3. Click **Open Embedded Terminal** and enter prompts and control the next steps in the provider TUI. Commands such as `/status` are handled by the official CLI. Use **Open in Window** to resize the live terminal in its own window, or **Return to Conversation** to move that same session back. When you quit the CLI normally (for example with `/quit` or `/exit`), the panel stays open as a shell in the same isolated workspace, with the CLI's last screen above it, so you can run `git` or tests there; type `exit` to close it. If the CLI fails or you cancel it, the panel ends as before and keeps the error on screen. In **Project Conversations**, hide the sidebar to give the working area more room.

This differs from the read-only chat on the right. Codex interactive sessions keep the read-only sandbox. Claude uses its native Manual permission flow; a user-approved action may change the isolated clone, read files outside the workspace, or access the network. Terminal transcripts stay in the current screen and are not written to AgentBridge memory or audit logs.

The upper-right **Local Terminal** action opens a shell at the repository clone (its title reads **Local Terminal · isolated copy of** the repository name, because it is not the source repository), but it runs with the current macOS user's permissions and may access files outside the clone or use the network. The Git clone is not an operating-system sandbox.

### 7. Usage dashboard and local run limits

The Usage panel is scoped to the selected provider and account profile. In subscription mode it charts AgentBridge-recorded managed run attempts for rolling 5-hour, 24-hour, and 7-day windows. These are local estimates, not provider quota or account-wide use; provider limits and sharing rules vary, and activity in other provider apps is not included. Interactive TUI turns are not recorded.

AgentBridge cannot obtain official subscription quota percentages from a supported machine-readable source. To check them, open the provider's official interactive CLI and use the fixed **Send /usage** action: Codex CLI shows daily, weekly, and cumulative activity; Claude CLI shows session cost, plan usage limits, and activity statistics. After that explicit action, AgentBridge copies a bounded amount of visible screen text into memory and best-effort parses recognized fields into the unified card. Unknown fields show **Not provided**. The visible official TUI remains the source of truth; this screen-text parser is not a stable quota API. AgentBridge does not read other terminal output or access private provider endpoints.

Optional local run-count caps can be set for subscription runs over 5 hours, 24 hours, 7 days, and the current AgentBridge work session. Claude API has separate optional UTC-day and work-session USD caps, 24-hour and work-session run-count caps, and a switch that blocks future API runs for the selected account. The per-run USD budget, daily/session USD caps, monthly USD ledger, and run-count caps are distinct controls. A call reserves twice its per-run amount against configured USD caps before launch; the App and CLI show that amount before the call. A session can make several paid calls, and the work-session USD cap counts all of them. Only one paid call may remain unresolved across the app and CLI.

If a completed or interrupted API call has no confirmed cost, the account remains blocked. To recover it, compare the specific Claude API session with the Anthropic bill, then select that bound account and session in the App's manual settlement panel, enter the bill's actual USD amount, and confirm. The CLI also supports `agentbridge budget reconcile SESSION-ID --profile PROFILE-ID --actual-usd USD --confirm`. If the bill does not show the charge yet, use **Use reserved amount** in the App or `--settle-at-reserved` in place of `--actual-usd USD` to settle conservatively at the full reservation and resume API runs. That settlement cannot be changed afterwards, so the local ledger may overstate the call. Settlement does not contact the provider and records a secret-free audit event. Settlement first acquires the session's run lock: an active process is rejected, while a stale `running` status left by an interruption is marked failed and can then be settled. Settlement is safe to retry with the same amount. Never enter zero unless the provider bill confirms zero. A conflicting prior settlement is rejected. Historical unresolved entries that cannot be attributed to an account remain blocked rather than being assigned to the wrong profile.

Thresholds at 50%, 75%, 90%, and 100% appear in the app and are persisted per account and alert period; 100% indicates a configured local cap is reached and new managed runs are blocked. Changes to local limits and notification settings, plus threshold crossings, are kept in a bounded local audit history. macOS notifications are optional and require notification permission. The local windows are not the provider's quota windows.

Limits belong to one account. If the selected account's limits cannot be read, the panel and Setup say so, show none, and turn the fields and saving off until they can be read again; the same goes for a Claude account's API budget. An alert or the notification switch never saves limits you typed but did not save. If an audit file of the account is there but cannot be read, a run is refused when a run or token limit needs that file, because its usage cannot be counted; Local model runs always have such limits.

Separately, **Notify when work finishes** in the same area sends a macOS notification when a change run, a verification or an autonomous workflow that the App started ends while AgentBridge is in the background. It is off by default, applies to the whole App rather than one account, and asks for notification permission when turned on; if permission is refused, it stays off. Nothing is sent while the AgentBridge window is in front, when you cancel a change run or verification yourself, or for work started from the CLI. Because notifications can show on the lock screen, they say only what happened, the repository folder name and the provider, never prompts, output, paths or errors. Clicking one brings AgentBridge forward and opens that session or workflow run, if it still exists.

**When a subscription limit is used up.** If a Codex or Claude run fails because the account reached its subscription usage limit, a notice above the message box (or the change panel) names the account, repeats what the CLI said and shows when the limit resets, or that the reset time was not reported. It appears in the session or chat that ran; if you are looking at another one, an alert names it. From there you can:

- choose **Continue in another provider…**, which opens **Quick continue in another provider** in the same session. Nothing switches until you choose **Switch and continue** (or **Turn on shared memory and continue**) there. In a chat, choose another provider or account at the top of the chat instead.
- choose **Remind me when it resets** for a macOS notification at that time. It needs notification permission but not **Notify when work finishes**, and it also shows while AgentBridge is in front. Each account has at most one reminder. It survives quitting the App, says only that the provider's limit should have reset and in which repository folder, and is cancelled by **Cancel reminder**, by a successful run from the App in the session or chat it was set from, or by removing that session or chat. A success elsewhere on the same account does not cancel it, as a limit can belong to one model.
- choose **Continue automatically at …** to have the same request sent once more, about a minute after the reset. It is offered only when the reset time is known and still ahead, for a project conversation message, a plan draft or a chat turn of a subscription account. See below.
- choose **Dismiss** to hide the notice. A reminder you set, or a request you asked to continue, stays.

**Continuing automatically.** Your click approves that one request and nothing else; there is no setting that turns it on for good. The time and **Cancel sending** stay visible in the session or chat. When it is due, AgentBridge checks everything again and sends the same text and images to the same account and model as an ordinary run. Text you typed since stays in the message box. If the limit is hit again, the notice returns and needs a new click. Requests waiting for the same account are sent one after another, and the rest are cancelled if the first hits the limit again.

It is cancelled, and says why, when something else was sent, run or changed in the session or chat, when it is busy or was removed, when its workspace folder is gone, when the provider, account or model is no longer the same, when API mode is on, when a terminal is open or an autonomous workflow is active, or when three tasks are already running. It works only while that AgentBridge window stays open: quitting or closing it cancels the request, which is never written to disk. A sleeping Mac is not woken; the request is sent about 20 seconds after it wakes. The Activity timeline records that it was scheduled, sent or cancelled, without its text.

Runs of approved changes are not offered. A change run uses its approval up as soon as it starts, and it may have edited files before it stopped, so review the changes, approve the plan again and run it yourself.

AgentBridge never switches by itself, and sends nothing again unless you asked for it this way. Notices are kept in memory only, so they are gone after a restart. Autonomous workflows report the limit in their own result, without this notice.

### 8. Optional Claude API and budget controls

Subscription login is the default and does not need an API key. Claude API mode appears only when Claude is selected. Every API run requires an API key, a per-run USD budget, and a checked payment confirmation. Cancelling a run cannot reverse charges already accrued. Codex has no API mode. The app does not save the API key; switching providers or modes clears the current authorization fields. API mode is for read-only chat, not the native interactive terminal.

The built-in Claude profile retains the existing US$140-per-UTC-month local ledger, shared by the app and CLI. Its older entries do not identify an account, so historical spend cannot be split reliably among accounts. Each new Claude profile has a separate ledger and must have a local monthly USD cap configured in the app before API runs are allowed; after the ledger is created, its monthly cap is fixed so changing it cannot reset existing spend. Before each call, the ledger reserves twice the requested per-run budget to account for concurrent calls and unknown cost; a call is rejected when that reservation exceeds the available balance. Claude CLI's `--max-budget-usd` uses cost estimates and does not guarantee that the actual charge stays below the entered amount. Local ledgers do not count Anthropic usage outside AgentBridge and do not replace the Anthropic bill or provider-side spending limits.

For CLI API use, make `ANTHROPIC_API_KEY` available to the CLI process through a secure method; do not put the key in command-line arguments, documentation, or version-controlled files. Then explicitly change modes, create a Claude session, and supply a budget and confirmation flag for every call:

```sh
CLI=build/swiftpm/debug/agentbridge
"$CLI" settings usage api
"$CLI" session create --provider claude --repo "$HOME/Projects/example"
# Set this to the session ID printed by the previous command:
SESSION_ID="paste-session-id-here"
printf '%s' 'Summarize the repository architecture.' | \
  "$CLI" run "$SESSION_ID" --api-budget 1.00 \
  --confirm-api-spend --api-key-env ANTHROPIC_API_KEY
"$CLI" budget
```

To return to subscription login, run `"$CLI" settings usage subscription`, then create or switch back to a subscription session. API mode cannot resume a subscription session that already has a provider session. The ledger only counts AgentBridge API calls; the provider's actual charges and Anthropic Console limits are authoritative.

#### Finding sessions

Both session lists have a search field and filters above them. The search matches, ignoring case, the source repository's folder name, the model and reasoning effort, the start of the pinned commit, and the title of the session's change plan. **Provider**, **Status** and **Access mode** narrow the list further; a session must match everything you set. **Clear filter** shows every session again. The two lists share one filter, and it is not saved: every launch starts unfiltered.

From the CLI, `"$CLI" sessions` lists every session, and `--provider codex|claude|local`, `--status created|running|completed|failed|cancelled`, `--mode read-only|changes|interactive` and `--repo PATH` show only those that match all the options given. `--repo` compares the source repository path after resolving symbolic links.

#### Removing a session

To remove a session you no longer need, right-click it in either session list and choose **Remove Session…**. AgentBridge first checks the session's isolated workspace and shows what removal would delete: files that differ from what the source repository has; ignored files and folders, such as `.env` files, which Git does not keep; and branches, tags, notes or stash entries whose commits exist only in the workspace. If it cannot complete that check, it says so instead of calling the workspace clean. Removal deletes the workspace and the session's unsent messages, change request and diff comments, and cannot be undone; the session's audit events and usage records are kept, so usage statistics still count its runs. A running session, one with a terminal open in its workspace, or a Claude session with an unreconciled API call cannot be removed. If the workspace changes after you review it, nothing is deleted and you are asked to review it again.

To remove several sessions at once, click **Select** above either list, tick the sessions, or click **Select all shown** to take every session the filter shows, then click **Remove N sessions…**. AgentBridge checks each selected session in turn and shows one confirmation in three groups: sessions that are safe to remove, sessions that may lose work, each with the files and references that would be lost, and sessions that cannot be removed now, with the reason; those are left in place. Confirming removes the others one at a time, each against its own check, and keeps going if one fails; afterwards it reports how many were removed and why any were not. Only selected sessions the filter still shows are removed. Bulk removal is unavailable while an autonomous workflow or another removal is running. The CLI removes one session at a time.

From the CLI, `"$CLI" session remove SESSION-ID` shows the same check without removing anything, and `"$CLI" session remove SESSION-ID --confirm` checks again and removes the session. If the check finds work that would be lost, or could not finish, `--confirm` alone removes nothing; add `--discard-unsaved-work` to delete it.

#### Removing a chat

To remove a chat, right-click it in the Chats list and choose **Remove Chat…**, then confirm. This deletes the chat and its transcript and cannot be undone. Project sessions made from the chat are kept, with the turns already copied into their shared memory. A running chat cannot be removed. From the CLI, `"$CLI" chat remove CHAT-ID` shows what removal deletes, and `"$CLI" chat remove CHAT-ID --confirm` removes it.

### 9. Safe changes, activity, memory handoff, and extensions

Local is an exception to the subscription-mode rule described below: Local sessions may use **Isolated changes** in either subscription or Claude API usage mode. Local does not provide a native interactive Terminal.

The native interactive terminal is the default access mode. For an isolated change, choose **Isolated changes** under **New session access mode** and create a new session while subscription mode is selected. It uses a fresh workspace based on the source repository's committed `HEAD`; uncommitted source files are not copied. Native interactive TUI mode is separate.

In **Changes**, write a title, summary, and steps for the plan, then save and review it. To start from a draft, describe the change in **What should change?** and click **Draft plan**: AgentBridge sends one real read-only request to the session's provider, which may read the workspace but not edit it, and fills the title, summary and steps with its answer. If those fields already have text, it asks before replacing them. You can cancel while it drafts. If you switch to another session meanwhile, the draft waits and is offered when you return. The draft is not saved, approved or run, and it never turns on shared memory; edit it, then save it as usual. Each session has its own **What should change?** text, which is kept on this Mac until you clear it or remove the session. The request counts as a run like any other. From the CLI, `changes draft SESSION-ID < request.txt` prints a draft (`--json` for JSON) without saving it; pass the text you keep to `changes plan`. The change run sees no shared memory unless you select **Include shared memory in the change run** (or pass `--with-memory` to `changes plan`); approval then covers the memory as it is, so approve again if it changes. Edit the plan until it matches the work you want. Click **Approve reviewed plan** before **Run approved changes** becomes available. The provider writes only in the isolated session workspace. Codex change runs use headless `codex exec`: AgentBridge does not enable automatic approval, and no runtime approval prompt is available. A command that needs permissions outside the configured sandbox fails closed; keep the work within the approved plan and workspace. The CLI offers the same sequence: Add `--image PATH` to `run`, `changes draft` or `changes run`, once per image, to attach images; `@path` in the text names project files as in the App.

```sh
CLI=build/swiftpm/debug/agentbridge
"$CLI" session create --provider codex --repo "$HOME/Projects/example" --changes
# Copy the session ID printed above.
SESSION_ID="paste-session-id-here"
# Optional: ask the model for a draft. It prints a plan and saves nothing.
printf '%s' 'Handle the new record shape in the parser.' | "$CLI" changes draft "$SESSION_ID"
"$CLI" changes plan "$SESSION_ID" --title "Update parser" \
  --summary "Handle the new record shape." --step "Update decoding" --step "Adjust focused coverage"
# Copy PLAN_ID and REVIEW_DIGEST from the output. Approval prints the plan and
# waits for the complete `APPROVE REVIEW_DIGEST` phrase on stdin.
printf '%s\n' 'APPROVE REVIEW_DIGEST' | "$CLI" changes approve "$SESSION_ID" PLAN_ID REVIEW_DIGEST
printf '%s' 'Implement the approved plan.' | \
  "$CLI" changes run "$SESSION_ID" PLAN_ID REVIEW_DIGEST
```

Review **Changes** for the complete file list and diff. Restore a selected file when rejecting its change, restore all to the base snapshot, or export the patch. **Restore all** asks first and tells how many files it discards; AgentBridge cannot bring them back unless you exported the patch, and the source repository is not changed. A long diff opens with only the first files expanded, up to 20 files or 4,000 lines: choose **Show diff** beside a file, or **Show more diffs** for the next ones. The number of files still collapsed is shown above the list and beside **Accept this verified diff**, and accepting or applying includes them. A file whose diff is over 1 MiB is not shown, and non-UTF-8 text is shown with replacement characters; both stay complete in the patch, so export it to review them. Accept and apply then need a separate confirmation for that exact diff: a checkbox in the App, or `--confirm-partial DIFF-DIGEST` in the CLI, with the digest printed by `changes diff`.

**Start from a GitHub issue.** Choose **Import GitHub Issue…** below **What should change?** and enter an issue number of the session's repository, or the address of an issue on a GitHub host your `gh` is signed in to. **Read Issue** reads it once; turn on **Include comments** first to add the newest comments that fit. Check the title and text, edit them, and choose **Add to Change Request** to put them after your own text. A warning shows when the issue belongs to another repository. The text was written by other people: it is quoted as data for the model, secrets of known forms are redacted, control characters are removed, and a backslash before each `@name` keeps it from naming a project file. Long text is cut, and the whole request can be up to 8,000 bytes. Adding sends nothing and approves nothing. Pull request numbers are refused. When you later open a pull request, its sheet offers to add **Refs #N** to the description, which you can edit; AgentBridge never writes "Fixes" or another word that closes the issue. Which issues were added is kept with the session's unsent text, not their contents.

To ask for changes to particular lines, select text over them in the file's diff, or click a line number and Shift-click another, then choose **Comment on selected lines** (also in the context menu, and Control-Command-C in the diff). One comment covers lines of one block of changes, up to 500 lines. Saved comments are listed under the file's diff; choose a line reference to show its lines. **Add N comments to change request** puts the comments and the lines they quote into **What should change?**, after any text already there. It sends nothing: you still draft, review and approve a plan. Adding again replaces the comments added before, unless you edited them there. The request can hold 8,000 bytes; quoted code is shortened to fit, comments never are, and if they do not fit nothing is added and the App says by how much. When commented lines change, the comment is marked outdated and is not added. Comments already in the request stay as they were until you choose **Update comments in change request**, or **Remove comments from change request** when none is current; your own words are kept. Binary files and files whose diff is not shown cannot be commented on.

Comments, an unfinished comment, the **What should change?** text and the unsent message or **Run request** are stored on this Mac, in one private file per session under `~/Library/Application Support/AgentBridge/review-drafts/`, until you send or delete them or remove the session. They are not in the workspace data folder, audit events or shared memory, and opening the App never sends them. If two windows change the same session's text, the second one stops saving and asks which version to keep.

The review also lists Git-ignored paths in the workspace. Verification does not see them, and they are not in the patch and will not reach your branch. **Verify** runs in a throwaway copy of the base commit plus the patch, inside a macOS sandbox that blocks your home folder but allows network access, so builds start without caches and a script that starts its own sandbox must turn it off when `AGENTBRIDGE_VERIFICATION_SANDBOX` is set. It starts `.codex/ci.sh` only after you click it, and refuses a script that differs from the pinned commit; restore it, or run it as an approved custom verifier. A custom verifier requires an explicit approval step and is passed as an executable plus separate argv values; AgentBridge does not assemble a shell command. Each session has its own custom verifier fields and branch name, kept until you quit. The result shows the executable, arguments, working directory, exit code, duration, and redacted stdout/stderr. Accept and apply controls require a successful verification of the current exact diff. Apply asks for a local branch name, checks that the source repository still has the session's base commit, and creates an uncommitted worktree starting at that commit, even if the source has moved on since. AgentBridge does not commit, push or merge on its own; the one way it commits and pushes is the confirmed pull request action below, and it never merges.

The **Activity** timeline shows ordered redacted audit events, including recorded progress, plan approval, cancellation, errors, diff changes, and verification. It reports provider output only when the official CLI reports it. The **Parallel task board** lists actual launched runs across sessions and their status, approval, progress, cancellation, and diff/verification references. Up to three provider runs (read-only, change and verification runs) can be in progress at once across the App, the CLI and autonomous workflows; a fourth is refused until one finishes. Viewing a diff, approving a plan or accepting changes is never blocked by this limit. Shared process-level locks also prevent two managed runs in the same session. Use **Cancel this session** on the corresponding task.

To carry memory across commits, choose a source session and a target session for the same canonical repository and different commits. The target session's bound account must allow shared memory. Select the source turns and/or notes, review the source and target commits, and create the handoff. The next allowed target-session prompt receives only that selection as a bounded (16 KiB), clearly marked untrusted historical JSON envelope with provenance. Handoffs are stored below the selected workspace data root in `shared-memory/project-handoffs/`. Native provider TUI transcripts are never imported.

Legacy extension descriptors are inert metadata, and their grants do not execute anything. The App no longer shows the old descriptor panel; manage descriptors with the `extensions import`, `extensions grant` and `extensions revoke` CLI commands below. Descriptors you imported earlier are kept. To load actual Skill instructions or connect an installed MCP server, use **Skills & MCP** as described in section 11.

The CLI offers focused counterparts:

```sh
"$CLI" changes issue "$SESSION_ID" 12   # prints the issue as a quoted block; read it, then pipe it into changes draft
"$CLI" changes diff "$SESSION_ID"
"$CLI" changes restore "$SESSION_ID" Sources/example.swift
"$CLI" changes export "$SESSION_ID" "$HOME/Desktop/example.patch"
"$CLI" changes verify "$SESSION_ID" # starts .codex/ci.sh only on this explicit command
"$CLI" changes verify "$SESSION_ID" --custom /absolute/path/to/check --approve-custom --arg "--fast"
"$CLI" changes accept "$SESSION_ID" --confirm
"$CLI" changes apply "$SESSION_ID" reviewed-local-branch
"$CLI" tasks
"$CLI" memory handoffs "$SESSION_ID"
"$CLI" memory carry-forward SOURCE_SESSION TARGET_SESSION --turn TURN_UUID --notes
"$CLI" extensions import /absolute/path/to/descriptor.json
"$CLI" extensions grant "$SESSION_ID" extension-id --permission readSelectedFiles --path Sources --confirm
"$CLI" extensions revoke "$SESSION_ID" extension-id --confirm
```

`changes apply` returns a local uncommitted worktree. `changes verify` sends custom argv directly to the executable. The CLI commands do not bypass the same subscription, plan approval, verification, base-commit, and account-consent checks as the app.

#### Commit, push and open a pull request

After applying, **Changes** shows the branch and worktree and a **Commit, Push and Open PR…** button. It opens a sheet where you review and can edit the remote (each listed with its URL; `origin` is chosen when it exists), the base branch (the remote's default branch from `refs/remotes/REMOTE/HEAD`, else GitHub's default from `gh repo view`, else an existing `main` or `master`; otherwise type it), the commit message, the pull request title and body, and **Draft pull request** (on by default). The message and body are built from the plan's title, summary and steps and the verification result; no prompt or model output is included, and no model is called unless you click **Rewrite with local model** (see the local model helper below). Nothing runs until you confirm: the sheet then commits in the apply worktree, pushes the branch to the remote and opens a pull request on GitHub. Your code leaves this Mac. Nothing is merged.

- **Commit:** only when the worktree still holds exactly the verified diff; anything edited or added after verification stops it. Exactly the verified files are staged and committed with your own Git identity from the repository or your Git config. Hooks never run, because the files came from a model.
- **Push:** `git push -u REMOTE BRANCH:BRANCH`, never with force, and never when the branch is the base or the remote's default branch.
- **Pull request:** `gh pr create` with `--base`, `--head`, the title, the body and `--draft` unless you turned it off. If an open pull request for the branch already exists, it is recorded instead of opening another.

The GitHub CLI (`gh`) must be installed (it is looked for on your PATH, `/opt/homebrew/bin` and `/usr/local/bin`) and signed in. AgentBridge checks only the exit code of `gh auth status` and never signs you in; if it is not signed in, run `gh auth login` in Terminal, then try again. Each step is recorded on the session when it succeeds. If one fails, the sheet shows which, and **Retry** continues from that step without a second commit or pull request. Applying again to a new branch starts over and leads to another pull request. The Activity timeline records `change.pr.committed`, `change.pr.pushed`, `change.pr.opened` and `change.pr.failed`, with errors redacted.

To see how CI went, choose **Check CI Results** below the pull request's address. AgentBridge reads the checks once with `gh`; it never polls, and **Check Again** reads them again. Failures come first. For a failed or cancelled GitHub Actions check of the same repository, **Show Failing Log…** shows an excerpt: the first lines that say what failed and the end of the failed step. For other checks, use **Open in Browser**. Secrets of known forms are redacted, but the log comes from CI and may contain other people's text, so check it, edit it, and choose **Add to Change Request** to put it after your text in **What should change?**. The whole request can be up to 8,000 bytes. Adding it sends nothing and changes nothing. To fix the failure, draft, review and approve a new plan, run it and verify again. Then choose **Update Pull Request…**.

**Update the open pull request.** When a pull request is open and the changes were verified again with a different result, **Update Pull Request…** is the main action in **Changes**. Its sheet shows the pull request, the branch and remote, the files changed since the last pushed commit, and a commit message you can edit. Nothing is committed or pushed until you confirm. AgentBridge then makes one new commit on top of its last one, whose files are exactly the session's base commit plus the verified diff, so a change you took back is taken back there too, and pushes it without force. The pull request keeps its base, title and description. **Check CI Results** then compares with the new commit.

It stops and says why, leaving everything as it was, when:

- the changes are not verified, changed after verification, or are what the pull request already has;
- the pull request is merged or closed, or is for another branch or repository;
- the branch on the remote is not at the commit AgentBridge last pushed, for example because someone else pushed to it;
- the apply worktree has edits or other files, has other commits, or is on another branch.

AgentBridge never rebases, merges or overwrites to get past these. If preparing the commit fails, the apply worktree is put back to the last commit. If only the push fails, **Retry** pushes the commit that was made, also after you quit and reopen the app. To open another pull request instead, apply to a new branch; the earlier one stays open until you close it. The Activity timeline records `change.pr.update_committed`, `change.pr.updated` and `change.pr.update_failed`.

Unlike AgentBridge's other Git commands, which use a private home folder and no global Git config, these commands run your own Git and `gh` with your home folder, PATH (plus the Homebrew folders), SSH agent (`SSH_AUTH_SOCK`), gh configuration and token variables, GnuPG home and proxy settings, so your identity, credential helpers, SSH keys, commit signing and gh sign-in work as in Terminal. Prompts are turned off, so a credential that needs typing fails instead of waiting. No other environment variables are passed, and provider runs keep their separate sanitized environment.

```sh
"$CLI" changes pr "$SESSION_ID"            # prints everything it would do; changes nothing
"$CLI" changes pr "$SESSION_ID" --base main --message-file msg.txt --body-file body.md --confirm
"$CLI" changes pr "$SESSION_ID" --update            # checks the open pull request and prints the update; changes nothing
"$CLI" changes pr "$SESSION_ID" --update --message-file msg.txt --confirm
"$CLI" changes checks "$SESSION_ID" --failed-log   # reads the CI results once; changes nothing
```

Options: `--remote NAME`, `--base BRANCH`, `--title TEXT`, `--body-file PATH`, `--message-file PATH`, `--no-draft`. Without `--confirm` the command only prints the preview. Run it again after a failure to continue.

#### Local model helper

The local model helper lets your configured Local model draft text inside Codex and Claude work, without calling Codex or Claude. Turn on **Local model helper** in the Local model settings (this runs the connection test first) and the switch of each task you want; all are off by default, and turning a task on is the consent for its requests. Each entry point appears only while its task is on:

- **Rewrite with local model** in the **Commit, Push and Open PR…** sheet drafts the commit message and the pull request title and description from the plan, the file list, the recorded verification and the verified diff.
- **Explain this failure** under a failed verification result in **Changes** explains it in plain language with files to check. **Use as change request** copies the explanation into **What should change?** for **Draft plan**, without sending it.
- **Draft with local model** in **Quick continue in another provider → Optional handoff details** fills **What is done?**, **What should happen next?** and the suggested prompt from the conversation's recent saved turns. If those fields already have text, it asks before replacing them; an unanswered draft waits in its session, where **Review Draft…** asks again.
- **Summarize with local model** at the top of **Full file diff** shows a summary of the diff and things to check, labeled as the model's opinion.

**What will be sent** under each button shows the files, byte counts, what was left out to fit the context window and the exact text, without sending anything. Every answer is a draft: text you edited is replaced only after you agree, and nothing is applied, saved or sent. If there is no draft (the helper is off, the server does not answer, it times out, a Local limit is reached or the answer is malformed), the existing text stays and a short note gives the reason. Requests count against the Local limits and are recorded in the activity log without their content; they do not need shared-memory consent because nothing is written to shared memory, project memory or handoff files.

```sh
"$CLI" local helper on                        # runs the connection test first
"$CLI" local helper on --commit-text --explain-failure --change-summary
"$CLI" changes pr "$SESSION_ID" --draft-text-with-local     # prints the draft; changes nothing
"$CLI" changes verify "$SESSION_ID" 2>&1 | "$CLI" changes explain "$SESSION_ID" --exit-code 1
"$CLI" changes summarize "$SESSION_ID" --preview            # what would be sent; sends nothing
```

See [Local Models and Context](LOCAL_MODELS_AND_CONTEXT.md#local-model-helper) for what each task sends and how it is truncated.

#### Local patch mode

Create a Local project session with **Isolated changes** selected. In **Changes**, create or draft a plan, save it, review it, and explicitly approve it. A Local plan draft sends the request and candidate workspace path list only; it does not send file contents or shared memory.

Search the candidate list and select the existing files to send in full. Add new relative file paths one per line, enter the change request, and inspect the input-byte preview. Select **Generate changes with Local model** to run. The model has no tools and cannot run commands. Its response must be exactly one JSON object with root keys summary and files. Each file entry has only path, action and content; modify/create content is the complete new UTF-8 file, and delete content may be omitted or null. AgentBridge validates the entire response before writing and shows the resulting diff for review.

Existing inputs must be regular UTF-8 files inside the isolated workspace, not Git-ignored or symlinks, and no larger than 256 KiB each. Explicitly list each new path. The response limit is 200 file operations, 256 KiB per output file, 1 MiB total output contents and 2 MiB for the JSON response. The input budget is the context window less the output reserve and a 512-token margin, estimated at one byte per token and capped at 2 MiB. Change requests and plan drafts are limited to 8 KiB. Over-budget input is refused before contacting the model. Because the model returns each file it changes in full, the preview also shows the output it may need, which is every selected file in full plus 48 bytes and the path for each file entry (new paths included) and 512 bytes for the summary and JSON wrapper, against the output reserve at one byte per token. When that does not fit, the run is refused before contacting the model; select fewer or smaller files, or raise the output reserve, for example with `agentbridge local configure --max-output N`.

After a failed verification, **Fix with Local model** can use the last 12 KiB of the output and an optional note up to 8 KiB. It does not run verification. A fix also sends the files that changed in the workspace, but only those the file list would let you select; a changed file that is binary, larger than 256 KiB, Git-ignored or otherwise not selectable is listed as left out, and the model cannot change it in that round. Every Local run consumes the plan approval; review and approve the plan again before the next run. A run that writes nothing (an invalid answer, a rejected path, a timeout or a cancel) keeps the earlier verification result, so after a failed fix you can approve the plan and fix again.

The CLI accepts the same flow:

~~~sh
"$CLI" session create --provider local --repo "$HOME/Projects/example" --changes
printf '%s' 'Handle the new file format.' | "$CLI" changes draft SESSION_ID
"$CLI" changes plan SESSION_ID --title "Update parser" --summary "Support the new format." --step "Update decoding"
printf '%s\n' 'APPROVE REVIEW_DIGEST' | "$CLI" changes approve SESSION_ID PLAN_ID REVIEW_DIGEST
printf '%s' 'Implement the approved plan.' | "$CLI" changes run SESSION_ID PLAN_ID REVIEW_DIGEST --file Sources/Parser.swift --new-file Sources/NewFormat.swift --preview
~~~

Remove --preview to run. Add --file PATH for each existing input and --new-file PATH for each allowed new file. For a fix, pipe the failed verification output to changes fix SESSION_ID; --note, --command and --exit-code supply the optional note and failure label.

### 10. Autonomous workflows

Open **Autonomous Workflow**. The screen has three steps, shown at the top: **1 Goal**, **2 Review plan** and **3 Run**. The step follows the selected run; use **New workflow** to go back to step 1, and the **Runs** menu in the heading to open an earlier run or refresh the list.

**1 Goal.** Choose the source repository and enter a specific goal. Below the goal, three lines summarize the current roles, verification and limits. Select **Check subscription sign-in** to confirm each role's account; calls use subscription login only. Above **Generate plan**, turn on **Share the exact implementation diff with the reviewer**: it is off by default and required, and both the implementer's and the reviewer's profiles must already allow shared memory. Everything else is under **Advanced settings**, closed by default:

- The provider and account for the planner, researcher, implementer and reviewer, each role's model and reasoning effort (prefilled from the saved defaults), and the enabled Skills/MCP each execution role may use. The plan digest covers each role's model and effort when one is set, so changing one after approval needs a new plan. In the CLI, use `--planner-model`, `--planner-effort` and the same for `researcher`, `implementer` and `reviewer`; a role without them uses the CLI default.
- Concurrency, review/repair rounds, duration and provider calls. Concurrency and review rounds cannot exceed three.
- Verification: project CI, none, or a reviewed custom executable. The path and argument fields appear only for the custom choice.
- Other sharing choices. Passing task outputs to dependent roles is off by default. Saving the final summary to project memory asks for a destination profile only when it is on.
- A desktop control declaration, shown only when the implementer has a Mac Control preset in Control mode selected.

When **Generate plan** is unavailable, the reasons are listed under it, with a link to Advanced settings when the setting is there. **Generate plan** makes one real read-only planning request; it does not approve or start any work.

**2 Review plan.** A summary of the change scope, task count, limits, verification and sharing leads the page, followed by the task graph (each task's prompt is in its own disclosure). Accounts, Skills/MCP permissions, verification details and the source fingerprint are in disclosures; a desktop control scope is shown when the plan has one. When the plan includes frozen project memory, expand **Inspect exact frozen project memory** and tick its acknowledgement; each consenting role receives that snapshot across provider/account choices. Tick the review acknowledgement, then select **Approve and start**: it approves the displayed digest and starts the workflow only if that approval succeeded. A run approved elsewhere (for example with the CLI), or one whose start failed after approval, shows **Start approved workflow** instead. **Cancel plan** discards it. Changed bindings require a new plan and approval.

**3 Run.** Follow task progress and review/verification results. **Cancel all agents** stops scheduling and requests termination. Interrupted work is not replayed automatically. After completion, **Open final diff in Change Review** opens the implementer's changes in **Project Conversations**, where the existing diff, verification, acceptance and apply controls apply. The approved plan stays available under **Approved plan details**, and run events under their own disclosure. No automatic commit, push or merge occurs. The CLI exposes matching plan/approve/run/status/cancel operations under `autonomous`; consult `agentbridge help` for exact flags and JSON status output.

### 11. Active Skills, MCP and Mac Control

Open **Skills & MCP**. The line at the top shows the scope the screen enables for: **Applies to** the repository, provider and account profile of the selected project session. Select **Change…** to choose another repository, provider, profile or scope session, or to create a read-only scope session (this does not call a model).

Use **Add** to import:

- **Skill from SKILL.md…**: choose the file, then check the Skill ID, name and summary. They are filled in from the file's front matter, or its folder name, and can be edited. Only the instruction text is kept; scripts and hooks are never run.
- **MCP server from JSON…**: a runtime manifest for an installed local stdio MCP server.
- **Mac Control preset…**: see below.

Import is inert. Each imported item is one row with its status (for example **Not tested**, **Tested · not enabled** or **Enabled · 3 tools**) and one main button. An MCP server first shows **Test connection**: it asks for confirmation, because testing starts that local program for initialization and tool discovery. Then **Review and enable** opens a sheet with the command, argv, allowed and discovered tools, digests, scope and trust warning (for a Skill, the exact instructions). Tick the consent and select **Enable**; the consent is the confirmation. An enabled row offers **Disable**, which asks first. The row's menu has **Show details** and **Test connection again**. Old metadata grants are insufficient. Changes and revocation invalidate bindings; use a fresh session when prompted. Remote HTTP/OAuth MCP is not supported by this initial runtime.

For **Mac Control**, choose **Add > Mac Control preset…**, choose the target app or enter its bundle ID, and start with **Observe**. Open the target app yourself. **Check installed helper**, optionally **Test permission readiness** (it reads readiness and does not grant macOS permissions; grant Accessibility and Screen Recording manually if required), then import. The preset appears as a row: test its connection, then review and enable it. The review sheet has separate consents for running its tools and for sending full-display screenshots, and **Control** additionally requires input consent. Protected system, credential, terminal and AgentBridge targets are refused. Screenshots include the entire main display and may be sent to the selected provider; the target restricts input, not image capture. Close private windows first. An enabled Control preset shows **Stop Control**, which revokes scope and requests cancellation but cannot undo delivered actions; the row menu can also stop Control for other scopes. General desktop consent does not authorize credentials, system authentication, security changes or consequential transactions.

Select enabled extension IDs for each workflow role under **Advanced settings** before generating its plan. Their scope and limits are bound into approval. Repository read-only mode does not make a separately approved external tool read-only. See the [design and validation boundaries](AUTONOMY_AND_EXTENSIONS.md).

### 12. Common CLI operations

After building, the CLI is at `build/swiftpm/debug/agentbridge`. Prompts are read from standard input rather than placed in process arguments:

```sh
CLI=build/swiftpm/debug/agentbridge
"$CLI" doctor
"$CLI" session create --provider codex --repo "$HOME/Projects/example"
"$CLI" sessions
# Paste the ID printed for the new session here:
SESSION_ID="paste-session-id-here"
printf '%s' 'Summarize the repository architecture.' | "$CLI" run "$SESSION_ID"
"$CLI" events "$SESSION_ID"
"$CLI" memory show "$SESSION_ID"
printf '%s' 'Key decisions and next steps.' | "$CLI" memory notes "$SESSION_ID"
```

The CLI also supports `agentbridge cancel SESSION_ID` to cancel a run, `agentbridge budget` to view the API ledger, and `agentbridge help` to show all commands. Clearing shared memory requires explicit confirmation: `agentbridge memory clear SESSION_ID --confirm`.

If you moved or renamed a repository, its shared memory stays under the old path and a new session starts empty. `agentbridge memory relink-candidates SESSION_ID` lists memory stored for the same commit under a path that no longer exists, and `agentbridge memory relink SESSION_ID KEY --confirm` copies it into the session. The original is not changed, and this only works while the session's own memory is empty. A second clone whose original folder still exists is not offered.

`agentbridge doctor` also prints each provider CLI's version next to the version AgentBridge was last verified with, and warns if a flag AgentBridge relies on is missing from the CLI's help. It does not block runs.

### 13. Troubleshooting

- **Provider CLI not found:** Set its path under **CLI Executables**, or add the official CLI to a path visible to the login environment, then click **Check Sign-in and Plan**.
- **Not signed in or plan not confirmed:** Complete subscription login in the provider's official CLI. For a new account, use AgentBridge's login terminal, then check again.
- **An existing session does not run after switching accounts:** A session is bound to the account used at creation. Switch back to that account or create a session under the selected account.
- **A new commit does not show older memory:** Memory is isolated by pinned commit. Confirm both sessions use the same repository path and commit.
- **API run is rejected or a reservation is not returned:** Check `agentbridge budget` or the UTC monthly balance shown in the app. Unknown, failed, or cancelled charges are not treated as free and the reservation is retained.
- **Workspace differs from the source repository:** This is the snapshot boundary. Source changes made after session creation are not copied into that workspace automatically.
- **"An earlier terminal process is still running, so it is shown again":** A process in the in-app terminal outlived its panel. End it in the terminal that is shown (quit the CLI, then type `exit`), then close the panel. To help find the cause, AgentBridge logs each terminal's start, close, cancellation, shell handover and end, with the process IDs, process groups and executable names (first 16 characters) on that terminal. Before you dismiss the message, save the last hour of that log and attach it to your report:

  ```bash
  /usr/bin/log show --last 1h --style compact --predicate 'subsystem BEGINSWITH "org.agentbridge"' > ~/Desktop/agentbridge-terminal.log
  ```

  The log holds no command arguments, paths, environment, titles or terminal text.

### 14. Sign, notarize, and verify the app

`scripts/package-app.sh` rebuilds an unsigned Universal (Apple silicon and Intel) development app. After preparing a release and passing `.codex/ci.sh`, use the shared `macos-notarization-release` helper for signing and notarization. It reads Apple notarization authentication from user-level configuration (a Keychain profile or App Store Connect API key), separate from the Claude API key. Do not place signing credentials or Apple's `.p8` private key in the repository. The app identity must be a Developer ID Application certificate. Sign the embedded `agentbridge` helper before signing the outer app bundle.

```sh
cd /path/to/AgentBridge
TOOL="$HOME/.codex/skills/macos-notarization-release/scripts/macos_notarization.py"
APP="$PWD/build/AgentBridge.app"
# Replace with the full identity label of the Developer ID Application certificate in Keychain.
SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)"
AUTH_KIND="$(python3 "$TOOL" resolve-auth --project-root "$PWD")"

python3 "$TOOL" sign "$APP/Contents/Helpers/agentbridge" \
  --identity "$SIGNING_IDENTITY" --authorized
python3 "$TOOL" sign "$APP" --identity "$SIGNING_IDENTITY" --authorized
ditto -c -k --sequesterRsrc --keepParent \
  "$APP" "$PWD/build/AgentBridge-notarization-upload.zip"
python3 "$TOOL" submit "$PWD/build/AgentBridge-notarization-upload.zip" \
  --authorized --wait --timeout 30m --auth "$AUTH_KIND" --project-root "$PWD"
python3 "$TOOL" staple "$APP"
python3 "$TOOL" verify "$APP"
./scripts/verify-app-launch.sh "$APP"
ditto -c -k --sequesterRsrc --keepParent \
  "$APP" "$PWD/build/AgentBridge-notarized.zip"
```

The upload ZIP is the submission carrier. After Apple accepts it, the ticket is stapled to the `.app`, then a delivery ZIP is made from the stapled app. Verification covers the signature, Gatekeeper, and ticket. The launch check then confirms the binaries are Universal and the string tables are in the app, moves the local build output aside, and starts the app on arm64 and, under Rosetta, x86_64, so a release that only runs on this Mac fails before the delivery ZIP is made. The app window opens for a few seconds with your saved settings. If the helper reports a timeout or unknown result, do not resubmit the same artifact automatically; resolve that submission using Apple's submission ID. `doctor` checks local configuration only and does not mean Apple has accepted the notarization. Running `package-app.sh` again replaces the app and removes its signature, so it must be signed and notarized again.

For the implementation boundaries and component design, see [Architecture and Design](../ARCHITECTURE.md).
