# Changelog

## Unreleased

### Changed

- The Local reasoning effort picker also offers `medium` when the server has not reported its levels. As before, these common levels are not checked with the server.

### Fixed

- The Local reasoning effort picker shows the whole selected level in the sidebar. A custom level, or one the server does not report, used to be cut off before its name.
- Before **Detect context size** has been used, the Local model settings no longer say that the server did not report its reasoning levels. They say that detection also asks for them.
- A selected `none` is always shown as turning thinking off. After a restart, or when the server does not report its levels, it was called a custom level.

## 0.26.0 — 2026-12-31

### Added

- **Reasoning effort for Local OpenAI-compatible models:** choose an effort per request, with supported levels read from llama.cpp's chat-template capabilities; unsupported selections are refused before chat is sent. `none` turns thinking off and can always be chosen when llama.cpp reports its levels, even if the model's template does not list it.
- **Context previews that match the loaded context:** for OpenAI-compatible servers that report a loaded context, the Local context preview uses the smaller of the configured and loaded windows, after reserving output tokens and a safety margin. The App uses the value from its last **Detect context size**; the CLI asks the server for each preview.
- **llama.cpp's loaded context:** **Detect context size**, `agentbridge local context` and the check before each OpenAI-compatible Local run now also read it, from the server's `/props`. As with LM Studio, a run is refused before anything is sent while the configured context window is larger than the loaded one.

## 0.25.1 — 2026-12-30

### Fixed

- A long message in a project conversation, such as the prompt **Quick continue in another provider** fills in, stays inside its box. It used to be drawn over the box's border and the notice below it. The box grows with the text while the transcript or the activity timeline can give way, and otherwise the text scrolls.

## 0.25.0 — 2026-12-30

### Added

- **Update Pull Request…** in **Changes** puts newly verified changes on the branch of the pull request the session already opened, as one new commit on top of the last one, and pushes it without force. It shows the pull request, the branch and remote, the files changed since the last push and an editable commit message first, and commits nothing until you confirm. It is refused, with the reason and with nothing changed, when the pull request is merged, closed or for another branch, when the remote branch has commits AgentBridge did not make, when the apply worktree was edited or moved, or when there is nothing new. If the push fails, retrying continues with the push without a second commit, also after a restart. Applying to a new branch is still available.
- `agentbridge changes pr SESSION-ID --update [--message-file PATH] [--confirm-partial DIFF-DIGEST] [--confirm]` does the same; without `--confirm` it only prints what it would do.
- Images in project work: paste, drop or choose up to four in the project conversation, in **What should change?** and in **Run request**, with the same types and limits as in Chats. Images of a drafted plan are offered to its change run, where you can see and remove them; the panel says next to the approval that they go along. Images are not written to shared memory, handoffs, audit events or the workspace. Unsent images are in memory only: a failed run keeps them, a restart does not.
- Type `@` in the same three fields to name a project file. Codex and Claude are told which files you named and read them themselves. A Local conversation gets their contents, and a Local change run adds them to the selected files; both refuse when they do not fit.
- `--image PATH` (repeatable) for `run`, `changes draft` and `changes run`; `@path` works in their prompts too.
- **Continue automatically at …** beside the usage-limit notice sends the request that failed once more, about a minute after the limit resets. It is off until you click it, and one click is one attempt: if the limit is hit again, the notice returns and needs a new click. It covers project conversation messages, plan drafts and chat turns of a subscription account, with the same text, images, account and model. It is cancelled, with the reason, when the session or chat is busy, was removed or has changed since, when its provider, account or model is no longer the same, or when API mode is on or a terminal is open. Text you typed meanwhile is kept. Requests of the same account are sent one after another. It works only while the window stays open and is not kept across a restart. Change runs are not offered, because a run uses its approval up when it starts.
- **Import GitHub Issue…** beside **What should change?** reads one issue with `gh` when you enter its number or address, shows its title, author, state, labels and text to edit, and adds it after your text only when you choose **Add to Change Request**. Comments are optional. An issue of another repository is marked, pull request numbers are refused, secrets of known forms are redacted, and `@name` in an issue never names a project file. The pull request sheet then offers a **Refs #N** line; it never uses a word that closes the issue.
- `agentbridge changes issue SESSION-ID NUMBER|URL [--comments]` prints the same quoted block for `changes draft`.
- **Check for Updates…** in the AgentBridge menu, and `agentbridge version --check-updates`, ask GitHub once for the latest release and show whether this version is older, with the release notes and page. Nothing checks by itself, no user data is sent, and nothing is downloaded or installed.

### Changed

- **Quick continue in another provider** no longer asks you to allow shared memory first. It is on for every account unless you turned it off; if you did, the button reads **Turn on shared memory and continue** and does both in one click. If the handoff cannot be saved, the account keeps the setting it had. The per-account switch and `profiles memory` are unchanged.
- In an isolated-changes session the changes get most of the window. The activity timeline is shorter, opened sections of **Shared Project Memory** leave room for the changes, and a long **What should change?** scrolls, so **Draft plan** stays in sight in the smallest window. Other sessions look as before.
- When the update check gets no answer from GitHub in time, the message says that a firewall app may be blocking AgentBridge.

### Fixed

- **Quick continue in another provider** keeps the access mode of the conversation you continue, instead of using **New session access mode**, which opened an interactive terminal for a read-only conversation. API mode still gives a read-only session, and so does a local model instead of an interactive terminal. In an isolated-changes target the suggested prompt fills an empty **Run request**, marked as not reviewed; the source's plan, approval and files are not carried over. Switching the provider or account in the sidebar works as before.

## 0.24.2 — 2026-12-29

### Changed

- **Restore all** in **Changes** asks before it discards every change of the isolated workspace, and says how many files are affected. The answer counts only for the session and the changes it was asked about: selecting another session closes the question, and nothing is discarded if the files changed meanwhile.
- A long diff opens with the first files expanded, up to 20 files or 4,000 lines. Every other changed file is still listed with its restore button and has **Show diff**; **Show more diffs** expands the next ones. How many are collapsed is shown above the files and beside **Accept this verified diff**. Files with comments are always expanded.

### Fixed

- Opening the changes of a session with many files, such as 150, no longer stops the window from responding for many seconds.
- The diff stays in place while a plan is drafted or the changes are verified, and is not drawn again when a refresh finds the same changes. It used to be removed and drawn again from nothing, which froze the window once more after each of these.

## 0.24.1 — 2026-12-28

### Fixed

- In an isolated-changes session, **Draft plan**, running, verifying, approving and the other actions no longer fail with "This session is already running in another window or terminal" when the window is only loading the session's diff. They wait for it to finish, and can be cancelled meanwhile where they could be before. A session that is really in use elsewhere is still refused at once.
- **Accept this verified diff** and **Apply to branch** are refused when the changes are no longer the ones on screen, even if the new ones were verified from a terminal.

## 0.24.0 — 2026-12-25

### Added

- **CI results of a pull request.** After AgentBridge opened a pull request, **Check CI Results** in **Changes** reads its CI checks once with `gh` and lists them, failures first. It says when the pull request is merged or closed, or when its newest commit is not the one AgentBridge pushed; an unknown state, a cancelled check or no checks at all never count as passed. **Show Failing Log…** shows the part of a failed GitHub Actions log that says what went wrong, with secrets of known forms redacted, for you to edit and add after your own text in **What should change?**. Nothing is polled, run, sent to a model or pushed, and log text is not written to the activity log. Fixing a failure is a new plan, run and verification, and applying it goes to a new branch and a new pull request.
- `agentbridge changes checks SESSION-ID [--failed-log]` prints the same results and logs.
- **Help when a subscription limit is used up.** When a Codex or Claude run, change run, drafted plan or chat turn fails because the account's subscription usage limit is reached, its session or chat now says so, with the account, the CLI's own words and the reset time when the CLI gave one. **Continue in another provider…** opens **Quick continue in another provider**, and **Remind me when it resets** sets one macOS notification per account, which names only the provider and the repository folder. Nothing switches or runs again by itself. Spend limits, credits, rate limits and overloaded servers are still shown as ordinary errors, and paid Claude API calls are unchanged. The CLI tool prints the same message and the reset time.

### Fixed

