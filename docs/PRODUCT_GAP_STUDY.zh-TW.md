# AgentBridge 產品差距研究

[英文版](PRODUCT_GAP_STUDY.md)

**研究日期：** 2026-12-23。AgentBridge 的項目已於 2026-12-25 依 0.23.0 與尚未發佈的 CI 結果、用量上限協助功能更新，其他產品沒有重新查看。

**比較範圍：** AgentBridge 0.23.0 的原始碼與文件，對照六個產品的公開頁面：Codex App、Claude Code Desktop、Conductor、Orca、Emdash 與 Nimbalyst，另簡短說明 Cursor。這是功能與定位研究，沒有安裝或實測其他產品，也沒有測量模型品質、速度或費用。

本版取代 2026-10-26 針對 AgentBridge 0.2.0 的研究，舊版仍保留在 Git 歷史中。

## 結論

0.2.0 研究指出的主要差距已經補上。AgentBridge 現在涵蓋完整流程：核准計畫、隔離修改、檢視差異、執行驗證，到開啟 PR。

差距已經移到**第一次成果出來之後**。其他產品可以在差異的某一行留言、把失敗的 CI 檢查交回給 agent，以及在用量達到上限後繼續工作。AgentBridge 從 0.23.0 起有第一項。下一版會加入第二項的一部分：顯示 CI 結果，並把失敗紀錄放進下一次的變更請求。第三項也會加入一部分：辨識用量上限、協助切換供應商，並可在重置時提醒，但不會自動繼續。

同時使用 Codex 和 Claude 已經不算特色，因為 Conductor、Orca、Emdash 和 Nimbalyst 都做得到。AgentBridge 仍然不同的地方，在於同時具備這幾項：經同意的跨供應商共享記憶、綁定確切計畫與差異的核准、付費呼叫前的額度檢查，以及能做出可審查修改的本機模型。

**建議下一步：** 更新已開的 PR。

## 0.2.0 之後的變化

| 0.2.0 研究指出的差距 | AgentBridge 0.23.0 |
| --- | --- |
| 無法安全交付程式修改 | 已補上：核准計畫、隔離修改、完整差異、逐檔還原、驗證、本機分支，確認後再 commit、push 與開 PR |
| 看不到 agent 正在做什麼 | 已補上：活動時間軸與任務看板 |
| 沒有多 agent 工作 | 大致補上：自主工作流程有規劃、研究、實作與審查角色，最多同時執行三項 |
| 沒有 Skill 或 MCP 管理 | 大致補上：Skill 指令、本機 stdio MCP 伺服器與 Mac Control 預設，使用前都要逐一審查。不支援遠端 MCP 伺服器與 Skill 腳本 |
| 修改時沒有 sandbox | Claude 修改執行已補上，使用 macOS Seatbelt sandbox。原生終端與本機 shell 的權限仍較廣 |
| 輸入框只有文字，回覆沒有格式 | 聊天已補上：圖片、Markdown 與程式碼區塊。專案對話的回覆有格式，但不能附圖 |
| 介面只有中文，不能搜尋工作階段 | 已補上：英文與繁體中文、搜尋、篩選與批次移除 |
| 不能選擇模型或推理強度 | 已補上：可依工作階段、聊天與工作流程角色選擇 |

## 功能比較

**有**與**部分**依據該產品自己的頁面。**未提及**表示讀過的頁面沒有寫到，不代表確定沒有這項功能。

