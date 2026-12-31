# AgentBridge

[英文版](README.md)

![AgentBridge macOS app icon](Assets/AppIcon-1024.png)

AgentBridge 0.26.0 是一個 macOS 14+ Swift 專案，提供共用核心、命令列工具 `agentbridge`，以及原生 SwiftUI App。它透過本機官方 Codex CLI 與 Claude Code CLI 工作；App 與 CLI 的唯讀聊天可依專案與固定提交版本共用記憶。「專案對話」提供不需來源模型／API 呼叫的快速接續，即使來源供應商額度已用盡也能切換。選填的已完成事項、下一步與提示詞可以留白；AgentBridge 會在本機產生保守備援文字，再儲存同 Repository/commit 的已遮蔽 Markdown 交接，並切換至目標帳戶。受管理的 AgentBridge App/CLI 聊天只會在工作階段綁定帳戶同意時載入最新交接作為不可信歷史脈絡；提示詞可檢查與修改，不會自動送出。切換工作階段不會複製來源工作區中的未提交檔案。原生 Codex/Claude TUI 逐字稿不會被讀取或自動注入；使用者可顯示交接檔，或複製最新交接後手動貼上與檢查。使用者也可另外選取記憶延續到不同提交版本。首次使用時，設定精靈會引導語言、供應商、工作區資料夾、CLI 路徑、訂閱登入、共用記憶與本機用量設定；日後可從 App 標題列的「設定精靈」重新開啟。CLI 會使用相同的已保存工作區根目錄。App 預設使用英文，也支援繁體中文。

AgentBridge 預設沿用官方 CLI 的訂閱登入。Codex 固定使用訂閱登入；Claude API 是可選的付費模式，必須逐次輸入 API key、單次預算並明確確認。每月 US$140 是 AgentBridge 本機帳本上限，不是 Anthropic 帳單的硬性限制。

先按 **New Chat**，不必先有 Git 儲存庫即可討論想法。方向確定後，檢視交接脈絡，再建立或連結專案。討論保留獨立逐字稿與帳戶共享同意，詳見[先聊天流程](docs/CHAT_FIRST_WORKFLOW.zh-TW.md)。

## 文件

- [本機模型快速上手：Ollama 與 LM Studio](docs/LOCAL_MODELS_QUICKSTART.zh-TW.md) · [English](docs/LOCAL_MODELS_QUICKSTART.md)
- [本機模型與可讀上下文壓縮](docs/LOCAL_MODELS_AND_CONTEXT.zh-TW.md) · [English](docs/LOCAL_MODELS_AND_CONTEXT.md)
- [架構與設計](ARCHITECTURE.zh-TW.md)
- [先聊天流程](docs/CHAT_FIRST_WORKFLOW.zh-TW.md) · [English](docs/CHAT_FIRST_WORKFLOW.md)
- [使用指南](docs/HOW_TO_USE.zh-TW.md)
- [產品差距研究](docs/PRODUCT_GAP_STUDY.zh-TW.md)
- [功能計畫](docs/FEATURE_PLAN.zh-TW.md)
- [自主工作流程、擴充執行與 Mac Control](docs/AUTONOMY_AND_EXTENSIONS.zh-TW.md)

## 快速開始

選 **Local** 可連到已啟動的 Ollama 或 OpenAI 相容本機回送服務，不需要雲端 API key。Local 支援討論、唯讀專案對話，以及經計畫核准的隔離變更。執行變更時，使用者選取要提供的檔案、檢視並核准計畫，再檢查產生的 diff；模型不會取得工具，也無法執行命令。上下文壓縮保留可讀且有來源的段落與完整當前要求，可預覽；受保護內容放不下時會停止送出。詳見[本機模型指南](docs/LOCAL_MODELS_AND_CONTEXT.zh-TW.md)。