- Opening the sections of **Shared Project Memory** in a small window no longer pushes the window's header and activity timeline out of view. The panel scrolls when there is no room for all of it.
- The window could stop responding when a chat or project conversation changed while an assistive app, such as VoiceOver, was reading it, for example after a failed message. The transcripts now show the last 20 turns, with **Show earlier messages** for the ones before.

## 0.23.0 — 2026-12-24

### Added

- **Comments on diff lines.** In **Changes**, select text over one or more lines of a file's diff, or click a line number and Shift-click another, and choose **Comment on selected lines**. Comments are listed under that file's diff; choosing a line reference shows its lines again. **Add N comments to change request** puts them, with the lines they quote, into **What should change?** for the next **Draft plan**. It sends nothing and approves nothing, and adding again replaces the block added before. Comments on lines that have since changed are marked outdated and not added; if the request still has them from before, the same button updates or removes them and keeps your own words.
- The diff shows old and new line numbers and tints added and removed lines. Text can still be selected across lines and copied without the numbers, and **Copy diff** copies the whole file's diff.
- Unsent text is kept across restarts: the message of a project conversation, **Run request**, **What should change?**, the comments and an unfinished comment stay on this Mac, in a private file per session under Application Support, until you send or clear them or remove the session. They are not written to the workspace data folder, audit events or shared memory. If two windows change them, neither overwrites the other; you choose which version to keep.

### Fixed

- **What should change?** was one field shared by every session, so text written for one project could be sent to another project's provider. Each session now has its own, and **Use as change request** fills the field of the session whose failure it explains.
- The message of a project conversation and **Run request** were also one text shared by every project session, so text written for one could be sent to another provider or repository, and a run that finished cleared what you had typed in another session. Each session now has its own; a finished run clears only the text it sent, and keeps it if you edited it meanwhile. A quick-continue or **New Session Like This…** prompt fills only the session it is for.
- Switching sessions no longer shows the previous session's diff while the new one loads. The panel says that the changes are loading, or could not be loaded, instead of **No changes in the isolated workspace**.
- In **Changes**, the verification result, the custom verifier and its arguments, the local model's change summary, the branch name and the confirmation of files not fully shown were shared by every session. After switching, one session's failure output could be explained in, or sent to the local model for a fix of, another session, and its approved verifier was ready to run there. Each session now has its own, and a result that finishes while another session is selected is there when you return. The same goes for a drafted plan, which was discarded, and for the optional details of **Quick continue in another provider**.
- The **Commit, Push and Open Pull Request** sheet belongs to the session it was opened for. A slow preview no longer fills another session's sheet or replaces a newer choice of remote, and the sheet closes when another session is selected. Steps already confirmed go on and report to their own session.
- Exporting, restoring, summarizing, accepting and applying use only the diff of the session shown.
- When a session was removed but its unsent text could not be deleted, the App kept showing it as selected and counted it as not removed. It is now cleaned up and counted, and the message still says that the text is left. `agentbridge session remove` also says that the session was removed before it reports this.
- When a session could not be read after switching to it, the memory notes of the previous session stayed in the box, and **Save Notes** or a handoff to another commit could write them over the notes of the selected project and commit. Notes are now saved only to the repository and commit they were read for. Until they load, the box says so and **Save Notes** is off; unsaved edits are still kept while you stay within the same repository and commit.
- A handoff draft from the local model was discarded without a word when another session was selected as it arrived and its own session's fields already had text, or when you switched away while the question to replace them was open. It now waits for your answer in its own session, with **Review Draft…** in **Shared Project Memory**, and never replaces your text before you agree.
- When a session's shared memory, events or handoffs could not be read, the previous session's stayed on screen, the diff kept saying that it was loading, and the same error came back every few seconds after it was dismissed. Each is now read on its own: one that fails stops nothing else, another session's data is cleared, and the error is shown once until the read works again or fails differently.
- An error that repeats on every refresh, such as a diff whose workspace is missing or a task list that cannot be read, came back every few seconds after it was dismissed. It is now shown once until it recovers or changes.
- One failed read no longer stops the rest of a refresh: the selected session still updates when, for example, the accounts or the task list cannot be read.
- An audit file that is there but cannot be read counted as empty, so its runs were missing from the timeline and from the usage limits. It is now an error that names the file, and a run is refused only when the account has a run or token limit that needs the file. Local model runs always have one.
- The verification result in the status line names the repository and commit it is about, as another session may be selected by then.
- When the usage limits of a newly selected account could not be read, the previous account's stayed in the form, and saving, the notification switch or an automatic alert could write them to the new account. Limits now belong to the account they were read for: until they load, none are shown, the fields are off, the panel says why and nothing is saved. Setup follows the same rule.
- A usage alert or the notification switch no longer saves limits that were typed but not saved, and alerts are checked against the saved limits.
- When a Claude account's API budget cannot be read, the App says so, instead of showing another account's budget, costs and unsettled calls or saying that no limit is set.
- **What should change?** no longer waits for typing with all its text selected when the window opens, so a stray key cannot replace it.

## 0.22.0 — 2026-12-23

### Added

- **Images in Chats.** Paste (⌘V), drag in, or pick up to four images per message; the composer shows removable thumbnails and the transcript shows what was sent. Codex receives them with `--image`, Claude as stream-json image blocks with tools still disabled, and Local as Ollama `images` or OpenAI-compatible `image_url` parts. A Local model that Ollama or LM Studio reports as unable to read images is refused before anything is sent. Images are validated by their bytes (PNG, JPEG, GIF, WebP; at most 3.75 MB each, larger or HEIC images are converted and scaled in the App), stored privately per chat, sent only with their own message, copied along when the workspace data root changes, and removed with the chat. Text and images you have not sent stay with their own chat while the App is open. Transcripts saved before this still open unchanged.
- **Formatted replies.** Chat and project-conversation replies are rendered as Markdown: headings, lists and task lists, quotes, tables, rules, and code blocks with light syntax colouring and a **Copy** button. Text stays selectable.
- The Chats message box sends with Return and adds a line with Shift-Return; Return that confirms an input-method candidate never sends. Opening or creating a chat puts the keyboard focus in its message box.

## 0.21.0 — 2026-11-26

### Added

- **Keep model loaded** in the Local model settings (Ollama backend), and `agentbridge local configure --keep-alive MINUTES|forever|default`, send Ollama's `keep_alive` with each chat request so the model and its prompt cache stay loaded between requests: a number of minutes (1–10,080), until Ollama stops, or Ollama's own 5-minute default when unset. A loaded model holds its memory while idle. OpenAI-compatible servers are sent nothing. Settings saved before this keep Ollama's default.

## 0.20.0 — 2026-11-25

### Added

- **Detect context size** in the Local model settings, and `agentbridge local context [--apply]`, ask the loopback server for the selected model's maximum context and the context it is loaded with, and suggest a context window: for Ollama, which uses the window sent with each request, the model's maximum held to what this Mac's memory can carry; for LM Studio, which keeps the context it loaded the model with, that loaded context. Ollama answers through `/api/show` and `/api/ps`, LM Studio through `/api/v1/models` (or `/api/v0/models/{id}` for the maximum only); other servers report nothing. The suggestion fills the form and is used only after you save; the CLI's `--apply` saves it.
- Before each OpenAI-compatible Local run, AgentBridge asks LM Studio's `/api/v1/models` for the context the model is loaded with, and refuses the run before anything is sent when the configured context window is larger, naming both numbers. Servers without that API are not checked and cost one extra request.
- When a Local change selection is over the input budget or the output reserve, the preview suggests splitting the selected files into groups that each fit, with **Select these files** for each group in the App and `--file` options in the CLI, and lists files that cannot fit even on their own. Each group is run separately and needs the plan approved again; nothing is selected or run automatically.

### Documentation

- New [Local models quick start](docs/LOCAL_MODELS_QUICKSTART.md) (English and Traditional Chinese): connecting Ollama and LM Studio in the App and the CLI, setting the context size, what Local can and cannot do, and troubleshooting. It is linked from both READMEs and the full local-model guides.

## 0.19.0 — 2026-11-20

### Added