| 能力 | AgentBridge | Codex App | Claude Code Desktop | Conductor | Orca | Emdash | Nimbalyst |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 支援的 agent | Codex、Claude、本機模型 | Codex | Claude | Claude、Codex、Cursor 等 | 多種 CLI agent | 多種 CLI agent | Codex、Claude；其他為 alpha |
| 隔離工作區 | 有 | 有 | 有 | 有 | 有 | 有 | 有 |
| 差異審查 | 有 | 有 | 有 | 有 | 有 | 有 | 有 |
| 在差異的行上留言 | 有 | 有 | 有 | 未提及 | 有 | 未提及 | 未提及 |
| 開啟 PR | 有 | 有 | 有 | 有 | 有 | 有 | 未提及 |
| CI 狀態或修正 | 部分（下一版）：狀態與失敗紀錄；修正後會開新的 PR | 有 | 有 | 有 | 有 | 有 | 未提及 |
| Issue 系統 | **沒有** | 未查 | 透過連接器 | 未查 | GitHub、Linear | GitHub、Linear、Jira 等 | 未提及 |
| 圖片輸入 | 僅聊天 | 有 | 有 | 有 | 有 | 未提及 | 未提及 |
| 同一供應商多個帳戶 | 有 | 部分：CLI 可存第二個登入 | 未提及 | 未提及 | 有 | 未提及 | 未提及 |
| 達到用量上限後繼續 | 手動切換；下一版加入通知與重置提醒 | 未提及 | 未提及 | 重置後自動繼續 | 自動繼續或更換帳戶 | 未提及 | 未提及 |
| 交接給另一家供應商 | 有，含共享記憶 | 未提及 | 未提及 | 未提及 | 部分：未說明帶過去的內容 | 未提及 | 未提及 |
| 本機模型 | 有：聊天與可審查的修改 | 未提及 | 未提及 | 未提及 | 未提及 | 未提及 | 未提及 |
| 付費呼叫前檢查上限 | 有：Claude API | 未提及 | 未提及 | 僅顯示用量 | 顯示用量與警告 | 未提及 | 未提及 |
| 排程工作 | **沒有** | 有 | 有 | 未查 | 未查 | 未提及 | 未提及 |
| 瀏覽器或預覽 | **沒有** | 有 | 有 | 未查 | 未查 | 未提及 | 未提及 |
| 手機或遠端控制 | **沒有** | 有 | 部分：遠端工作階段，手機另有文件 | 有 | 有 | SSH 專案 | iOS App |
| 平台 | macOS | macOS、Windows；Linux 預覽版 | macOS、Windows；Linux 測試版 | macOS | macOS、Windows、Linux | macOS、Windows、Linux | macOS、Windows、Linux |

補充說明：

- **Conductor** 在 2026-11-04 宣布停止營運，又在 2026-11-13 撤回。之後持續更新，但未來比其他產品更不確定。
- **Orca** 是最接近的競爭對手。它免費且開源，已經有多帳戶、用量追蹤、行留言與 CI 後續處理。
- **Cursor：** 更新日誌目前的標題是「Cursor is now Grok Build」，agent 文件也轉到 Grok Build 網站。該頁面記載了瀏覽器控制與讀取圖片。因為產品正在變動，所以沒有列入表格。
- 也有小型選單列工具能自動切換 Codex 與 Claude 帳戶，所以單靠帳戶切換不足以成為賣點。

## AgentBridge 較強的地方

1. **跨供應商記憶。** 對同一個 Repository 與 commit，Codex、Claude 與本機模型可以使用同一份經同意的對話紀錄。即使原本的供應商額度已用完，也能切換。讀過的其他頁面都沒有詳細說明這種做法。
2. **範圍明確的核准。** 核准對應確切的計畫，驗證對應確切的差異，而且不會自動合併。
3. **支出控制。** Claude API 呼叫在開始前，必須符合單次、每日、工作階段與每月上限。本機帳本不是 Anthropic 帳單的硬性上限。
4. **本機模型。** 可以聊天、草擬文字並做出可審查的修改，不需要呼叫雲端。

這些優勢適合使用多個訂閱、想要親自核准的人；對想讓大量 agent 無人看管執行的人，就比較不適合。

## 剩餘差距與優先順序

### P1：補完第一次成果之後的流程

**0.23.0 已完成：** 差異行留言。在 **Changes** 選取程式行並留言，再把留言彙整成下一次修改要求，計畫仍需核准。

**已完成，尚未發佈：** 已開 PR 的 CI 結果。「查看 CI 結果」會透過 `gh` 讀取一次檢查狀態，GitHub Actions 的失敗紀錄可以先編輯，再加入「要變更什麼？」。沒有核准就不執行、不 push。

**已完成，尚未發佈：** 達到用量上限時的協助。AgentBridge 會辨識供應商的上限錯誤，並提供「快速切換並接續到其他供應商」，或在知道重置時間時提醒。切換維持手動，因為每個帳戶各有自己的記憶同意設定。自主工作流程只會回報上限。

