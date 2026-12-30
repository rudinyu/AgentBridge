# AgentBridge Product Gap Study

[繁體中文](PRODUCT_GAP_STUDY.zh-TW.md)

**Research date:** 2026-12-29, for AgentBridge and the other products.

**Scope:** AgentBridge source and documentation after 0.24.2, including features that are not released yet (marked **next release**), compared with public pages of seven products: the Codex app, Claude Code Desktop, Conductor, Orca, Emdash, Nimbalyst and Paradev (formerly Superset), with a short note on Cursor. This is a feature and positioning study. The other products were not installed or tested, and model quality, speed and cost were not measured.

This edition replaces the 2026-10-26 study of AgentBridge 0.2.0, which remains in the Git history.

## Conclusion

The main gap of the 0.2.0 study is closed. AgentBridge now covers the loop from an approved plan to an isolated change, a diff, a verification run and a pull request.

The gap that followed, **what happens after the first result**, is closed as well with the next release. AgentBridge has comments on diff lines (0.23.0), CI results and help at a usage limit (0.24.0), and in the next release it updates an open pull request, takes images and `@file` in project work, continues a failed request after the reset when asked, imports a GitHub issue and checks for a new version.

The others moved too. Continuing after a usage limit, handing a conversation to another agent, and sending review comments and failing checks back to an agent are now common. The remaining gap is **work without the user present**: schedules, an in-app browser, phone control, and repair of failing checks without a step by the user. AgentBridge asks for approval at each step by design, so only part of this gap should be closed.

What still sets AgentBridge apart is the combination: shared memory that any provider or account can use without a source-model call, approval bound to an exact plan and diff, spending limits checked before a paid call, and local models that can make reviewed changes. Each part alone is less distinctive than before.

**Recommended next step:** a local web preview with a screenshot that can be attached to a request.

## What changed since 0.2.0

| Gap in the 0.2.0 study | AgentBridge now |
| --- | --- |
| No safe way to deliver code changes | Closed: approved plan, isolated change, full diff, restore per file, verification, local branch, then commit, push and pull request after confirmation |
| No view of what the agent is doing | Closed: activity timeline and task board |
| No multi-agent work | Mostly closed: autonomous workflow with planner, researcher, implementer and reviewer roles, up to three runs at once |
| No Skills or MCP management | Mostly closed: Skill instructions, local stdio MCP servers and Mac Control presets, each reviewed before use. Remote MCP servers and Skill scripts are not supported |
| No sandbox for changes | Closed for Claude change runs, which use a macOS Seatbelt sandbox. The native terminal and local shell keep wider access |
| Text-only message box, plain replies | Closed: images, Markdown and code blocks in Chats and, with the next release, images in project work |
| Chinese-only interface, no session search | Closed: English and Traditional Chinese, search, filters and bulk removal |
| No model or effort choice | Closed: chosen per session, chat and workflow role |

## Comparison

**Yes** and **Partial** come from the product's own pages. **Not found** means the pages read do not mention it; it does not prove the feature is missing.

| Capability | AgentBridge | Codex app | Claude Code Desktop | Conductor | Orca | Emdash | Nimbalyst | Paradev |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Agents | Codex, Claude, local models | Codex | Claude | Claude, Codex, Cursor and others | Many CLI agents | Many CLI agents | Codex, Claude; others in alpha | Many CLI agents |
| Isolated workspaces | Yes | Yes | Yes | Yes | Yes | Yes | Yes | Yes |
| Diff review | Yes | Yes | Yes | Yes | Yes | Yes | Yes | Yes |
| Comments on diff lines | Yes | Yes | Yes | Yes | Yes | Not found | Partial: shows review threads | Yes |
| Opens pull requests | Yes | Yes | Yes | Yes | Yes | Yes | Not found | Yes |
| CI status or fixes | Partial: status and failing logs; a fix can update the pull request (next release) | Yes | Yes | Yes | Yes | Yes | Partial: status | Yes |
| Issue trackers | GitHub (next release) | Not checked | Through connectors | GitHub, Linear | GitHub, Linear, Jira | GitHub, Linear, Jira and others | Its own tracker | GitHub, Linear |
| Image input | Yes; project work in the next release | Yes | Yes | Yes | Yes | Not found | Yes | Not found |
| Several accounts per provider | Yes | Partial: second login in the CLI | Not found | Not found | Yes | Not found | Not found | Yes |
| Continues after a usage limit | Manual switch or reminder; one retry after the reset for each click (next release) | Not found | Partial: mentioned in the changelog | Resumes at reset | Resumes by default, or changes account | Not found | Not found | Offers to switch account |
| Handoff to another provider | Yes, with shared memory | Not found | Not found | Yes: same chat, another model | Yes | Not found | Not found | Yes: end of the terminal session |
| Local models | Yes: chat and reviewed changes | Not found | Not found | Not found | Not found | Not found | Yes: LM Studio | Not found |
| Limits checked before a paid call | Yes: Claude API | Not found | Not found | Usage view only | Usage view and warnings | Not found | Usage view only | Usage view only |
| Scheduled work | **No** | Yes | Yes | Yes, in cloud plans | Yes | Yes | Yes | Yes, paid plan |
| Browser or preview | **No** | Yes | Yes | Yes | Yes | Yes | Yes | Yes |
| Phone or remote control | **No** | Yes | Yes | Yes | Yes | SSH projects | iOS app | iOS, Android |
| Platforms | macOS | macOS, Windows; Linux preview | macOS, Windows; Linux beta | macOS | macOS, Windows, Linux | macOS, Windows, Linux | macOS, Windows, Linux | macOS; experimental Linux |

Notes:

- **Paradev** was called Superset. It is open source (MIT) with a paid Pro plan. Its handoff passes on the last 36,000 characters of the terminal session.
- **Conductor** announced a wind-down on 2026-11-04 and reversed it on 2026-11-13. It has released regularly since, but its future is less certain than the others'.
- **Orca** is the closest competitor. It is free and open source, and it already has multiple accounts, usage tracking, line comments, CI follow-up and automations. It continues chats at the reset by default, where AgentBridge needs a click each time.
- **Vibe Kanban** is being shut down, so it was left out.
- **Cursor:** its changelog now carries the heading "Cursor is now Grok Build" and its agent docs redirect to a Grok Build site. The page documents browser control and image reading. It was left out of the table because the product is changing.
- Small menu bar tools also switch Codex and Claude accounts automatically, so account switching alone is a weak selling point.

## Where AgentBridge is stronger

1. **Memory across providers.** Codex, Claude and local models can use the same conversation history for a repository and commit. It is on by default and can be turned off per account. A switch works even when the first provider has no quota left. Conductor, Orca and Paradev now offer a handoff as well, but the pages read do not describe a history that several providers and accounts keep sharing.
2. **Approval with a clear scope.** The approval names an exact plan, verification applies to an exact diff, and nothing is merged automatically. An update of a pull request needs the same approval, verification and confirmation as the first push.
3. **Spending control.** A Claude API call must fit the per-run, daily, session and monthly limits before it starts. The local ledger is not a hard limit on Anthropic's bill.
4. **Local models.** They can chat, draft text and make reviewed changes without a cloud call.

These strengths suit people who use more than one subscription and want to approve what happens. They suit people who want many unattended agents less well.

## Remaining gaps and priorities

### Done since the last edition

- **0.23.0:** comments on diff lines, collected into the next change request.
- **0.24.0:** CI results for opened pull requests, with a failing log that can be edited into the next request; notices, quick continue and a reminder at a usage limit.
- **Next release:** updating an open pull request; images and `@file` in project conversations and change requests; one automatic retry after a reset, for each click; quick continue without a separate memory step; GitHub issue import; a manual update check.

### P1

1. **Local web preview** with a screenshot that can be attached to a request. Images in project work make this useful now, and most compared products have a browser.
2. **Scheduled read-only work**, such as a daily review, within the existing limits.

### P2: useful, but less urgent

- **Review comments from GitHub** as text for the next change request, like CI logs now.
- **Pull requests updated on GitHub.** After **Update branch** on GitHub, AgentBridge refuses further updates, because the branch has a commit it did not make.
- **More issue trackers**, such as Linear, if users ask for them.

### Not recommended now

- **Cloud workers and a phone app.** They would change the local-first privacy model and need a hosted service.
- **More agent vendors.** Orca and Emdash already support many, and each one adds account, memory, budget and testing work.
- **A full editor.** People can open the workspace in the editor they already use.

## Limits of this study

- The new features of the next release were tested with automated tests and simulated services only. Real GitHub, real providers, a real usage limit and the new screens in the running app still need a live check.
- The Codex and Claude pages were too long to read in full, so some entries rely on extracted summaries. Neither page set gives dates for most features.
- For Orca, Emdash, Nimbalyst and Paradev, the repository page and some documentation pages were read. Other pages may list more.
- **No** in the AgentBridge column was checked by searching the source.
- AgentBridge 0.23.0 was checked on an Intel Mac with isolated test data: adding a line comment to a change request, keeping comments and unfinished text after a restart, keeping them apart between sessions, and an account whose limits cannot be read. It still needs live checks: selecting lines by Shift-clicking line numbers, runs and images with real Codex, Claude and local models, and starting the app on Apple silicon.
- The usage-limit help was checked the same way with simulated Codex and Claude limits. Delivery of its reminder notification and a real provider limit still need a live check.
- Check a product's page again before making a decision that depends on one entry.

## Sources

Read on 2026-12-29. The Cursor pages, the Conductor notices and the account switchers were read on 2026-12-23.

- **Codex:** [App](https://learn.chatgpt.com/docs/app), [features](https://learn.chatgpt.com/docs/features), [code review](https://learn.chatgpt.com/docs/code-review?surface=app), [worktrees](https://learn.chatgpt.com/docs/environments/git-worktrees), [changelog](https://learn.chatgpt.com/docs/changelog)
- **Claude Code Desktop:** [Desktop reference](https://code.claude.com/docs/en/desktop)
- **Conductor:** [Changelog](https://www.conductor.build/changelog), [wind-down notice](https://www.conductor.build/changelog/0.93.0-conductor-is-joining-meta), [reversal](https://www.conductor.build/changelog/0.94.2-conductor-is-back), [docs](https://www.conductor.build/docs)
- **Orca:** [Repository](https://github.com/stablyai/orca), [account switching](https://orca.dev/docs/agents/codex-hot-swap), [usage tracking](https://orca.dev/docs/agents/usage-tracking), [chat](https://orca.dev/docs/agents/native-chat)
- **Paradev:** [Repository](https://github.com/ParadevAI/Paradev), [documentation](https://docs.paradev.com)
- **Emdash:** [Repository](https://github.com/generalaction/emdash), [documentation index](https://emdash.com/llms.txt)
- **Nimbalyst:** [Repository](https://github.com/Nimbalyst/nimbalyst), [documentation](https://nimbalyst.com/docs)
- **Cursor:** [Changelog](https://cursor.com/changelog), [agent overview](https://docs.grok.com/build/agents-window/agent/overview)
- **Third party:** [Desktop app comparison by Caprock](https://caprock.dev/guides/coding-agent-desktop-apps/), used for platform support. Caprock is a competing vendor.
- **Account switchers:** [claude-account-switcher](https://github.com/Symbioose/claude-account-switcher), [claude-swap](https://github.com/realiti4/claude-swap)