- Local models can now make plan-approved changes in an isolated project session without provider tools or a native terminal. In **Changes**, select complete UTF-8 workspace files and explicitly listed new paths, preview the bounded input, and review the resulting diff. The response must be one strict JSON object; every operation is validated before atomic writes with rollback on failure. The feature supports repair after a failed verification and the same flow is available in the CLI with file selection and a no-send preview. Because the model returns each changed file in full, the preview also checks the output reserve (every selected file in full plus a small allowance per file entry and for the summary), and a run that cannot fit is refused before contacting the model. A fix adds the changed files that can be sent and lists the ones it leaves out (binary, over 256 KiB, ignored or not selectable), which the model cannot change that round. Verification and acceptance are reset only when a run writes to the workspace, so a fix that fails without writing can be approved and tried again. Previews do not hold the session's run lock and wait for a pause in typing, so they never block a run. Local sessions may use isolated changes in subscription or Claude API usage mode. The English and Traditional Chinese interfaces and guides describe the path, schema and limits.

### Fixed

- Settings saved from the CLI, or from another AgentBridge window, while the App was open were overwritten the next time the App saved any setting, because the App wrote back its whole in-memory copy. For example, a Local model set up with `agentbridge local configure` went back to the default Ollama settings after the provider was changed in the App. The App and the CLI now change only the setting being saved, on top of the latest saved settings, under one lock. A Local model draft you have typed but not saved stays in the form and is no longer saved by another change, and CLI paths are written only when you edited them.

## 0.18.0 — 2026-11-19

### Added

- Both session lists have a search field and filters. The search matches, ignoring case, the source repository's folder name, the model, the start of the pinned commit and the change plan title; filters choose the provider, status and access mode. Both lists share the filter, which is not saved across launches. When nothing matches, the list says so and offers **Clear filter**.
- Several sessions can be removed at once. **Select** turns the session lists into checklists, with **Select all shown** and **Remove N sessions…**. AgentBridge checks each selected session as single removal does, then shows one confirmation grouped into sessions that are safe to remove, sessions that may lose work, with the files and references each would lose, and sessions that cannot be removed now, with the reason; those are left in place. Confirming removes the others one at a time, each against its own check, goes on past a failure, and reports how many were removed. Single removal from the context menu is unchanged.
- `agentbridge sessions` takes `--provider codex|claude|local`, `--status STATUS`, `--mode read-only|changes|interactive` and `--repo PATH` to list only the matching sessions.
- **New Session Like This…** creates a new session from an existing one, to try another model, effort or account on the same task without setting it up again. It is in the context menu of both session lists; a failed Codex or Claude run also offers **Try Another Model…** in its error alert, and a failed session shows it next to its title. The new session keeps the source's provider, repository and access mode, and starts from its model, effort and account (same provider only), which the sheet can change; it pins the source's commit or the source repository's current HEAD. An isolated-changes session's change plan is saved on the new session unapproved and must be approved again; approvals, verification results, changes, provider sessions and enabled extensions are never copied. If the plan cannot be saved, the new session is still created and the error says the plan was not copied. A read-only conversation's composer gets the prompt last sent in the source session during this App launch, unsent. The new session's activity log records which session it was created from and whether a plan was copied, with no prompt text. The CLI has `session create --like SESSION-ID [--model NAME] [--effort LEVEL] [--latest-commit] [--profile PROFILE-ID]`.
- After verified changes are applied to a local branch, **Changes** shows the branch and worktree and a **Commit, Push and Open PR…** button, and the CLI has `changes pr SESSION-ID`. Both first show everything that would happen: the remotes with their URLs, the base branch (the remote's default branch when it is known), the files, and a commit message and pull request title and body built from the plan and the verification result, all editable, with the pull request a draft by default. Only after you confirm (the sheet's button, or `--confirm`) does AgentBridge commit exactly the verified files in the apply worktree with your Git identity, push the branch without force and open the pull request with the GitHub CLI; your code leaves the Mac, and nothing is merged. It refuses when the worktree no longer matches the verified diff, when the branch is the base or the remote's default branch, and when `gh` is missing or not signed in (it never signs you in). Each finished step is kept on the session, so after a failure **Retry** (or running the command again) continues from the failed step without a second commit or pull request, and an open pull request for the branch is reused. These commands use your own Git config, SSH agent and gh sign-in, with hooks and prompts off; no model is called.
- A local model helper lets the configured Local model draft text inside Codex and Claude work, without calling Codex or Claude: **Rewrite with local model** in the **Commit, Push and Open PR…** sheet drafts the commit message and pull request title and description; **Explain this failure** under a failed verification explains it with files to check, and **Use as change request** copies that into the field used by **Draft plan**; **Draft with local model** in the quick continuation's handoff details fills what is done, what is next and the suggested prompt; and **Summarize with local model** in the diff panel summarizes the diff with things to check, labeled as the model's opinion. Turn on **Local model helper** in the Local model settings (it runs the connection test first) and each task's switch; all are off by default. Turning a task on is the consent for its requests, which deliberately do not need shared-memory consent: they go only to the loopback model, and nothing they send or return is written to shared memory, project memory, handoff files or provider history. The input is redacted and the diff is sent in full unless it does not fit the Local context window, in which case whole files are left out from the end and a note says "Truncated: only the first N of M files were sent."; **What will be sent** shows the files, byte counts and exact text before anything is sent. Every answer is a draft that is never applied, saved or sent, text you edited is replaced only after you agree, and answers that fill fields must be exactly one JSON object with the expected keys. When the helper is off, the server does not answer, the request times out, a limit is reached or the answer is malformed, the existing text stays and a short note gives the reason. Requests can be cancelled, count against the Local limits (200 per rolling 24 hours, 50 per session helped) with server-reported tokens kept for the Local profile, and are recorded as `local_helper.started`, `local_helper.finished` and `local_helper.failed` without their content. The CLI has `local helper show|on|off [--commit-text] [--explain-failure] [--handoff] [--change-summary]`, `changes pr --draft-text-with-local [--preview]` (never together with `--confirm`), `changes explain SESSION-ID [--preview]`, which reads the failed verification's output from standard input, and `changes summarize SESSION-ID [--preview]`.
- **Guided Ollama setup** in the Local model settings checks whether Ollama is installed (on the PATH, in `/opt/homebrew/bin`, `/usr/local/bin` or the Ollama app) and whether its server answers at the loopback endpoint. Only when you click does it open the official download page in your browser, start the Ollama app with `open -a` (or show `ollama serve` to run in Terminal when there is no app), or run `ollama pull` for the recommended code model for this Mac's memory or any name you type, with progress and Cancel; afterwards the Local settings use Ollama and that model and the connection test runs. The CLI has `local setup-check` and `local pull MODEL --confirm`.

## 0.17.1 — 2026-11-18

### Fixed

- When Codex sent a progress message such as "I'll inspect the repository…" before its answer, AgentBridge joined the two into one reply. Chat replies started with the progress text, and drafting a change plan with Codex failed with "The drafted plan was not a single JSON object", although the plan itself was valid; any other step that expects the answer to be one JSON object, such as an autonomous workflow's plan or review, could fail the same way. AgentBridge now uses only Codex's last message as the reply, as Claude's final result already was.

## 0.17.0 — 2026-11-18

### Added

- A new App-wide setting, "Notify when work finishes" (off by default, in the usage area beside the threshold notifications), sends a macOS notification when a change run or verification ends, or an autonomous workflow ends for any reason, while AgentBridge is in the background. A change run or verification you cancel yourself does not notify, and neither does work started from the CLI. The notification names only what happened, the repository folder and the provider, so no prompt, output, path or error text reaches the lock screen. Clicking it brings AgentBridge forward and opens that session or workflow run; if it no longer exists, the App just comes forward. Turning the setting on asks for notification permission and turns it back off if permission is refused.
- The model can draft an isolated-change plan. In **Changes**, describe what should change and click **Draft plan**; AgentBridge sends one read-only request to the session's provider in its isolated workspace and fills the plan's title, summary and steps with the answer, asking first if those fields already have text. The draft is never saved, approved or run, and it never includes shared memory; you edit and save it as before. The run is cancellable and counts like any other run. The CLI has `changes draft SESSION-ID [--json]`, which reads the request from standard input and prints the draft without saving it.
- Choose the model and reasoning effort for Codex and Claude. A new session or chat takes a model name (free text with suggestions) and an effort level, or leaves either at "CLI default"; the choice is fixed for the session, like its account, and is shown next to its provider and account. It applies to read-only runs, isolated change runs, chats, the native terminal and every autonomous workflow role, and never to the usage terminal. Defaults for new sessions and chats are saved per provider. The CLI adds `--model` and `--effort` to `session create` and `chat new`, `settings model`, and per-role `--ROLE-model` and `--ROLE-effort` to `autonomous plan`. A model the CLI rejects fails the run with the CLI's message; AgentBridge never retries with another model. Plans approved before this change keep their digest.
- A failed Codex or Claude run now shows the reason the CLI gave, redacted and shortened, after its exit code.