1. **更新已開的 PR。** 目前修正必須套用到新的 branch，因此會開啟另一個 PR。應讓重新驗證過的修改，在同樣的確認後推送到原 PR 的 branch。
2. **專案工作中的圖片與檔案引用。** 把聊天的圖片功能帶到專案對話與修改要求，並加入 `@file` 引用。

### P2：有用，但沒那麼急

- **檢查更新。** AgentBridge 目前無法告訴使用者有新版本。一開始提供手動檢查 GitHub Releases 就夠了。
- **匯入 GitHub issue**，作為計畫的起始內容。
- **本機網頁預覽**，並可把截圖附加到訊息。
- **排程的唯讀工作**，例如每日審查，並遵守現有上限。

### 目前不建議

- **雲端執行與手機 App。** 這會改變本機優先的隱私模式，也需要託管服務。
- **更多 agent 供應商。** Orca 與 Emdash 已支援很多家，而每增加一家都會增加帳戶、記憶、預算與測試工作。
- **完整的編輯器。** 使用者可以用原本的編輯器開啟工作區。

## 研究限制

- Codex 與 Claude 的頁面太長，沒有逐字讀完，部分項目依據擷取的摘要。兩者的多數功能都沒有標示日期。
- Emdash、Nimbalyst 與部分 Orca 資料來自 Repository 頁面，它們另外的文件可能列出更多功能。
- AgentBridge 欄的**沒有**，是搜尋 0.22.0 原始碼後的結果；之後在比較的功能中，只新增了差異行留言（0.23.0）、CI 結果與用量上限協助（後兩項尚未發佈）。
- AgentBridge 0.23.0 已在 Intel Mac 上以獨立測試資料實測：把差異行留言加入變更請求、重新開啟後保留留言與未完成的文字、不同工作階段互不混用，以及讀不到帳戶上限時的行為。仍有待實測：用 Shift 按行號選取多行、以真的 Codex、Claude 與本機模型執行並傳送圖片，以及在 Apple silicon 上啟動 App。
- 用量上限協助也以同樣方式實測，使用模擬的 Codex 與 Claude 上限。提醒通知的實際送達，以及真實供應商的上限，仍有待實測。
- 如果某個決定取決於其中一項，請先重新查看該產品的頁面。

## 資料來源

讀取日期為 2026-12-23。

- **Codex：** [App](https://learn.chatgpt.com/docs/app)、[功能](https://learn.chatgpt.com/docs/features)、[程式碼審查](https://learn.chatgpt.com/docs/code-review?surface=app)、[worktree](https://learn.chatgpt.com/docs/environments/git-worktrees)、[更新日誌](https://learn.chatgpt.com/docs/changelog)
- **Claude Code Desktop：** [Desktop 參考文件](https://code.claude.com/docs/en/desktop)
- **Conductor：** [更新日誌](https://www.conductor.build/changelog)、[停止營運公告](https://www.conductor.build/changelog/0.93.0-conductor-is-joining-meta)、[撤回公告](https://www.conductor.build/changelog/0.94.2-conductor-is-back)、[文件](https://www.conductor.build/docs)
- **Orca：** [Repository](https://github.com/stablyai/orca)、[帳戶切換](https://orca.dev/docs/agents/codex-hot-swap)、[用量追蹤](https://orca.dev/docs/agents/usage-tracking)、[聊天](https://orca.dev/docs/agents/native-chat)
- **Emdash：** [Repository](https://github.com/generalaction/emdash)
- **Nimbalyst：** [Repository](https://github.com/Nimbalyst/nimbalyst)
- **Cursor：** [更新日誌](https://cursor.com/changelog)、[agent 概覽](https://docs.grok.com/build/agents-window/agent/overview)
- **第三方：** [Caprock 的桌面 App 比較](https://caprock.dev/guides/coding-agent-desktop-apps/)，用於平台支援資訊。Caprock 本身是競爭廠商。
- **帳戶切換工具：** [claude-account-switcher](https://github.com/Symbioose/claude-account-switcher)、[claude-swap](https://github.com/realiti4/claude-swap)
