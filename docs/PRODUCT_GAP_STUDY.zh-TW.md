# AgentBridge 產品差距研究

[英文版](PRODUCT_GAP_STUDY.md)

**研究日期：** 2026-12-29，AgentBridge 與其他產品皆為同一天。

**比較範圍：** AgentBridge 0.25.0 的原始碼與文件，對照七個產品的公開頁面：Codex App、Claude Code Desktop、Conductor、Orca、Emdash、Nimbalyst 與 Paradev（原名 Superset），另簡短說明 Cursor。這是功能與定位研究，沒有安裝或實測其他產品，也沒有測量模型品質、速度或費用。

本版取代 2026-10-26 針對 AgentBridge 0.2.0 的研究，舊版仍保留在 Git 歷史中。

## 結論

0.2.0 研究指出的主要差距已經補上。AgentBridge 現在涵蓋完整流程：核准計畫、隔離修改、檢視差異、執行驗證，到開啟 PR。

接下來的差距是**第一次成果出來之後**的流程，到 0.25.0 也補上了。AgentBridge 已有差異行留言（0.23.0）、CI 結果與用量上限協助（0.24.0）。0.25.0 可以更新已開的 PR、在專案工作中使用圖片與 `@file`、依你的要求在重置後繼續失敗的請求、匯入 GitHub issue，以及檢查新版本。

其他產品也在前進。達到用量上限後繼續、把對話交給另一個 agent、把審查留言與失敗的檢查交回給 agent，現在都很常見。剩下的差距是**使用者不在場時的工作**：排程、內建瀏覽器、手機控制，以及不需使用者操作就修正失敗的檢查。AgentBridge 刻意在每一步要求核准，所以這個差距只適合補上一部分。

AgentBridge 仍然不同的地方，在於同時具備這幾項：任何供應商或帳戶都能使用、切換時不必呼叫原模型的共享記憶；綁定確切計畫與差異的核准；付費呼叫前的額度檢查；以及能做出可審查修改的本機模型。單看其中一項，已經不像以前那麼獨特。

**建議下一步：** 本機網頁預覽，並可把截圖附加到請求。

## 0.2.0 之後的變化

| 0.2.0 研究指出的差距 | AgentBridge 現況 |
| --- | --- |
| 無法安全交付程式修改 | 已補上：核准計畫、隔離修改、完整差異、逐檔還原、驗證、本機分支，確認後再 commit、push 與開 PR |
| 看不到 agent 正在做什麼 | 已補上：活動時間軸與任務看板 |
| 沒有多 agent 工作 | 大致補上：自主工作流程有規劃、研究、實作與審查角色，最多同時執行三項 |
| 沒有 Skill 或 MCP 管理 | 大致補上：Skill 指令、本機 stdio MCP 伺服器與 Mac Control 預設，使用前都要逐一審查。不支援遠端 MCP 伺服器與 Skill 腳本 |
| 修改時沒有 sandbox | Claude 修改執行已補上，使用 macOS Seatbelt sandbox。原生終端與本機 shell 的權限仍較廣 |
| 輸入框只有文字，回覆沒有格式 | 已補上：聊天有圖片、Markdown 與程式碼區塊；0.25.0 起專案工作也能附圖 |
| 介面只有中文，不能搜尋工作階段 | 已補上：英文與繁體中文、搜尋、篩選與批次移除 |
| 不能選擇模型或推理強度 | 已補上：可依工作階段、聊天與工作流程角色選擇 |

## 功能比較

**有**與**部分**依據該產品自己的頁面。**未提及**表示讀過的頁面沒有寫到，不代表確定沒有這項功能。