## 0.16.3 — 2026-11-17

### Fixed

- Reopening the terminal of an interactive session failed for good after any commit in its workspace, with "The isolated workspace has changed. Create a new session to pin the new commit." An interactive session now opens as long as the session's pinned commit is still in the workspace's history, so commits made on top of it, on any branch, are fine. A workspace reset to history without the pinned commit is still refused, now with a message saying so, and a read-only session must still be exactly at its pinned commit.

## 0.16.2 — 2026-11-17

### Added

- Claude and local models now follow the repository's `AGENTS.md`, as Codex already did. AgentBridge passes the `AGENTS.md` at the root of the session's workspace, at the session's pinned commit, to Claude read-only, change and API runs, the native Claude terminal and local-model conversations. Only that file is read, up to 32 KiB; for a local model it is shortened or left out when it does not fit the context window. A copy that a provider edited in an isolated-change or terminal workspace is not used. An edit to `AGENTS.md` takes effect once it is committed and a new session is created. The activity log records whether it was included, its size and SHA-256, or why it was skipped.

## 0.16.1 — 2026-11-16

### Fixed

- A workspace data folder under `/private/tmp` or `/private/var` was saved through the `/tmp` or `/var` symbolic link, and the project-handoff store then refused it because it opens the folder without following links, so "Could not save session data…" came back after every refresh and could not be dismissed for good. The store now follows only the system `/private` link for such a folder and still refuses any other symbolic link in the path, including a `handoffs` folder that is itself a link. Reading a saved handoff also failed with "Project handoff file changed while it was being read.", because securing the file's permissions updates its change time even when they are already private; the read now checks the file against its state after that step. When loading a session's handoff fails, the App now reports that failure once for the session instead of after every refresh.
- After an autonomous workflow failed, was cancelled, timed out, was blocked or was interrupted, the status line still said it had finished. It now says how the run ended.
- The task list of an autonomous workflow showed tasks in their stored order, so a reviewer or implementer could appear before the research it depends on. Tasks are now shown after the tasks they depend on.
- The Skill review sheet showed the warning about MCP processes. A Skill now shows only that its content is instructions and that referenced scripts, hooks and installers are never run; MCP servers and Mac Control keep the full warning.
- The Planner's role card had one more line than its neighbour, which pushed the Researcher card down. Role cards in a row are now top-aligned and the same height.
- The usage caps hint said a missing cap means unlimited while the fields show 0. It now says 0 means no cap.

### Changed

- A run's duration limit is shown in minutes, or in seconds when it is not a whole number of minutes, in the same words on every step and in Traditional Chinese.
- A Mac Control row in Skills & MCP now names its target app and whether it observes or controls it.
- Project sessions in the sidebar now show their access mode and when they were created, so the sessions of one autonomous run can be told apart.

## 0.16.0 — 2026-11-15

### Changed

- A Claude change run with MCP servers now runs in the same Seatbelt sandbox as one without, and so do the AgentBridge MCP proxy and the servers it starts. The sandbox lets them read the proxy's tickets and the extension grants, and write only the proxy's receipts and private home beside the tickets; the tickets and grants stay read-only. A server can read its own folder and its pinned entry script, but not the rest of the home folder, so a server that needs other files there now fails to start, and the run fails with the proxy's error. A run that includes Mac Control is still not sandboxed, because the sandbox blocks the Apple events and app launches Mac Control needs.
- The proxy now checks its ticket against the grants without writing to them: it takes a shared lock and refuses, rather than repairs, loose file permissions. Path checks for tickets, receipts, MCP executables and pinned scripts open the folders on the way only to look names up in them, so they work under a folder the sandbox cannot read.
- Autonomous Workflow is now three steps: Goal, Review plan and Run, and the screen shows the step that matches the selected run. Step 1 has the repository, the goal, a three-line summary of roles, verification and limits, the required consent to share the exact diff with the reviewer (still off by default), and every other setting under Advanced settings with the same defaults and checks. The reasons Generate plan is unavailable are listed under the button. Fields that only apply to one choice, such as the custom verifier's path and the desktop control declaration, appear only then. The review leads with a summary and keeps long details in disclosures. Approve and start replaces the two buttons: it approves the shown digest and starts only if that approval went through; a run already approved but not started still shows Start approved workflow. Earlier runs are in a Runs menu, and New workflow returns to step 1.
- Skills & MCP is now one list with a row per Skill, MCP server and Mac Control preset, its status, and one button for its state: Test connection, Review and enable, Disable or Stop Control. Add imports a Skill (its ID, name and summary are filled in from the SKILL.md and can be edited), an MCP server or a Mac Control preset, whose setup now has its own sheet. The scope is one line that follows the selected project session, with the other choices and scope session creation under Change…. Enabling happens in a review sheet whose consent toggles are the confirmation, so the extra dialog after Enable is gone; testing and disabling still ask first, and Mac Control keeps its separate screenshot and input consents.
- The App no longer shows the inert legacy descriptor panel. Manage descriptors with `agentbridge extensions import`, `grant` and `revoke`; descriptors imported earlier are kept.

### Fixed

- A terminal task that failed could be reported as "The terminal task completed." SwiftTerm reads the ended process's status without checking that it got one, and macOS can report the end a moment before the status can be read; it then passed exit code 0 and left the ended process unreaped. AgentBridge now accepts a 0 only once the process has been reaped, and otherwise waits for the process itself and reports its real exit code. It showed most often for a command that could not be started (exit code 127), in about six of ten runs of the test for that case.

## 0.15.1 — 2026-11-13

### Added

- Terminal diagnostics in the macOS unified log (subsystems `org.agentbridge.app` and `org.agentbridge.cli`), to find out why a terminal process can outlive its panel after Cancel and close. The app logs each in-app terminal's start, close, cancellation, shell handover and end, and when it shows a hidden running terminal again, with the process IDs, process groups and names on that terminal or below its first process. The interactive helper logs its provider CLI's start, cancellation and end, and any other process still on the terminal then. No arguments, paths, environment, titles or terminal text are logged. The usage guides give the `log show` command.

### Fixed

- Cancel and close no longer leaves the panel waiting when the provider CLI ends normally just as you close. The shell it hands over to ignores SIGTERM, so AgentBridge sends SIGKILL, and it then called SwiftTerm's `terminate()` at once, which stops SwiftTerm watching for the exit; an exit not yet reported was lost and the panel never learned the terminal had ended. AgentBridge now waits for that exit report, and reports the end itself only when it has to close a terminal that still seems to run. Found with the new diagnostics, under load in about one in eight runs of the test for this case.

## 0.15.0 — 2026-11-13

### Changed

- In the native interactive terminal, quitting the provider CLI normally now leaves a shell in the same isolated workspace instead of ending the panel, with the CLI's last screen still above it. A failed or cancelled run ends the panel as before. The CLI runs inside a small `/bin/sh` wrapper that tells the app it has ended by setting a terminal title unique to that launch.
- Switching provider in a project and turning a chat into a project now also default to the native interactive terminal. A provider switch uses the mode under New session access mode instead of copying the previous session's mode, and the chat handoff offers the native interactive terminal (`agentbridge chat project preview --access interactive` on the CLI).
- New sessions default to the native interactive terminal instead of read-only. Local models and Claude API mode still allow only read-only; when you switch away from them, the default comes back unless you chose a mode yourself.
- The local shell's title reads "Local Terminal · isolated copy of" the repository name, since it opens in the session's isolated copy rather than the source repository.

### Added