需求：macOS 14 或更新版本、Swift 6 與 Xcode toolchain。請先安裝並登入想使用的官方 provider CLI；登入由各 CLI 管理。SwiftTerm 1.20.0 以固定版本作為 App 內嵌終端的依賴，授權見 [LICENSES/SwiftTerm-LICENSE.txt](LICENSES/SwiftTerm-LICENSE.txt)。

```sh
cd /path/to/AgentBridge
./.codex/ci.sh
./scripts/package-app.sh --app-name AgentBridge-0.26.0-dev.app
open build/AgentBridge-0.26.0-dev.app
```

`.codex/ci.sh` 建置 CLI/App 並執行核心測試；上列封裝命令會將 icon 打入未簽署的本機 `build/AgentBridge-0.26.0-dev.app`。省略 `--app-name` 時，預設輸出仍為 `build/AgentBridge.app`。發行時需使用 Developer ID 簽署、送交 Apple 公證、staple ticket 並驗證；步驟見[使用指南](docs/HOW_TO_USE.zh-TW.md)。建置與檢查不需要登入 provider、不會呼叫模型，也不會產生 Claude API 費用。CLI 位於 `build/swiftpm/debug/agentbridge`。

### 預設安全邊界

- 唯讀仍是預設。隔離變更工作階段使用固定提交的獨立工作區，寫入前必須先檢視並明確核准工作計畫，provider 編輯只會留在該工作階段工作區。
- 可檢視完整逐檔 diff、還原個別檔案或匯出 patch。接受／套用成果前，必須先成功驗證目前完全相同的 diff。套用會先檢查來源 base commit，再於指定本機 branch 建立未提交工作樹。之後可用「提交、推送並開啟 PR…」（或 `changes pr`）提交已驗證的檔案、推送 branch 並開啟 GitHub 草稿拉取要求，但必須先檢視並確認每個欄位。修正通過驗證後，可用「更新拉取要求…」（或 `changes pr --update`）以一個新提交加入已開啟的拉取要求，同樣須先經你確認。除此之外 AgentBridge 不會 commit 或 push，也絕不 merge。
- 可用「匯入 GitHub Issue…」（或 `changes issue`）把 GitHub issue 加入變更請求。它會用 `gh` 讀取一次，先顯示供你編輯，並標示為他人撰寫的引用文字；加入不會送出任何內容。
- 訂閱用量達到上限而中斷訊息、計畫草擬或聊天時，可按「於 … 自動繼續」，在視窗保持開啟的情況下，於重置後再送出該請求一次。除非你按下，否則不會啟用；付費 API 呼叫與變更執行絕不適用。
- 「檢查更新…」（或 `agentbridge version --check-updates`）只在你按下時向 GitHub 查詢最新版本，不會下載或安裝任何內容。
- 可在專案對話、計畫草稿和變更執行中附加圖片，並輸入 `@` 指定專案檔案（CLI 使用 `--image PATH` 和 `@path`）。
- 可在 diff 的特定行上留言，並把留言連同引用的行加入下一次的變更請求；在你草擬計畫之前不會送出任何內容。未送出的訊息、變更請求和留言會依工作階段保存在這台 Mac 上，重新開啟後仍會保留。
- 只有使用者明確啟動後才會驗證。預設使用 Repository 的 `.codex/ci.sh`；自訂 executable 與獨立 argv 必須先明確核准。變更過的 `.codex/ci.sh` 不會預設執行；請還原它，或以自訂命令核准。驗證在已檢視 diff 的拋棄式副本中執行，位於 macOS 沙箱內，無法存取家目錄但可使用網路，並顯示命令、退出代碼、耗時及遮蔽後輸出。
- 活動時間軸與任務看板顯示排序後的遮蔽事件，以及各工作階段實際啟動的任務記錄。最多可同時執行三個不同工作階段；取消只針對指定工作階段。
- Codex/Claude 可共用相同 Repository/commit 的 AgentBridge App/CLI 記憶。「專案對話」提供不會呼叫來源模型或 API 的快速接續，因此來源額度用盡時仍可使用；已完成事項、下一步與建議提示詞皆為選填，留白時會在本機產生保守備援內容。除非你自行關閉，否則每個帳戶的共用記憶都是開啟的；若目標帳戶已關閉，同一個按鈕會將其開啟並接續。受管理的 AgentBridge App/CLI 聊天只會在工作階段綁定帳戶的共用記憶開啟時，載入最新交接作為不可信歷史脈絡。建議提示詞可填入空白 App 輸入框供檢查與修改，絕不自動送出。切換工作階段不會複製來源工作區中的未提交檔案。原生 Codex/Claude TUI 不會自動收到交接，逐字稿也不會被讀取；可在 Finder 顯示檔案，或複製最新一筆再手動貼上檢查。延續到不同提交版本仍須明確選取 App 保存的回合與／或備註。
- 自主流程先產生任務圖供檢視，再依摘要綁定的核准執行；帳戶明確綁定、最多三個並行 agent、有限次審查修正並支援取消。成果仍留在隔離工作區，由使用者接受與套用。自主模式只使用訂閱。
- 舊版 Skills/MCP 描述資料仍是惰性中繼資料。實際 Skill 指令快照與本機 stdio MCP 設定，另須依專案、供應商和帳戶核准執行；MCP 代理強制限制精確工具清單。不自動安裝套件或執行 Skill 腳本。
- Mac Control 透過綁定目標 App 的代理，分別要求觀察與控制同意，並提供停止控制。截圖包含整個主螢幕，可能傳給所選供應商。macOS 權限須由使用者手動授予；桌面控制是 Repository 存取之外的額外能力。
- 本機終端使用目前 macOS 使用者權限；Git 隔離工作區不是作業系統層級的 sandbox。