| 能力 | AgentBridge | Codex App | Claude Code Desktop | Conductor | Orca | Emdash | Nimbalyst | Paradev |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 支援的 agent | Codex、Claude、本機模型 | Codex | Claude | Claude、Codex、Cursor 等 | 多種 CLI agent | 多種 CLI agent | Codex、Claude；其他為 alpha | 多種 CLI agent |
| 隔離工作區 | 有 | 有 | 有 | 有 | 有 | 有 | 有 | 有 |
| 差異審查 | 有 | 有 | 有 | 有 | 有 | 有 | 有 | 有 |
| 在差異的行上留言 | 有 | 有 | 有 | 有 | 有 | 未提及 | 部分：顯示審查討論 | 有 |
| 開啟 PR | 有 | 有 | 有 | 有 | 有 | 有 | 未提及 | 有 |
| CI 狀態或修正 | 部分：狀態與失敗紀錄；修正可更新原 PR（0.25.0） | 有 | 有 | 有 | 有 | 有 | 部分：狀態 | 有 |
| Issue 系統 | GitHub（0.25.0） | 未查 | 透過連接器 | GitHub、Linear | GitHub、Linear、Jira | GitHub、Linear、Jira 等 | 自有系統 | GitHub、Linear |
| 圖片輸入 | 有；專案工作自 0.25.0 起 | 有 | 有 | 有 | 有 | 未提及 | 有 | 未提及 |
| 同一供應商多個帳戶 | 有 | 部分：CLI 可存第二個登入 | 未提及 | 未提及 | 有 | 未提及 | 未提及 | 有 |
| 達到用量上限後繼續 | 手動切換或提醒；重置後重送一次，每次都要按一下（0.25.0） | 未提及 | 部分：更新日誌有提到 | 重置後自動繼續 | 預設自動繼續，或更換帳戶 | 未提及 | 未提及 | 提供切換帳戶 |
| 交接給另一家供應商 | 有，含共享記憶 | 未提及 | 未提及 | 有：同一聊天換模型 | 有 | 未提及 | 未提及 | 有：終端工作階段的結尾 |
| 本機模型 | 有：聊天與可審查的修改 | 未提及 | 未提及 | 未提及 | 未提及 | 未提及 | 有：LM Studio | 未提及 |
| 付費呼叫前檢查上限 | 有：Claude API | 未提及 | 未提及 | 僅顯示用量 | 顯示用量與警告 | 未提及 | 僅顯示用量 | 僅顯示用量 |
| 排程工作 | **沒有** | 有 | 有 | 有，雲端方案 | 有 | 有 | 有 | 有，付費方案 |
| 瀏覽器或預覽 | **沒有** | 有 | 有 | 有 | 有 | 有 | 有 | 有 |
| 手機或遠端控制 | **沒有** | 有 | 有 | 有 | 有 | SSH 專案 | iOS App | iOS、Android |
| 平台 | macOS | macOS、Windows；Linux 預覽版 | macOS、Windows；Linux 測試版 | macOS | macOS、Windows、Linux | macOS、Windows、Linux | macOS、Windows、Linux | macOS；Linux 實驗版 |

補充說明：

- **Paradev** 原名 Superset，為開源軟體（MIT），另有付費的 Pro 方案。它交接時會帶過去終端工作階段最後 36,000 個字元。
- **Conductor** 在 2026-11-04 宣布停止營運，又在 2026-11-13 撤回。之後持續更新，但未來比其他產品更不確定。
- **Orca** 是最接近的競爭對手。它免費且開源，已經有多帳戶、用量追蹤、行留言、CI 後續處理與自動化。它預設會在重置後自動繼續聊天，AgentBridge 則每次都要按一下。
- **Vibe Kanban** 即將停止服務，因此沒有列入。
- **Cursor：** 更新日誌目前的標題是「Cursor is now Grok Build」，agent 文件也轉到 Grok Build 網站。該頁面記載了瀏覽器控制與讀取圖片。因為產品正在變動，所以沒有列入表格。
- 也有小型選單列工具能自動切換 Codex 與 Claude 帳戶，所以單靠帳戶切換不足以成為賣點。

## AgentBridge 較強的地方

1. **跨供應商記憶。** 對同一個 Repository 與 commit，Codex、Claude 與本機模型可以使用同一份對話紀錄。預設開啟，也可以逐一帳戶關閉。即使原本的供應商額度已用完，也能切換。Conductor、Orca 與 Paradev 現在也能交接，但讀過的頁面沒有提到由多個供應商與帳戶持續共用的紀錄。
2. **範圍明確的核准。** 核准對應確切的計畫，驗證對應確切的差異，而且不會自動合併。更新 PR 也需要與第一次推送相同的核准、驗證與確認。
3. **支出控制。** Claude API 呼叫在開始前，必須符合單次、每日、工作階段與每月上限。本機帳本不是 Anthropic 帳單的硬性上限。
4. **本機模型。** 可以聊天、草擬文字並做出可審查的修改，不需要呼叫雲端。

這些優勢適合使用多個訂閱、想要親自核准的人；對想讓大量 agent 無人看管執行的人，就比較不適合。

## 剩餘差距與優先順序

### 上一版研究之後已完成

- **0.23.0：** 差異行留言，並彙整成下一次的變更請求。
- **0.24.0：** 已開 PR 的 CI 結果，失敗紀錄可以編輯後加入下一次請求；達到用量上限時的通知、快速接續與重置提醒。
- **0.25.0：** 更新已開的 PR；專案對話與變更請求中的圖片與 `@file`；重置後自動重送一次，每次都要按一下；快速接續不再需要另外設定記憶；匯入 GitHub issue；手動檢查更新。