- Chats can be removed. Right-click a chat and choose Remove Chat…, or run `agentbridge chat remove CHAT-ID --confirm`. The chat and its transcript are deleted; project sessions made from it and their shared memory are kept, and a running chat cannot be removed.
- Sessions can be removed. Right-click a session in either list and choose Remove Session…, or run `agentbridge session remove SESSION-ID`. AgentBridge first shows what removal deletes: files in the isolated workspace that differ from what the source repository has, ignored files and folders such as `.env`, and branches, tags, notes or stash entries whose commits exist only there. From the CLI, `--confirm` removes nothing when work would be lost unless `--discard-unsaved-work` is added too. Removal deletes the workspace and cannot be undone; the session's audit events and usage records are kept, so usage statistics still count it. Running sessions, sessions with a terminal open in their workspace and Claude sessions with an unreconciled API call cannot be removed, and nothing is deleted if the workspace changed after it was reviewed. The check reads the workspace with AgentBridge's own Git settings, so settings in the workspace's `.git` cannot make it run a program.

### Fixed

- A terminal process still running while no panel showed it is shown again when you open a terminal, instead of every open saying "Close the current app terminal first." with nothing to close. Removing a session also checks that process's workspace.
- Wildcards such as `*.swift` expand again in the local shell; it was started with filename expansion turned off.
- The in-app terminal can no longer get stuck with a spinner, an empty panel and a locked close button (reported after reopening Local Terminal following `exit`). A process that fails to start now ends the launch with a clear message. If an earlier terminal process is still running, AgentBridge shows that terminal again instead of a new one that cannot start; it never stops that process for you. The terminal view is moved back into the panel when SwiftUI replaces the panel's container. The close button waits for Control-C only while a started process is really running, so a launch with no process can always be closed.
- The status line shows the terminal task's real exit code. A shell ended with `exit 1` was reported as exit code 256, and a terminal that AgentBridge itself closed or cancelled was reported as exit code 15; the first now shows 1 and the second shows no code. A task ended by any other signal, such as a crash, shows the shell's 128 + signal number (for example 139 for a segmentation fault). In Traditional Chinese the exit code part of that message is now translated too.
- Opening the app on, or selecting, an isolated-changes project no longer shows "This session is already running in another window or terminal." The app's own background diff loads were blocking each other; now one runs at a time. If other work on the session, such as a CLI run, is using it, the shown diff stays until the next refresh instead of an alert.
- AgentBridge builds with Swift 6.3 (Xcode 26.6) again; the MCP proxy's private protocol state now declares its initializer explicitly.
- `.codex/ci.sh` clears the repository-scoped Git variables that a Git hook exports, and the token-usage test fixture ignores global Git configuration, templates and hooks, so the checks give the same result when run from a pre-commit hook.

### Documentation

- The architecture documents describe 0.15.0, including the Markdown handoff store and same-commit quick continuation. The README and usage guides no longer contain a machine-specific checkout path.

## 0.14.1 — 2026-11-11

### Fixed

- Added English and Traditional Chinese translations for project-handoff storage, migration, and context messages.
- Canonicalized affected test fixture temporary roots before passing them to secure stores; runtime symlink checks remain unchanged.

## 0.14.0 — 2026-11-11

### Added

- Project Conversations provide quota-independent quick continuation: switch providers without calling the source model or API. Done, Next step and suggested prompt are optional; blank fields receive conservative fallback text generated locally, without reading native TUI transcripts or asking either model. The redacted handoff is saved as Markdown for the same canonical repository and pinned commit, then AgentBridge switches to or creates a target session whose account allows shared memory. Managed AgentBridge App and CLI chats load the latest entry only with bound-account consent; the suggested prompt can fill a blank App composer for review and is never sent automatically. Native Codex and Claude TUI require manual copy and paste. Uncommitted files are not transferred between source and target session workspaces.

## 0.13.0 — 2026-11-10

### Added

- Project Conversations save each user-authored cross-provider handoff as a bounded, redacted Markdown history for the same canonical repository and pinned commit, then switch to or create a session for a target provider account that allows shared memory. Managed AgentBridge App and CLI chats load the latest entry only under bound-account memory consent; the suggested prompt fills only a blank App composer and is never sent automatically. Users can reveal the saved file or copy the latest entry for manual paste into native TUI. Native CLI TUI transcripts are not read. Clearing shared memory for a commit also clears its same-commit Markdown history; changing the workspace data root migrates the handoff files safely.

### Improved

- The brighter, higher-contrast terminal palette improves readability in both embedded and detached terminals.

## 0.12.6 — 2026-11-09

- Release record: build 20 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `053f88da-e5da-41a3-bddd-c2dcfe3b3f65`), stapled, and passed signature, Gatekeeper and ticket checks on the freshly extracted app. The app launched on arm64 and under Rosetta on x86_64 with build output moved aside. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `2b960e19f4edb6855faa973da0f0499901e5d8f026b95ed34271358091b2db25`. The app was not manually clicked through and has not been run on an Intel Mac.

### Fixed

- Claude's project-interactive CLI launch no longer disables native slash commands, so commands such as `/status` are handled by Claude Code. Codex continues to handle its own native interactive commands.
- The live terminal can open in a separate resizable window and return to the conversation without restarting the CLI. Project conversations can hide the settings sidebar to give the working area more room.

### Tests

- `.codex/ci.sh` passed: 357 tests with the native build system; 310 Core, 41 App, and 6 terminal-capture tests with `swiftbuild`. The Codex `/status`, terminal resize, detach, and return UI checks passed.

## 0.12.5 — 2026-11-09

- Release record: build 19 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `7518b9af-dcd3-4555-aaf1-989ba99c8ccd`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy, whose helper reports `AgentBridge 0.12.5`. That copy also started on arm64 and, under Rosetta, x86_64 with the build output moved aside. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `aebb88ee7781744a4e679e6cbc33ed246fc131fd0de93025be2a56d40a033542`. The App was not clicked through, and it has not been run on an Intel Mac.

### Added

- The App and its `agentbridge` helper are now Universal, so they run on Intel Macs as well as Apple silicon. The Intel build was started under Rosetta on Apple silicon; it has not been run on an Intel Mac.

### Fixed

- The App stopped with a fatal error at launch on any Mac without this repository's build folder, including other users' Macs. The App looked for its string tables through SwiftPM's `Bundle.module`, which only checks the top of the App and the build folder's absolute path, while packaging puts them in `Contents/Resources`. The App no longer uses `Bundle.module`, so a packaged App reads `Contents/Resources` and has no build folder path compiled in. Released 0.12.3 and 0.12.4 builds both have this fault.

### Tests

- New tests cover the packaged resource lookup, a packaged App with no resource bundle, the development lookup, and a source check that keeps `Bundle.module` out of the App. 356 tests pass under the native build system; under `swiftbuild`, 309 Core, 41 App and 6 terminal-capture tests pass.
- `scripts/verify-app-launch.sh` is a new release step. Before the delivery ZIP is made, it checks that both binaries are Universal, that no build folder path is compiled in and that the string tables are present, then moves the build output aside and starts the App on both architectures.

## 0.12.4 — 2026-11-08

- Release record: build 18 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `03db6719-3f60-4264-a291-0ded78fa33d8`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy, whose helper reports `AgentBridge 0.12.4`. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `fe8d3c413b0144a25831c903f6b62ce2f2c5bee912289a1302d00aff05e9bffe`. The signed App itself has not been launched or clicked through. The translation fixes were checked in an unsigned development build; the Skills and MCP confirmation dialogs and the error alert were not checked in the running App.

### Fixed

- In Traditional Chinese, dates and times, the autonomous workflow's limits and role names, task records, activity messages and the built-in account name showed in English. So did labels with a number in them, because their translations were keyed for text rather than integers.
- After changing the language, status lines stayed in the previous language. They now reset.

### Tests

- The translation checks now cover `Stepper` labels and require dates to use the app language. 352 tests pass under the native build system; under `swiftbuild`, 309 Core, 37 App and 6 terminal-capture tests pass.

## 0.12.3 — 2026-11-08

- Release record: build 17 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `82df45bc-61ba-427d-9939-e7b83cdee41b`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy, whose helper reports `AgentBridge 0.12.3`. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `0e20ef4c71a2efdc4029efc40ef70086e6d7dc02fe5ae80e7f9452d50fe628fb`. The signed App itself has not been launched or clicked through. The sheet and window fixes were checked in an unsigned development build; alerts, confirmation dialogs and the added status messages were not checked in the running App.

### Fixed