## 查看官方訂閱用量

在訂閱活動面板開啟目前所選 Codex 或 Claude 帳戶的官方 CLI 用量終端。請等待該帳戶的 CLI 就緒並完成登入，再按終端中的固定「送出 /usage」按鈕。按鈕只會送出 /usage 和 Enter，不接受自行輸入的命令。Claude API 模式不提供此操作。

AgentBridge 會在全新且私有的空白暫存資料夾中啟動官方互動 TUI，套用唯讀限制，並使用所選帳戶既有或專屬的 CLI 設定資料夾。按下固定的 /usage 按鈕後，App 只會將有限長度的可見畫面文字暫存在記憶體，以 provider 專用的盡力辨識器填入統一資料卡；辨識到用量值或 15 秒後即停止取樣，再按固定按鈕可重新啟動。未知欄位會顯示「Not provided / 未提供」。原始 TUI 仍會留在畫面供核對。此辨識依賴 provider 畫面文字，並非穩定 API；AgentBridge 不會保存或記錄擷取文字，也不會傳給模型。CLI 結束後會刪除暫存資料夾；Claude 此用量專用啟動也會停用 prompt 歷史與 session transcript 寫入。

## 授權

Copyright (c) 2026 rudin。AgentBridge 採用 [MIT 授權](LICENSE)。

封裝的 App 包含 `AgentBridge-LICENSE.txt`，並另行保留 [SwiftTerm 授權](LICENSES/SwiftTerm-LICENSE.txt)。第三方元件保留各自的版權與授權宣告；Codex、Claude Code 與本機模型服務是獨立產品，適用各自的使用條款。

## 官方 CLI 參考

- [Codex non-interactive mode](https://developers.openai.com/codex/noninteractive) · [authentication](https://developers.openai.com/codex/auth) · [configuration](https://developers.openai.com/codex/config-reference)
- [Codex CLI](https://developers.openai.com/codex/cli)
- [Claude Code headless mode](https://code.claude.com/docs/en/headless) · [CLI reference](https://code.claude.com/docs/en/cli-reference) · [authentication](https://code.claude.com/docs/en/authentication)
- [Claude Code slash commands](https://code.claude.com/docs/en/commands)
- [SwiftTerm 1.20.0](https://github.com/migueldeicaza/SwiftTerm/tree/v1.20.0)