### P1

1. **本機網頁預覽**，並可把截圖附加到請求。專案工作已能附圖，所以現在做最有用，而且多數比較的產品都有瀏覽器。
2. **排程的唯讀工作**，例如每日審查，並遵守現有上限。

### P2：有用，但沒那麼急

- **GitHub 的審查留言**，像現在的 CI 紀錄一樣，作為下一次變更請求的文字。
- **在 GitHub 上更新過的 PR。** 在 GitHub 按下 **Update branch** 後，branch 會多出不是 AgentBridge 建立的 commit，所以 AgentBridge 會拒絕後續更新。
- **更多 issue 系統**，例如 Linear，視使用者需求而定。

### 目前不建議

- **雲端執行與手機 App。** 這會改變本機優先的隱私模式，也需要託管服務。
- **更多 agent 供應商。** Orca 與 Emdash 已支援很多家，而每增加一家都會增加帳戶、記憶、預算與測試工作。
- **完整的編輯器。** 使用者可以用原本的編輯器開啟工作區。

## 研究限制

- 0.25.0 的新功能以自動化測試測過，並在執行中的測試版以模擬服務操作過。真實的 GitHub、供應商、用量上限，以及 App 內的更新檢查，仍有待實測。
- Codex 與 Claude 的頁面太長，沒有逐字讀完，部分項目依據擷取的摘要。兩者的多數功能都沒有標示日期。
- Orca、Emdash、Nimbalyst 與 Paradev 讀了 Repository 頁面與部分文件，其他頁面可能列出更多功能。
- AgentBridge 欄的**沒有**，是搜尋原始碼後的結果。
- AgentBridge 0.23.0 已在 Intel Mac 上以獨立測試資料實測：把差異行留言加入變更請求、重新開啟後保留留言與未完成的文字、不同工作階段互不混用，以及讀不到帳戶上限時的行為。仍有待實測：用 Shift 按行號選取多行、以真的 Codex、Claude 與本機模型執行並傳送圖片，以及在 Apple silicon 上啟動 App。
- 用量上限協助也以同樣方式實測，使用模擬的 Codex 與 Claude 上限。提醒通知的實際送達，以及真實供應商的上限，仍有待實測。
- 如果某個決定取決於其中一項，請先重新查看該產品的頁面。

## 資料來源

讀取日期為 2026-12-29。Cursor 頁面、Conductor 的公告與帳戶切換工具則是 2026-12-23 讀取。

- **Codex：** [App](https://learn.chatgpt.com/docs/app)、[功能](https://learn.chatgpt.com/docs/features)、[程式碼審查](https://learn.chatgpt.com/docs/code-review?surface=app)、[worktree](https://learn.chatgpt.com/docs/environments/git-worktrees)、[更新日誌](https://learn.chatgpt.com/docs/changelog)
- **Claude Code Desktop：** [Desktop 參考文件](https://code.claude.com/docs/en/desktop)
- **Conductor：** [更新日誌](https://www.conductor.build/changelog)、[停止營運公告](https://www.conductor.build/changelog/0.93.0-conductor-is-joining-meta)、[撤回公告](https://www.conductor.build/changelog/0.94.2-conductor-is-back)、[文件](https://www.conductor.build/docs)
- **Orca：** [Repository](https://github.com/stablyai/orca)、[帳戶切換](https://orca.dev/docs/agents/codex-hot-swap)、[用量追蹤](https://orca.dev/docs/agents/usage-tracking)、[聊天](https://orca.dev/docs/agents/native-chat)
- **Paradev：** [Repository](https://github.com/ParadevAI/Paradev)、[文件](https://docs.paradev.com)
- **Emdash：** [Repository](https://github.com/generalaction/emdash)、[文件索引](https://emdash.com/llms.txt)
- **Nimbalyst：** [Repository](https://github.com/Nimbalyst/nimbalyst)、[文件](https://nimbalyst.com/docs)
- **Cursor：** [更新日誌](https://cursor.com/changelog)、[agent 概覽](https://docs.grok.com/build/agents-window/agent/overview)
- **第三方：** [Caprock 的桌面 App 比較](https://caprock.dev/guides/coding-agent-desktop-apps/)，用於平台支援資訊。Caprock 本身是競爭廠商。
- **帳戶切換工具：** [claude-account-switcher](https://github.com/Symbioose/claude-account-switcher)、[claude-swap](https://github.com/realiti4/claude-swap)