- In Traditional Chinese, more labels chosen by a condition showed in English: the Mac Control import buttons and hints, **Create Git Project** and **Link Existing Project**, the extension preview hint, the verification result, and the yes, no, confirmed and unknown values inside status lines.
- A task summary, name or ID that was exactly "yes", "no" or "pending" was shown translated, as if it were one of the App's own words. These values now use their own `value.` keys.
- In Traditional Chinese, sheets such as the Git handoff review showed most of their labels in English, because SwiftUI's language setting did not reach them. Each sheet now sets it.
- A new window could open at 980 by 732 points, smaller than the 1160 by 780 the main view needs, so both sides of the window were cut off. The window can no longer be smaller than the main view.
- In Traditional Chinese, alerts and confirmation dialogs could show in English, and 32 labels and status messages had no translation. Dialogs no longer depend on SwiftUI's language setting, and the missing entries are added.

### Tests

- The conditional-label check in `AppLocalizationTests` covered only `localized(...)`. It now reads the Swift source properly and also covers `localizedFormat(...)`, SwiftUI labels, interpolated values and subfolders. New tests require every sheet and dialog to use the app language and every single-literal label to have a translation. 348 tests pass under the native build system; under `swiftbuild`, 309 Core, 33 App and 6 terminal-capture tests pass.

## 0.12.2 — 2026-11-08

- Release record: build 16 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `faf39042-1de0-4864-868d-e4cce07cf419`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy, whose helper reports `AgentBridge 0.12.2`. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `c4f2177fdc8087f54f1574db6ee2508ec6d1144caa425083dfc0d813f1d529f5`. This record does not cover launching or clicking through the signed App.

### Fixed

- In Traditional Chinese, the terminal panel's **Close terminal**, **End the CLI, then close** and **Cancel and close** buttons, and the "yes" and "pending" values of an autonomous workflow's memory-summary line, showed in English. Each label is chosen by a condition inside `localized(...)`, which no check covered; a new test now reads every such label and requires a translation.

### Tests

- `AppLocalizationTests` now reads every label chosen inside `localized(...)` in the App and requires a Traditional Chinese translation for it. 339 tests pass under the native build system; under `swiftbuild`, 309 Core, 24 App and 6 terminal-capture tests pass.

## 0.12.1 — 2026-11-08

- Release record: build 15 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `8d2f093d-7833-487a-9595-e0bfaa6e6d8f`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy, whose helper reports `AgentBridge 0.12.1`. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `34243fa707395e77119f9c0b93edb1e3a384eebe1f852e2be2e621276c044d47`. The signed App itself has not been launched or clicked through.

### Upgrade notes

- The usage card now remembers the last `/usage` reading for each account. Recognized readings are saved as parsed fields only (percentages, reset times, capture time, source), never screen text, in private files under `usage-reports/` in the App's data folder. Delete that folder to forget them.
- `agentbridge usage-tui` in your own terminal now runs the provider's TUI behind a pass-through pseudo-terminal, so that its readings reach the App. Keys, Control-C, resizing and exit status behave as before. The App's own usage terminal passes `--in-app` and is unchanged.

### Added

- `agentbridge usage-tui` run in your own terminal now feeds the App's usage card. Claude reads that terminal directly, so nothing in between saw its screen. The command now starts the usage TUI on a pseudo-terminal it owns and passes every key and byte through unchanged, while replaying the output into a headless copy of the terminal. Whenever the copy shows recognized limits, it saves only the parsed report (percentages, reset times, capture time, source), never screen text, to a private file per account under `usage-reports/`. The App shows the newest report for the selected account, labelled as read in your terminal, and reports read in the App are saved the same way, so the card keeps the last reading after a restart. The App's own usage terminal passes `--in-app` and runs the TUI directly as before. Checked with Claude Code 2.1.311 in a 16-row terminal: the report was saved and shown on the card, Control-C still exits the TUI, a stopped command ends it, and the folder-trust entry is still purged.

### Fixed

- The usage card read nothing from Claude Code 2.1.311's `/usage` screen and showed "No recognized fields". The screen is taller than the in-app terminal, so the session and weekly limits scrolled off before they were read, and Claude draws many spaces by moving the cursor, which SwiftTerm renders as NUL, so even a visible "Current session" did not match its label. The capture now starts at the row that was on top when `/usage` was sent, keeps the newest rows within the same row and byte bounds, and reads skipped cells as spaces. Checked in the App against the live screen: Current session 86% and Current week (all models) 33%, with their reset times.
- The in-app terminal did not take the keyboard when it opened, so arrow keys and Enter went to the rest of the window until you clicked it, and clicking did not always help: once a TUI such as Claude Code turns on mouse reporting, SwiftTerm hands the click to the TUI and leaves the keyboard where it was. The terminal now takes the keyboard when it opens and whenever it is clicked. Found by testing the signed 0.12.0 App: the Claude usage terminal's folder-trust prompt ignored the arrow keys.

### Tests

- New `AgentBridgeTerminalCaptureTests` for reading the usage screen and the terminal recorder, and `ProviderUsageReportStoreTests` for the saved reports. 337 tests pass under the native build system; under `swiftbuild`, 309 Core, 22 App and 6 terminal-capture tests pass.

## 0.12.0 — 2026-11-08

- Release record: build 14 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `8bcedabd-8ee8-4ffe-920f-8222bf805f5d`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy, whose helper reports `AgentBridge 0.12.0`. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `b9b7f52748217a7f3db2fb2711a0d866aaaaab2f788da220236a9c55e3133b63`. The signed App itself has not been launched or clicked through.

### Upgrade notes

- A change run no longer sees shared memory or project handoffs unless its plan includes them. Select **Include shared memory in the change run** in the App, or pass `--with-memory` to `changes plan`. Plans saved earlier load without memory and keep their digest.
- Verification now runs in a fresh checkout inside a macOS sandbox. Build caches no longer carry over between runs, the home folder cannot be read, and network access stays on. macOS refuses nested sandboxes, so a verifier that starts its own sandbox must turn it off when `AGENTBRIDGE_VERIFICATION_SANDBOX` is set; `.codex/ci.sh` now does this for SwiftPM. A session pinned to an older commit keeps that commit's `.codex/ci.sh`. Verification is refused if `sandbox-exec` is unavailable.
- `.codex/ci.sh` runs as the default verification only when it is the executable file from the pinned commit. A changed script runs only as an approved custom verifier.
- Discussion turns now count toward the limit of three concurrent runs, except with a local model.

### Security

- Verification ran in the provider's workspace as your macOS user with no sandbox, so code a provider wrote could read your home folder, and a pass could depend on Git-ignored files that are not in the reviewed diff. It now runs in a throwaway checkout of the pinned commit plus the exact patch, under a Seatbelt profile that blocks the home folder, the data roots and the source repository. A verification that changes the checkout's diff fails.
- Claude change runs now run under a macOS sandbox too. Claude's edit tools decide for themselves which paths they may write; the OS now also limits them to the workspace and Claude's own folders, keeps the workspace's `.git` read-only, and blocks the rest of the home folder, the data roots and the source repository. Runs with MCP servers are not sandboxed yet. Codex change runs already use Codex's own sandbox.
- An isolated-change review no longer reads the workspace's own `.git`, which a provider or a terminal command can edit. Each session keeps a private copy of only its pinned commit under Application Support, and the diff, ignored-file list, restore actions, `.codex/ci.sh` check and verification checkout use it with a fresh index. A Git filter, an `info/exclude` entry, an index flag or a commit in the workspace can no longer hide an edit or run a program outside the sandbox. A folder in the workspace that is its own Git repository stops the review with a clear message. Older sessions get their private copy from the source repository on their first review.
- A change run that includes shared memory uses it only as approved: approval records the memory as it is then, and the run is refused if it changed.
- A provider or verification run, an MCP server the App or CLI started to inspect or test it, and a native TUI started from the CLI in a Terminal all kept running, with no timeout, after the App or CLI was crashed or killed, because AgentBridge enforces their timeouts itself. A small watchdog now ends them within a few seconds of AgentBridge stopping.

### Added

