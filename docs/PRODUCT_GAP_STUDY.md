# AgentBridge Product Gap Study

[繁體中文](PRODUCT_GAP_STUDY.zh-TW.md)

**Research date:** 2026-12-23. The AgentBridge entries were updated on 2026-12-25 for 0.23.0 and the unreleased CI results and usage-limit help; the other products were not checked again.

**Scope:** AgentBridge 0.23.0 source and documentation, compared with public pages of six products: the Codex app, Claude Code Desktop, Conductor, Orca, Emdash and Nimbalyst, with a short note on Cursor. This is a feature and positioning study. The other products were not installed or tested, and model quality, speed and cost were not measured.

This edition replaces the 2026-10-26 study of AgentBridge 0.2.0, which remains in the Git history.

## Conclusion

The main gap of the 0.2.0 study is closed. AgentBridge now covers the loop from an approved plan to an isolated change, a diff, a verification run and a pull request.

The gap has moved to **what happens after the first result**. The other products let people comment on a line of the diff, send a failing CI check back to the agent, and keep working when a usage limit is reached. AgentBridge has the first since 0.23.0. The next release adds part of the second: it shows CI results and puts a failing log into the next change request. It also adds part of the third: it recognizes the limit, helps switch provider and can remind at the reset, but does not resume by itself.

Running Codex and Claude side by side is no longer distinctive, because Conductor, Orca, Emdash and Nimbalyst all do it. What still sets AgentBridge apart is the combination of consented memory shared between providers, approval bound to an exact plan and diff, spending limits checked before a paid call, and local models that can make reviewed changes.

**Recommended next step:** update an open pull request.

## What changed since 0.2.0

| Gap in the 0.2.0 study | AgentBridge 0.23.0 |
| --- | --- |
| No safe way to deliver code changes | Closed: approved plan, isolated change, full diff, restore per file, verification, local branch, then commit, push and pull request after confirmation |
| No view of what the agent is doing | Closed: activity timeline and task board |
| No multi-agent work | Mostly closed: autonomous workflow with planner, researcher, implementer and reviewer roles, up to three runs at once |
| No Skills or MCP management | Mostly closed: Skill instructions, local stdio MCP servers and Mac Control presets, each reviewed before use. Remote MCP servers and Skill scripts are not supported |
| No sandbox for changes | Closed for Claude change runs, which use a macOS Seatbelt sandbox. The native terminal and local shell keep wider access |
| Text-only message box, plain replies | Closed in Chats: images, Markdown and code blocks. Project conversations have formatted replies but no images |
| Chinese-only interface, no session search | Closed: English and Traditional Chinese, search, filters and bulk removal |
| No model or effort choice | Closed: chosen per session, chat and workflow role |

## Comparison

**Yes** and **Partial** come from the product's own pages. **Not found** means the pages read do not mention it; it does not prove the feature is missing.

| Capability | AgentBridge | Codex app | Claude Code Desktop | Conductor | Orca | Emdash | Nimbalyst |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Agents | Codex, Claude, local models | Codex | Claude | Claude, Codex, Cursor and others | Many CLI agents | Many CLI agents | Codex, Claude; others in alpha |
| Isolated workspaces | Yes | Yes | Yes | Yes | Yes | Yes | Yes |
| Diff review | Yes | Yes | Yes | Yes | Yes | Yes | Yes |
| Comments on diff lines | Yes | Yes | Yes | Not found | Yes | Not found | Not found |
| Opens pull requests | Yes | Yes | Yes | Yes | Yes | Yes | Not found |
| CI status or fixes | Partial (next release): status and failing logs; a fix opens a new pull request | Yes | Yes | Yes | Yes | Yes | Not found |
| Issue trackers | **No** | Not checked | Through connectors | Not checked | GitHub, Linear | GitHub, Linear, Jira and others | Not found |
| Image input | Chats only | Yes | Yes | Yes | Yes | Not found | Not found |
| Several accounts per provider | Yes | Partial: second login in the CLI | Not found | Not found | Yes | Not found | Not found |
| Continues after a usage limit | Manual switch; next release adds a notice and a reset reminder | Not found | Not found | Resumes at reset | Resumes, or changes account | Not found | Not found |
| Handoff to another provider | Yes, with shared memory | Not found | Not found | Not found | Partial: carried context not described | Not found | Not found |
| Local models | Yes: chat and reviewed changes | Not found | Not found | Not found | Not found | Not found | Not found |
| Limits checked before a paid call | Yes: Claude API | Not found | Not found | Usage view only | Usage view and warnings | Not found | Not found |
| Scheduled work | **No** | Yes | Yes | Not checked | Not checked | Not found | Not found |
| Browser or preview | **No** | Yes | Yes | Not checked | Not checked | Not found | Not found |
| Phone or remote control | **No** | Yes | Partial: remote sessions, separate mobile docs | Yes | Yes | SSH projects | iOS app |
| Platforms | macOS | macOS, Windows; Linux preview | macOS, Windows; Linux beta | macOS | macOS, Windows, Linux | macOS, Windows, Linux | macOS, Windows, Linux |

Notes:

- **Conductor** announced a wind-down on 2026-11-04 and reversed it on 2026-11-13. It has released regularly since, but its future is less certain than the others'.
- **Orca** is the closest competitor. It is free and open source, and it already has multiple accounts, usage tracking, line comments and CI follow-up.
- **Cursor:** its changelog now carries the heading "Cursor is now Grok Build" and its agent docs redirect to a Grok Build site. The page documents browser control and image reading. It was left out of the table because the product is changing.
- Small menu bar tools also switch Codex and Claude accounts automatically, so account switching alone is a weak selling point.

## Where AgentBridge is stronger

1. **Memory across providers.** Codex, Claude and local models can use the same consented conversation history for a repository and commit. A switch works even when the first provider has no quota left. No other page read describes this in detail.
2. **Approval with a clear scope.** The approval names an exact plan, verification applies to an exact diff, and nothing is merged automatically.
3. **Spending control.** A Claude API call must fit the per-run, daily, session and monthly limits before it starts. The local ledger is not a hard limit on Anthropic's bill.
4. **Local models.** They can chat, draft text and make reviewed changes without a cloud call.

These strengths suit people who use more than one subscription and want to approve what happens. They suit people who want many unattended agents less well.

## Remaining gaps and priorities

### P1: finish the loop after the first result

**Done in 0.23.0:** comments on diff lines. Select lines in **Changes**, write a comment, and collect the comments into the next change request. The plan still needs approval.

**Done, not yet released:** CI results for opened pull requests. **Check CI Results** reads the checks once through `gh`, and a failing GitHub Actions log can be edited and added to **What should change?**. Nothing runs or is pushed without approval.

**Done, not yet released:** help when a limit is reached. AgentBridge recognizes the provider's limit error and offers **Quick continue in another provider**, or a reminder at the reset time when it is known. The switch stays manual, because each account has its own memory consent. Autonomous workflows only report the limit.

1. **Update an open pull request.** A fix must now be applied to a new branch, which opens another pull request. Let a newly verified change go to the branch of the existing one, after the same confirmation.
2. **Images and file references in project work.** Bring the Chats image support to project conversations and change requests, and add `@file` references.

### P2: useful, but less urgent

- **Update check.** AgentBridge has no way to tell users about a new release. A manual check against GitHub Releases would be enough at first.
- **GitHub issue import** as the starting text of a plan.
- **Local web preview** with a screenshot that can be attached to a message.
- **Scheduled read-only work**, such as a daily review, within the existing limits.

### Not recommended now

- **Cloud workers and a phone app.** They would change the local-first privacy model and need a hosted service.
- **More agent vendors.** Orca and Emdash already support many, and each one adds account, memory, budget and testing work.
- **A full editor.** People can open the workspace in the editor they already use.

## Limits of this study

- The Codex and Claude pages were too long to read in full, so some entries rely on extracted summaries. Neither page set gives dates for most features.
- Emdash, Nimbalyst and part of the Orca information comes from their repository pages. Their separate documentation may list more.
- **No** in the AgentBridge column was checked by searching the 0.22.0 source, and among the compared features only line comments (0.23.0), CI results and usage-limit help (both unreleased) were added since.
- AgentBridge 0.23.0 was checked on an Intel Mac with isolated test data: adding a line comment to a change request, keeping comments and unfinished text after a restart, keeping them apart between sessions, and an account whose limits cannot be read. It still needs live checks: selecting lines by Shift-clicking line numbers, runs and images with real Codex, Claude and local models, and starting the app on Apple silicon.
- The usage-limit help was checked the same way with simulated Codex and Claude limits. Delivery of its reminder notification and a real provider limit still need a live check.
- Check a product's page again before making a decision that depends on one entry.

## Sources

Read on 2026-12-23.

- **Codex:** [App](https://learn.chatgpt.com/docs/app), [features](https://learn.chatgpt.com/docs/features), [code review](https://learn.chatgpt.com/docs/code-review?surface=app), [worktrees](https://learn.chatgpt.com/docs/environments/git-worktrees), [changelog](https://learn.chatgpt.com/docs/changelog)
- **Claude Code Desktop:** [Desktop reference](https://code.claude.com/docs/en/desktop)
- **Conductor:** [Changelog](https://www.conductor.build/changelog), [wind-down notice](https://www.conductor.build/changelog/0.93.0-conductor-is-joining-meta), [reversal](https://www.conductor.build/changelog/0.94.2-conductor-is-back), [docs](https://www.conductor.build/docs)
- **Orca:** [Repository](https://github.com/stablyai/orca), [account switching](https://orca.dev/docs/agents/codex-hot-swap), [usage tracking](https://orca.dev/docs/agents/usage-tracking), [chat](https://orca.dev/docs/agents/native-chat)
- **Emdash:** [Repository](https://github.com/generalaction/emdash)
- **Nimbalyst:** [Repository](https://github.com/Nimbalyst/nimbalyst)
- **Cursor:** [Changelog](https://cursor.com/changelog), [agent overview](https://docs.grok.com/build/agents-window/agent/overview)
- **Third party:** [Desktop app comparison by Caprock](https://caprock.dev/guides/coding-agent-desktop-apps/), used for platform support. Caprock is a competing vendor.
- **Account switchers:** [claude-account-switcher](https://github.com/Symbioose/claude-account-switcher), [claude-swap](https://github.com/realiti4/claude-swap)
