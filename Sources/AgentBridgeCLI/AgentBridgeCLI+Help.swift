import Darwin
import Foundation
import AgentBridgeCore

extension AgentBridgeCLI {
    static func printHelp() {
        print("""
        AgentBridge \(version) — session management for macOS Codex / Claude CLI and Local models

        Commands:
          agentbridge workspace show
          agentbridge workspace set /absolute/path/to/root
          agentbridge chat help
          agentbridge version [--check-updates]
          agentbridge doctor
          agentbridge local settings
          agentbridge local configure --backend ollama|openai-compatible --endpoint URL --model NAME [--context-window TOKENS] [--max-output TOKENS] [--reasoning-effort default|LEVEL] [--keep-alive MINUTES|forever|default]
          agentbridge local models|test
          agentbridge local context [--apply]
          agentbridge local preview discussion CHAT-ID|project SESSION-ID < prompt.txt
          agentbridge local helper show|on|off [--commit-text] [--explain-failure] [--handoff] [--change-summary]
          agentbridge local setup-check
          agentbridge local pull MODEL --confirm
          agentbridge settings show
          agentbridge settings usage subscription|api
          agentbridge settings binary codex|claude /absolute/path/to/cli|auto
          agentbridge settings model codex|claude [--model NAME] [--effort LEVEL]
          agentbridge profiles list [codex|claude|local]
          agentbridge profiles create --provider codex|claude|local --name NAME [--share-memory] (shared memory is on by default)
          agentbridge profiles select --provider codex|claude|local PROFILE-ID
          agentbridge profiles memory PROFILE-ID on|off
          agentbridge profile-login PROFILE-ID
          agentbridge session create --provider codex|claude|local --repo PATH [--interactive|--changes] [--model NAME] [--effort LEVEL]
          agentbridge session create --like SESSION-ID [--model NAME] [--effort LEVEL] [--latest-commit] [--profile PROFILE-ID]
          agentbridge session remove SESSION-ID [--confirm [--discard-unsaved-work]]
          agentbridge sessions [--provider codex|claude|local] [--status created|running|completed|failed|cancelled] [--mode read-only|changes|interactive] [--repo PATH]
          agentbridge run SESSION-ID [--image PATH ...] [--api-budget USD --confirm-api-spend --api-key-env ANTHROPIC_API_KEY]
          agentbridge changes issue SESSION-ID NUMBER|URL [--comments]
          agentbridge changes draft SESSION-ID [--image PATH ...] [--json] < request.txt
          agentbridge changes plan SESSION-ID --title TITLE --summary SUMMARY --step STEP [--step STEP ...] [--with-memory]
          agentbridge changes approve SESSION-ID PLAN-ID REVIEW-DIGEST
          agentbridge changes run SESSION-ID PLAN-ID REVIEW-DIGEST [--image PATH ...] < prompt.txt
          agentbridge changes run SESSION-ID PLAN-ID REVIEW-DIGEST --file PATH [--file PATH ...] [--new-file PATH ...] [--image PATH ...] [--preview] < request.txt
          agentbridge changes fix SESSION-ID [--file PATH ...] [--new-file PATH ...] [--command LABEL] [--exit-code N] [--note TEXT] < verification-output.txt
          agentbridge changes diff|restore|restore-all|export|verify|accept|apply ...
          agentbridge changes pr SESSION-ID [--remote NAME] [--base BRANCH] [--title TEXT] [--body-file PATH] [--message-file PATH] [--no-draft] [--draft-text-with-local [--preview]] [--confirm]
          agentbridge changes pr SESSION-ID --update [--message-file PATH] [--confirm-partial DIFF-DIGEST] [--confirm]
          agentbridge changes checks SESSION-ID [--failed-log]
          agentbridge changes explain SESSION-ID [--exit-code N] [--command LABEL] [--preview] < verification-output.txt
          agentbridge changes summarize SESSION-ID [--preview]
          agentbridge tasks [SESSION-ID]
          agentbridge autonomous plan --source REPOSITORY --planner PROVIDER:PROFILE-ID --researcher PROVIDER:PROFILE-ID --implementer PROVIDER:PROFILE-ID --reviewer PROVIDER:PROFILE-ID --share-diff-with-reviewer [--desktop-control-scope TEXT --confirm-desktop-separate-from-git] [--save-summary-to-memory --memory-destination PROFILE-ID] [--verification none|projectCI|custom] [--ROLE-model NAME] [--ROLE-effort LEVEL] < goal.txt
          agentbridge autonomous approve RUN-ID --digest PLAN-DIGEST --confirm
          agentbridge autonomous run RUN-ID --digest PLAN-DIGEST
          agentbridge autonomous status [RUN-ID] --json
          agentbridge autonomous cancel RUN-ID --confirm
          agentbridge extensions list|import|grant|revoke ...
          agentbridge extensions runtime list [--json]
          agentbridge extensions runtime import-skill /path/to/SKILL.md --id ID --name NAME [--version VERSION] [--summary SUMMARY]
          agentbridge extensions runtime import-mcp /path/to/mcp-runtime.json
          agentbridge extensions runtime test EXTENSION-ID --confirm-start
          agentbridge extensions runtime inspect SESSION-ID EXTENSION-ID
          agentbridge extensions runtime enable SESSION-ID EXTENSION-ID --digest REVIEW-DIGEST --confirm-execution [--confirm-screen-capture] [--confirm-input-control]
          agentbridge extensions runtime disable SESSION-ID EXTENSION-ID --confirm
          agentbridge extensions runtime status SESSION-ID
          agentbridge extensions runtime mac-control-status --target APP-BUNDLE-ID [--mode observe|control]
          agentbridge extensions runtime mac-control-import --target APP-BUNDLE-ID [--mode observe|control] --confirm-import
          agentbridge extensions runtime mac-control-test --target APP-BUNDLE-ID --confirm-start
          agentbridge extensions runtime mac-control-stop SESSION-ID EXTENSION-ID --confirm
          agentbridge interactive SESSION-ID [--profile PROFILE-ID]
          agentbridge usage-tui --provider codex|claude --profile PROFILE-ID
          agentbridge memory show SESSION-ID
          agentbridge memory notes SESSION-ID < notes.txt
          agentbridge memory clear SESSION-ID --confirm
          agentbridge memory handoffs SESSION-ID
          agentbridge memory carry-forward SOURCE-SESSION TARGET-SESSION [--turn TURN-ID ...] [--notes]
          agentbridge cancel SESSION-ID
          agentbridge events SESSION-ID
          agentbridge usage codex|claude|local [--profile PROFILE-ID]
          agentbridge budget
          agentbridge budget reconcile SESSION-ID --profile PROFILE-ID --actual-usd USD --confirm
          agentbridge budget reconcile SESSION-ID --profile PROFILE-ID --settle-at-reserved --confirm

        `run` reads up to 256 KiB of prompt text from standard input and never puts the prompt in process arguments or the audit file.
        Local models support read-only chat and plan-approved isolated changes. Local change sessions send only the approved plan, your request, selected files and explicitly named new paths to the loopback model; the model receives no tools. Local sessions offer no autonomy, interactive Terminal, Skills or MCP. Local uses no API key, no official CLI sign-in and no cloud fallback.
        `autonomous plan` immediately starts one real planning request to the official CLI subscription model; the goal is read from standard input, up to 8,000 bytes. Every role and the planner must name a provider and a profile UUID explicitly, for example `--planner codex:00000000-0000-0000-0000-000000000001`. Claude API mode is not used for autonomous workflows. `--planner-model`, `--researcher-model`, `--implementer-model` and `--reviewer-model`, with the matching `--ROLE-effort`, choose each role's model and reasoning effort; a role without them uses the CLI default, not the saved defaults, and the plan digest covers what is set.
        The plan command saves an immutable plan that is not yet approved. Review the roles, extensions, file scope, limits and verification settings in full, then approve with `autonomous approve RUN-ID --digest PLAN-DIGEST --confirm`; a single approval covers only the revision rounds and verification in that plan. Running requires the exact same `--digest` again. `status --json` lets automation read session progress, review results and verification status; an interrupted run is never replayed automatically.
        Sharing output across accounts needs both the source and the receiving profile to allow shared memory. By default the content of a dependency task is not handed to the next role; the exact implementation diff always needs an explicit `--share-diff-with-reviewer`, and both the implementer and reviewer profiles must agree to shared memory.
        To use Mac Control in Control mode, the plan command must include `--desktop-control-scope` and `--confirm-desktop-separate-from-git`; only the implementer role can select Control. Both are included in the immutable plan digest.
        `--save-summary-to-memory --memory-destination PROFILE-ID` is a separate explicit consent; the destination profile must be an account bound to this plan that allows shared memory. Without it, no result summary is saved.
        Example: `agentbridge autonomous plan --source /work/repo --planner codex:00000000-0000-0000-0000-000000000001 --researcher claude:00000000-0000-0000-0000-000000000002 --implementer codex:00000000-0000-0000-0000-000000000001 --reviewer claude:00000000-0000-0000-0000-000000000002 --share-diff-with-reviewer --verification projectCI < goal.txt`
        `autonomous status --json` only prints the run state AgentBridge saved; it does not call a model or resume interrupted work.
        `budget reconcile` only settles a stopped Claude API session by hand: check the Anthropic bill first, then enter the actual dollar amount and pass `--confirm` explicitly. It does not call the provider, and retrying with the same amount is safe. If the bill is not shown yet, use `--settle-at-reserved` to settle conservatively at the full reserved amount; it cannot be changed to another amount afterwards.
        API mode needs `usage api` selected first, and each run must supply a limit, an environment variable name and an explicit confirmation.
        usage-tui starts the native CLI only when the selected provider account uses a subscription sign-in; after sign-in finishes and an input prompt appears, the App's fixed button sends /usage. This screen is not parsed or stored by AgentBridge.
        Custom accounts have their own provider config folders; create the profile, then run profile-login in an interactive Terminal.
        `session create --interactive` creates an isolated Codex or Claude Terminal workspace, still subject to manual approval and the bound account.
        `session create --model NAME --effort LEVEL` binds a Codex or Claude model and reasoning effort to the new session, like its account; without them the defaults from `settings model` apply, and an empty value means the CLI default. The model name is passed to the CLI as is: letters, digits and . - _ : / @ [ ], up to 128 bytes, not starting with -. Codex effort levels: \(ProviderModelOptions.effortLevels(for: .codex).joined(separator: ", ")); Claude: \(ProviderModelOptions.effortLevels(for: .claude).joined(separator: ", ")). If the CLI rejects the model, the run fails with the CLI's error; AgentBridge never retries with another model. The usage terminal never sets a model, and local models keep their own model setting.
        `sessions` lists every session; `--provider`, `--status`, `--mode` and `--repo` show only the sessions that match all the options given, using the same rules as the App's session filter. `--repo` compares the source repository path after resolving symbolic links.
        `session create --like SESSION-ID` creates a new session with the source session's provider, repository and access mode, to try another model or account on the same task. The source may be removed, cancelled or failed. It keeps the source's account, model and effort unless `--profile` (an account of the same provider), `--model` or `--effort` is given; an empty value means the CLI default. It pins the source's commit, or the source repository's current HEAD with `--latest-commit`. `--provider`, `--repo`, `--changes` and `--interactive` cannot be combined with it. An isolated-changes source's plan is saved on the new session unapproved and must be approved again; approvals, verification results, changes, provider sessions and enabled extensions are never copied.
        `session create --changes` creates an isolated-changes session (including for Local, which does not use the subscription/API mode); save and review a plan, then retype its digest in the approve command before anything can run.
        `version --check-updates` asks GitHub once for the latest AgentBridge release and prints whether this build is older, with the release notes and page. It sends no sign-in and nothing about you, and it downloads and installs nothing. Nothing checks for updates by itself.
        `changes issue` reads one GitHub issue, once, with `gh` and prints it as a quoted block for `changes draft`; a number means an issue of the session's repository on GitHub, and `--comments` adds the newest comments that fit. Notes about it go to standard error, so `(echo "Fix this."; agentbridge changes issue SESSION-ID 12) | agentbridge changes draft SESSION-ID` works, but read the text first: other people wrote it. Secrets of known forms are redacted, and `@name` in it never names a project file. Pull request numbers are refused. Nothing is sent to a model, saved, or changed on GitHub.
        `changes draft` reads up to 8,000 bytes describing what should change from standard input and sends one real read-only request to the session's provider in its isolated workspace, then prints the drafted title, summary and steps (`--json` prints them as JSON). It counts as a run like any other, uses no shared memory and saves nothing; to save the plan, pass the edited text to `changes plan`.
        `run`, `changes draft` and `changes run` take up to four `--image PATH` options (PNG, JPEG, GIF or WebP, at most 3.75 MB each). An image goes with that one request and is not kept; a local model must be able to read images. In these requests `@path`, or `@"path with spaces"`, names a project file: Codex and Claude are told to read it, a local conversation gets its text, and a Local change run adds it to the selected files. Text that matches no file is left as it is.
        `changes run` keeps its Codex/Claude form unchanged. For Local, repeat `--file PATH` for every complete file to send, optionally name `--new-file PATH` entries, and pipe a request of up to 8,000 bytes; `--preview` reports the byte budget and selected-file sizes without contacting the model. `changes fix SESSION-ID` reads failed verification output (up to 2 MiB) from standard input, accepts optional `--note TEXT`, and sends the current changed files plus any additional selected files through the same strict patch path. Each Local run still requires an approved plan and a fresh diff review and verification.
        `changes verify` runs .codex/ci.sh only when you call it explicitly. Custom verification needs `--approve-custom` and passes separate argv values with repeated `--arg`; nothing goes through a shell.
        `changes accept` and `changes apply` both require the current diff to be verified successfully. If `changes diff` reports files that are not fully shown, review them with `changes export`, then pass `--confirm-partial` with the digest it prints. Apply only creates an uncommitted isolated worktree on a local branch and refuses if the source base differs; it never commits, pushes or merges.
        `changes pr` works on the worktree that `changes apply` created. Without `--confirm` it prints the branch, the remotes and their URLs, the base branch (the remote's default unless `--base`), the files, the commit message and the pull request title and body, and changes nothing. With `--confirm` it commits the verified files in that worktree with your Git identity, pushes the branch without force (never to the base or the remote's default branch) and opens a draft pull request with the GitHub CLI (`--no-draft` for a ready one); your code leaves this Mac, and nothing is merged. It refuses if the worktree no longer matches the verified diff, and needs `gh` installed and signed in (`gh auth login`). A failed step can be retried with the same command; finished steps are not repeated. Git and gh run with your own Git config, SSH agent and gh sign-in; hooks never run. No model is called unless `--draft-text-with-local` is given.
        `changes pr --update` puts newly verified changes on the branch of the pull request that is already open, as one new commit on top of the last one. Without `--confirm` it prints the pull request, the branch and remote, the files changed since the last pushed commit and the commit message, and changes nothing. With `--confirm` it commits and pushes without force. It refuses, and says why, if the pull request is merged or closed, the remote branch has commits AgentBridge did not make, the worktree was edited or moved, or there is nothing new. If the push fails, the same command continues with it without a second commit. To open another pull request instead, use `changes apply` with a new branch.
        `changes checks` reads the CI results of the pull request that `changes pr` opened, once, with `gh`, and prints its state and each check. `--failed-log` adds the part of each failed GitHub Actions log that says what went wrong, with secrets of known forms redacted; it comes from CI and may contain other people's text. Nothing is run, saved, sent to a model or pushed. The exit code is 0 when the results could be read, whatever they are.
        `local helper` shows or switches the local model helper, which lets the configured loopback model draft text for Codex and Claude work: `on`/`off` alone switch the helper (turning it on runs the Local connection test first), and with task flags switch those tasks. All are off by default. Turning a task on is the consent for its requests; they do not need shared-memory consent, because they go only to the loopback model and nothing they send or return is written to shared memory, project memory, handoff files or provider history. Each request counts against the Local limits, and every answer is a draft that is never applied, saved or sent.
        `changes pr --draft-text-with-local` asks the local model for the commit message and pull request title and description before printing the preview; `--preview` with it prints what would be sent instead. A draft is never combined with `--confirm`: save the text you want and confirm with `--message-file`, `--body-file` and `--title`. If the helper is off, the model cannot be reached, times out or answers in the wrong format, the proposed text is kept and the reason is printed.
        `changes explain` reads a failed verification's output from standard input (AgentBridge does not keep it) and prints the local model's explanation and files to check; `changes summarize` prints its summary of the session's diff and things to check. Both are opinions, never saved. `--preview` prints what would be sent, with byte counts and what was left out to fit the Local context window, and sends nothing.
        `local setup-check` shows whether Ollama is installed and running at the Ollama endpoint and recommends a code model for this Mac's memory. `local pull MODEL --confirm` runs `ollama pull MODEL` (no shell) with progress, then saves the model as the Local model and tests the connection. AgentBridge never installs Ollama or downloads a model without that command.
        `local configure --keep-alive` sets how long Ollama keeps the model loaded after each request: a number of minutes (1–10080), `forever` to keep it loaded until Ollama stops, or `default` for Ollama's own 5 minutes. A loaded model answers sooner and keeps its prompt cache, but holds its memory while idle. It is sent to Ollama only.
        `local configure --reasoning-effort default|LEVEL` chooses a request-level reasoning effort for OpenAI-compatible local servers; `default` omits the override. `local context` reports llama.cpp chat-template levels when available. Without that capability report, use Server default or a carefully checked value; an unsupported value can be ignored or rejected. Ollama's native request does not receive a reasoning-effort field.
        `memory carry-forward` copies only the explicitly selected App memory turns/notes to another commit of the same repository and requires the target's bound account to allow shared memory; native TUI conversations are not imported.
        The older `extensions import` reads inert metadata JSON only. Those older grants never enable a Skill or MCP. `runtime import-skill` snapshots at most 64 KiB of SKILL.md instruction text; `runtime import-mcp` reads a bounded JSON manifest with an absolute `command`, a separate `args` array and `allowedTools`, and starts no process.
        `runtime test` needs `--confirm-start` and starts the selected MCP with the current macOS user's permissions, running only initialize and tools/list; it never calls an MCP tool or a model. The allowed-tools list only limits which tools the agent can pick; it is not an operating-system sandbox. First use `runtime inspect` to review the full configuration, Skill content or discovered tools and the digest, then enable it for the chosen session's project/provider/account profile with the exact same `--digest` and `--confirm-execution`. Older metadata grants have no effect; after any configuration change you must test and review again.
        Mac Control uses only AgentBridge's built-in typed proxy and the fixed installed helper. `mac-control-test` needs `--confirm-start` and only calls `mac_status` to read the permission state; it takes no screenshot, sends no input and never requests TCC automatically. If a macOS permission is missing, turn it on manually in System Settings. Enabling requires an explicit `--confirm-screen-capture` after you review the digest; Control mode also needs a separate `--confirm-input-control`. A full main-screen screenshot may include other windows, is sent to the selected provider and cannot be redacted as text; the target-app restriction applies to input only and does not crop screenshots. `mac-control-stop` revokes that scope's Control grant and cancels the affected provider sessions.
        New accounts have shared memory on by default; `--share-memory` can be used as an explicit on switch. Read-only chat turns in the App and CLI can be shared between account profiles that allow shared memory; user input and output in a native Terminal are not captured.
        `memory show/notes/clear` manage only the memory the App saved for the same project and commit; clear needs `--confirm`.
        `chat help` shows pre-project chat, the explicit shared-content preview and the digest-confirmed create/link commands.
        New sessions live in workspaces/<session-id> under the selected data root; shared memory lives in shared-memory. Before first use, choose a data root in the App or run `agentbridge workspace set /absolute/path/to/root`.
        """)
    }
}