- Token monitoring. The usage dashboards and the new `agentbridge usage codex|claude|local [--profile PROFILE-ID]` command show the tokens Codex, Claude and local models reported for AgentBridge runs over the last 5 hours, 24 hours and 7 days and for the selected session, split into uncached input, cached input, cache write and output. Failed runs, interactive terminals and other apps are not counted.
- Per-account token limits for the last 5 hours, 24 hours and 7 days and the current session, under **AgentBridge Local Token Limits** in the usage panel, with the same 50%, 75%, 90% and 100% alerts as the run limits. They count all reported tokens in both subscription and API mode and are checked before each run, so the run that crosses a limit still finishes and the next one is refused.
- The review lists Git-ignored paths in the workspace, in the App and in `changes diff`. They are not in the patch or the digest, verification does not see them, and they do not reach your branch.
- Accepting or applying a diff with files that are not fully shown, meaning long or non-UTF-8 files, needs a separate confirmation bound to that exact diff: a checkbox in the App, or `--confirm-partial DIFF-DIGEST` in the CLI, with the digest printed by `changes diff`. Binary files need no confirmation.

### Changed

- An approved autonomous workflow now waits for a free run slot instead of failing when all three are in use. Runs started by hand still fail at once so you can choose what to stop.
- Applying to a local branch no longer requires the source repository's `HEAD` to still be the session's base commit, only that the commit still exists. The branch starts at that commit in its own worktree, as before.

### Fixed

- One file could stop a whole session being reviewed, accepted or applied. A file whose diff is over 1 MiB, such as a regenerated lockfile, or a text file that is not UTF-8, such as Big5, made the diff fail. Long diffs are now hidden with a note and non-UTF-8 text is shown with replacement characters; both stay complete in the patch that is verified, exported and applied. A combined diff over 10 MiB is still refused.
- The App showed English instead of Traditional Chinese on macOS 27, where bundle lookups are case-sensitive. The `.lproj` folder is now found regardless of case.
- A session left marked running by a process that crashed or was killed stayed that way and blocked changing the data root. It is now marked failed.
- The Claude usage terminal failed to start, because Claude Code 2.1.311 refuses `--no-session-persistence` outside `--print`. It now starts without it, and when it closes AgentBridge runs `claude purge --yes` for its one-time folder, which removes the trust entry that accepting Claude's folder prompt leaves in `.claude.json`, along with any transcript.

### Tests

- `.codex/ci.sh` builds and tests under both SwiftPM build systems, native and `swiftbuild`, because they lay out resources differently; 328 tests pass under the native one and 306 under `swiftbuild`.

## 0.11.2 — 2026-11-05

- Release record: build 13 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `9b0fdbf7-8647-43e2-a646-b81539621a8c`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `34ed645c1573803ca75b2dd80dec000f50dfb4e226097d384ee4095cccf7aa70`. The signed build itself has not been launched or clicked through.

- Fixed: AgentBridge stopped working once its data files filled up. The session index only ever grew (each save appended a whole record) and had a 10 MiB limit, so after about 21,400 saves no session could be saved, including new ones, and nothing said how to recover. The index is now compacted to one line per session (atomically) once it passes 2 MiB, so it cannot reach its limit. A session's audit file, which could fill with long run outputs and then fail a run after the provider had already answered, now trims the text of older `run.output` events instead; every event is kept because the local usage counters read their kinds and times, and the newest output stays complete.
- Faster: looking up one session no longer parses the whole index each time (about 170 ms with 20,000 records, and a run looked sessions up eight times), and the App's two-second refresh no longer re-decodes the selected session's audit file when it has not changed. Both reuse their decoded data until the file changes, including when another process changes it.
- Fixed: the three-run limit also counted short operations. While three runs were in progress, viewing a diff, approving a plan, accepting changes, restoring or exporting failed with "Up to 3 tasks can run at once", and the App's two-second refresh, which asks for the selected session's diff, raised that error repeatedly. Only provider runs (read-only, change and verification) take a slot now. This was introduced with the limit in 0.11.1.
- Fixed: showing English text that has no translation cost tens of milliseconds a call, because every call sorted and scanned all the table keys. Text without Chinese in it now returns immediately, and the keys are sorted once. Older stored Chinese text is translated as before.
- Code structure (no behaviour change): `runChanges` reuses the extension check that `runReadOnly` already had and lost three steps to helper functions (211 to 177 lines; the prompt text is byte-for-byte identical), and the custom verification command check moved out of `runVerification`.

## 0.11.1 — 2026-11-05

- Release record: build 12 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `4fa3a5d3-d4b2-4511-8697-7621642ab588`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `68c5e5f1540457576e60d435b66260455a6e92e61a0548eb59f91ec92473e889`. The signed build itself has not been launched or clicked through.

- Code structure (no behaviour change): the largest types in `ActiveExtensionRuntime`, `AutonomousOrchestration`, `ProviderAdapters`, `ActiveExtensionsView` and `DiscussionChatView` moved into files of their own; `runReadOnly` lost four self-contained steps to helper functions (269 to 218 lines); and the long `switch` functions in the CLI now call one function per subcommand (the longest went from 244 to 135 lines). 137 CLI invocations across every command group were compared against the previous build with identical output and exit codes.
- A new test fails when a Core message is added without a Traditional Chinese translation. 513 existing English messages without one (mostly store integrity checks) are frozen in `Tests/AgentBridgeCoreTests/Fixtures/untranslated-core-messages.txt`, so the list can only shrink; regenerate it with `UPDATE_L10N_BASELINE=1`.
- The version and build number are now written once, in `AppVersion.swift`; the CLI reports it and `scripts/package-app.sh` reads it for the app's Info.plist. The CLI source is split into one file per command group (a pure move).
- The CLI compatibility check now probes every flag the provider adapters pass (it covered 22 of 33; the 13 it missed included `--resume`, `--session-id`, `--mcp-config`, `--ephemeral` and `--skip-git-repo-check`), and a test fails if an adapter starts passing a flag the check does not know about. The App shows the result as a warning under the CLI paths when a CLI is older than the verified version or no longer lists a flag AgentBridge needs. `--max-turns` (paid Claude API path) is not advertised by `claude --help`, so whether it is still accepted cannot be probed.
- The limit of three concurrent runs now lives in Core and holds across the App, the CLI and autonomous workflows. Each run takes one of three slot lock files in the private root besides its session lease, so a crashed run frees its slot. Previously only the App enforced it and CLI runs did not count. A fourth run is refused with a clear message.
- The App no longer reads its data on the main thread every two seconds. The periodic refresh now loads sessions, audit events, discussions and the rest in the background and applies the result on the main thread, which went from about 122 ms to about 2 ms per refresh with 1,500 sessions and 20,000 events. A synchronous refresh that runs meanwhile discards an older background result. Shared-memory snapshots and handoffs are now Equatable, so reloading them unchanged no longer notifies the views.
- Added `AgentBridgeAppTests`: the App had no tests. It covers the localization display logic (including a round trip of every Traditional Chinese table entry) and the refresh behaviour.
- Every child process AgentBridge starts (git, the provider CLIs, verification scripts) no longer waits an extra 0.75 s after it exits. The runner waited out its process-group cleanup grace period even when nothing else was left in the group; it now skips the wait when only the exited leader remains, and still cleans up stray descendants. This speeds up viewing diffs, applying changes and verification, and cuts the full test suite from about 737 s to about 30 s.

## 0.11.0 — 2026-11-05

- Fixed the main window header overlapping the window buttons and showing the title twice: the system title bar is hidden and the header now leaves room under the window buttons. Build 10 had this problem; build 11 supersedes it.

- Release record: build 11 was signed with Developer ID Application (hardened runtime), accepted by Apple notarization (submission `1c727b40-f4a9-44fa-bb09-7bed5f6cf584`), stapled, and passed signature, Gatekeeper and staple checks on a freshly extracted copy. Delivery ZIP `build/AgentBridge-notarized.zip` has SHA-256 `31dd57c26129a8d7387eeb649dc3c34732e61efe4ba70db5247935fabc0aca70`. Build 10 (submission `dc69a199-e249-4d9c-b7e3-d0664ffdef7e`) was also notarized but is superseded because of the header overlap fixed below. The unsigned development build of the same code was confirmed to fix the overlap; the signed build itself has not been launched.

- Core, CLI and App messages are now written in English instead of Traditional Chinese. The App shows Traditional Chinese through `zh-Hant.lproj`, matching whole sentences or whole-sentence templates (captured values are translated in turn) instead of replacing fragments inside a sentence. Audit events saved before this change stay readable in English through `en.lproj/Legacy.strings`. **The CLI now prints English only**; it previously printed Chinese. A test fails if Chinese text reappears in Core sources.
- `agentbridge doctor` now prints each provider CLI's version against the one AgentBridge was last verified with (Claude Code 2.1.311, Codex 0.166.0) and warns when a flag AgentBridge passes no longer appears in the CLI's help. The check is advisory and never blocks a run.
- Added `agentbridge memory relink-candidates` and `memory relink SESSION-ID KEY --confirm` for repositories that were moved or renamed: shared memory stored for the same commit under a path that no longer exists can be copied into the session's memory. Nothing is linked automatically, the original is left unchanged, a non-empty memory is never merged into, and a second clone is not offered because its old path still exists.
- The model rule in AGENTS.md is now split by vendor: OpenAI/Codex agents keep GPT-6 Luna Max, Claude agents use Opus 5.5, and local-model agents have no required model.
- A Claude API session can now make several paid calls, each with its own reservation, so the work-session USD cap counts every call in the session instead of only ever covering one. Manual settlement by session settles that session's unresolved call.
- Added **Use reserved amount** in the App and `budget reconcile --settle-at-reserved` in the CLI to settle an unconfirmed API call conservatively at its full reservation when the bill is not available yet. The blocked-call message now says where to settle, and the App and CLI show the amount a paid call reserves before it runs.
- The App and CLI warn when the workspace-data root is inside iCloud Drive, Dropbox, OneDrive, Google Drive or Box, because its transcripts, memory and workspace copies would leave the Mac and file locks only coordinate one Mac.
- A root change now repoints all sessions in one write, and selecting the same root again finishes a change that stopped before every session was repointed.

- Moved extension policy grants and active-extension execution consent from the selected workspace folder to private Application Support, importing a valid legacy document once without modifying the legacy copy.
- Workspace-root changes now carry task-board records, stopping without overwriting when a destination task differs.
- Rejected new workspace roots placed inside discussion, task-board, or legacy extension folders of a current or prior root.
- Legacy extension imports now read the old folder without creating lock files or changing permissions there.
- Added English translations for 272 previously untranslated Core messages, mainly discussions, local models and workspace operations, plus a test that fails when a new Chinese Core message lacks an English entry.
- Fixed English message display capitalizing status words inside translated sentences.
- Consolidated eight hand-written store locks into one shared lock helper, so every store now retries interrupted lock waits, opens lock files close-on-exec, and requires an owner-only, single-link regular lock file. File locations and formats are unchanged.
- Merged the Claude API monthly ledger and the day/session ledger into one ledger per account, so each paid call is reserved and settled once against all three caps. Existing records are imported once by session and the earlier files are left unchanged; manual settlement no longer reports a separate status for each ledger.

## 0.10.0 — 2026-11-03

- Added the MIT License and project copyright notice, included in packaged Apps alongside the existing third-party notices.

- Added an explicit Local provider for Ollama and OpenAI-compatible loopback model servers, with model discovery, streaming, cancellation and separate local usage.
- Added readable context compression and previews, preserving the complete current request, attributed protected passages and recent verbatim history, with safe refusal when protected content cannot fit.
- Kept local model requests independent of cloud API credentials, subscriptions and paid fallback; unsupported local tool/edit workflows remain unavailable.
- Added separate English and Traditional Chinese local-model setup and context design documentation.

## 0.9.0 — 2026-11-02

- Added project-independent discussion chats before Git selection, with persistent redacted transcripts, account-bound subscription calls and consent-aware context sharing.
- Added reviewed context handoffs to create a new local Git project or link an existing repository while preserving the original chat.
- Made Chats the default app entry and added CLI chat operations and separate English/Traditional Chinese guidance.

## 0.8.0 — 2026-11-02

- Added a subscription-only autonomous planner and dependency scheduler with explicit role accounts, digest-bound plan approval, bounded concurrency and repair, exact-diff review, optional approved verification, persistent status and cancellation.
- Kept project memory available through a consent-aware frozen context, with explicit dependency sharing and an optional bounded result summary; no provider or account switch bypasses sharing consent.
- Added actual Skill instruction snapshots and installed local stdio MCP activation, separate from legacy metadata grants. Per-run proxy tickets, exact tool filtering, revocation, execution limits and minimal child environments control MCP use without changing global provider settings.
- Added a Mac Control preset with target-App restrictions, separate Observe/Control and screen/input consent, readiness checks and Stop Control. Screen capture includes the full main display; macOS permissions remain manual.
- Added dedicated Autonomous Workflow and Skills & MCP app views, CLI operations and separate English and Traditional Chinese design/use documentation. No automatic commit, push, merge, API fallback, package installation or Skill script execution was added.

## 0.7.0 — 2026-11-01

- Added a resumable first-use setup wizard with language and provider selection, a required workspace-data folder, optional CLI-path and subscription-login checks, per-account shared-memory consent, local usage settings, and an honest readiness summary.
- Added a Settings Wizard entry for existing installations; opening it does not change saved provider, usage mode, CLI paths, or account memory consent.
- Kept official CLI subscription login as the setup path. The wizard does not install CLIs, collect API keys, make automatic model requests, or activate paid API usage; sign-in and status checks run only after an explicit action.
- Added a wizard sign-in terminal while retaining the main app's inline conversation terminal.

## 0.6.1 — 2026-10-29

- Apply the exact diff bytes whose verification digest was checked, bound to the session's base commit and successful verification state.
- Keep plan approval and change runs disabled while the editable plan differs from its saved, normalized form; show a clear save-before-review state.
- Read imported extension descriptors through one bounded file-descriptor reader shared by the App and CLI, rejecting links, special files, oversize input, and size changes during reads.

## 0.6.0 — 2026-10-27

- Added subscription-only isolated change sessions with reviewable plan approval, full file diffs, per-file restore, patch export, and verified accept/apply to a named local branch.
- Added explicit user-started verification in the isolated workspace using `.codex/ci.sh` by default or an approved custom executable plus argv; results include exit status and duration.
- Added a redacted activity timeline and persistent task board for actually launched operations, with bounded concurrency across different sessions and per-session cancellation.
- Added explicit selected-turn/note memory handoffs between commits in the same canonical repository; target prompts include matching handoffs as provenance-bearing, untrusted JSON under a 16 KiB limit.
- Added inert Skills/MCP descriptor import and per-project permission metadata. Import and grants do not activate provider extensions or execute scripts.
- Updated the English and Traditional Chinese app labels and operator documentation for the safe change, verification, task, memory handoff, and extension-policy workflows.

## 0.5.0 — 2026-10-27

- Added a first-use workspace data-root picker, a change-root control, and shared App/CLI root configuration.
- Moved isolated workspaces and shared memory under the selected user root while keeping settings, credentials, usage ledgers, and audit/session metadata in Application Support.
- Added safe additive migration of existing workspaces and memory, preserving old copies and refusing conflicting destination data.
- Added `agentbridge workspace show` and `agentbridge workspace set /absolute/path/to/root`.
- Refused workspace data roots inside Git repositories, including linked worktrees.

## 0.4.0 — 2026-10-27

- Made English the default app language and added bundled English and Traditional Chinese UI localization with a persisted in-app language picker.
- Updated the app package to include and resolve both localization resource sets.

## 0.3.0 — 2026-10-26

- Added provider usage reporting and local usage controls, plus bilingual documentation and the app icon.

## 0.2.0 — 2026-10-26

- Added provider account profiles with isolated CLI configuration directories and in-app interactive login.
- Added shared App chat memory keyed by canonical repository path and committed snapshot, including opt-in sharing for additional accounts and manual terminal handoff notes.
- Added an embedded SwiftTerm terminal for Codex and Claude interactive sessions, account login, and local PTY checks.
- Added provider/account-aware session switching and plan reporting only when the official CLI exposes it.
- Updated CI and app packaging to pin and bundle SwiftTerm resources and license using project-local SwiftPM caches.

## 0.1.0 — 2026-10-25

- Initial standalone macOS Swift package with a shared core, command-line tool, and SwiftUI app.
- Added isolated committed Git snapshots, subscription-only credential checks, bounded no-shell process execution, cancellation, private JSONL session/audit storage, and output redaction.
- Added read-only Codex and Claude runs plus manually approved Claude interactive sessions.
- Added explicit Claude API runs with a per-run provider limit and shared US$140 UTC-month local budget ledger; API mode remains opt-in and is not exercised by development checks.
