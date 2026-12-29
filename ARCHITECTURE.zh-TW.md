# AgentBridge 技術架構與設計

[英文版](ARCHITECTURE.md)

```mermaid
flowchart LR
    App[SwiftUI App] --> Core[AgentBridgeCore]
    CLI[agentbridge CLI] --> Core
    Core --> Runner[SafeProcessRunner]
    Runner --> Codex[Codex CLI]
    Runner --> Claude[Claude Code CLI]
    Core --> LocalHTTP[LocalModelClient loopback HTTP]
    LocalHTTP --> LocalServer[Ollama or compatible local model server]
    Core --> Compression[Readable context projection and preview]
    Core --> Git[WorkspaceManager isolated Git clone]
    Core --> PrivateData[(Private Application Support data)]
    PrivateData --> Sessions[Session and audit metadata]
    PrivateData --> Settings[Settings and account profiles]
    PrivateData --> Ledger[Account-scoped Claude API ledgers]
    PrivateData --> Usage[Local usage controls and alert history]
    Core --> UserRoot[(User-selected workspace data root)]
    UserRoot --> Workspaces[Isolated session workspaces]
    UserRoot --> Memory[Shared App and CLI memory]
    App --> Terminal[SwiftTerm embedded PTY]
    Terminal --> Codex
    Terminal --> Claude
```

圖示中的 provider CLI、SwiftTerm 與 AgentBridgeCore 都在使用者的 Mac 上執行。使用者自選資料夾存放隔離工作區、共用記憶、討論與任務看板；私有設定、帳戶資料、工作階段／稽核中繼資料、用量控制、API 帳本、擴充功能政策與執行同意，以及自主執行狀態留在 Application Support。模型請求依選定的官方 CLI 傳送至對應 provider。

## App icon 設計

![AgentBridge macOS app icon](Assets/AppIcon-1024.png)

Icon 以深靛藍底色呈現兩個不同助理節點，透過一道明亮的弧形橋接，代表 Codex 與 Claude 共用專案脈絡。1024×1024 PNG 是來源資產；打包腳本會產生 macOS `.icns` 並放進 App bundle。

## 目標與實作方式

AgentBridge 0.24.2 是獨立的 SwiftPM Repository，提供共用 `AgentBridgeCore`、`agentbridge` CLI 與原生 SwiftUI App。App 和 CLI 共用已保存的工作區資料根目錄，以及私有設定、帳戶、工作階段索引、稽核、用量控制與 API 帳本。App 預設使用英文，並內建英文與繁體中文資源，可在 App 內選擇並保存語言。Core、CLI 與 App 的訊息原文一律是英文；繁體中文放在 `zh-Hant.lproj`，以整句或整句範本（例如 `Loaded %@ turn(s)`，其中擷取的值會再各自翻譯）對照。`en.lproj/Legacy.strings` 保留舊的中文對英文條目，讓這次改版前已保存的稽核事件在英文介面仍顯示為英文。CLI 只輸出英文。設定精靈會續接尚未完成的首次設定，也可從標題列重新開啟；`SetupWizardFlow` 將必要的工作區限制與選用的 CLI／登入狀態摘要做成可測試的核心邏輯。App 的內嵌終端使用 SwiftTerm 1.20.0；Release bundle 由 `scripts/package-app.sh` 組裝，不維護兩份 Xcode 專案設定。

供應商整合透過本機官方 CLI 執行：Codex 使用 `codex exec --json` 或原生互動 CLI，Claude Code 使用 `claude -p --output-format stream-json` 或原生互動 CLI。程式不匯出或複製 OAuth 憑證，也不把 CLI session ID 當成跨供應商記憶。此專案使用 Swift 管理本機程序，不另外引入 Codex/Claude SDK runtime。選用的模型與推理強度會先驗證為單一安全參數，再以 Codex 的 `-m` 與 `-c model_reasoning_effort`，或 Claude 的 `--model` 與 `--effort` 傳給唯讀、修改、對話與原生終端執行，永遠不會傳給用量終端；CLI 拒絕的模型會讓執行失敗並顯示 CLI 的訊息，不會改用其他模型。

官方 CLI 參數與驗證行為會演進。實作查核所依據的官方來源及當時本機版本列於 README；事件解析採 fail-closed，未知登入方式、事件格式錯誤或缺少成功事件都不會被推定為成功。使用者執行前仍應確認目前安裝版本支援 README 中列出的選項。

## 模組責任

| 模組 | 責任 |
| --- | --- |
| `Models` | provider、設定、帳戶、工作階段、權限、事件及錯誤型別 |
| `SafeProcessRunner` | 以 executable 和 argv 啟動程序；有界 I/O、程序群組、逾時、取消及 PTY 前景交接 |
| `ProviderAdapters` | 建立安全參數與環境、辨識登入方案、解析事件與供應商費用 |
| `WorkspaceManager` | 在使用者自選的工作區資料根目錄建立獨立 detached Git clone、移除遠端、停用 Git hooks，並驗證固定提交 |
| `AuditStore` | Application Support 中的私有設定、session/event JSONL、跨程序檔案鎖、單一執行租約及取消標記。session 索引超過 2 MiB 時會壓縮成每個 session 一行；稽核檔滿時會縮短較舊的 `run.output` 事件文字（不刪除事件本身），不再直接失敗；解碼後的索引與事件在檔案未變動前會重複使用 |
| 工作區根目錄設定 | 將使用者選擇的資料夾私下保存供 App 與 CLI 共用；變更時安全複製既有工作區與記憶，不刪除來源資料 |
| `AccountProfileStore` | provider 帳戶標籤、選取狀態、分離 CLI 設定目錄及逐帳戶記憶同意 |
| `SharedMemoryStore` | 依 canonical Repository 路徑及固定提交儲存跨供應商回合與使用者備註 |
| `ProjectMemoryStore` | 依 canonical Repository 儲存明確選取的回合／備註交接，並保留來源／目標提交 provenance |
| `ProjectHandoffMarkdownStore` | 將遮蔽後的同提交 provider 交接歷程以 Markdown 保存在 `<所選根目錄>/handoffs/`，依 canonical Repository 與固定提交分組；單筆上限 16 KiB，歷程上限 512 KiB |
| `RunGate` | provider 程序啟動前的最後檢查：各帳戶的執行次數與 token 上限，以及 Claude API 花費預留；本身不保存狀態 |
| `ParallelTaskBoard` | 記錄實際啟動的 App/CLI 操作、工作階段狀態、核准、進度、取消及結果參照 |
| `ExtensionPolicyStore` | 保存惰性 descriptor metadata 與明確的每專案狹窄授權；不會啟用或執行 provider extension |
| 自主編排 | 驗證模型產生的任務圖、綁定核准、排程相依任務與有限次審查修正，並保存流程狀態 |
| 擴充執行器 | 保存 Skill 快照與 MCP 啟動設定，另行要求綁定摘要的執行同意 |
| MCP 代理／Mac Control | 依有效授權過濾工具與呼叫；Mac Control 另強制限制目標 App 及觀察／控制模式 |
| `APISpendLedger` | 每個帳戶一份 Claude API 帳本：保守預留時一次寫入即同時檢查月上限與選用的 UTC 日／工作階段上限，並阻擋並行呼叫及處理結算；內建帳戶沿用舊版 US$140 上限 |
| `UsageControlStore` | 逐帳戶執行次數上限與 USD 上限設定、門檻去重，以及有筆數上限的設定稽核 |
| `OutputRedactor` | 遮蔽常見 token 格式與本次已知 API key |
| CLI / SwiftUI App | 共用對話、帳戶切換、記憶管理、內嵌終端與單次 API 確認介面 |

## 工作區資料與私有 App 資料

第一次啟動且沒有可用工作區根目錄時，App 會自動開啟設定精靈並要求使用者選擇或建立資料夾；設定完成前不會建立工作階段。精靈會在重啟後續接尚未完成的首次流程。有可用根目錄的既有安裝不會被打擾，可用標題列的「設定精靈」重新開啟。工作區是唯一必填項目；CLI 尋找、帳戶登入檢查與用量控制可先略過，最後摘要會清楚標示尚未完成項目。精靈不會自動執行 provider 工作或傳送模型請求；儲存帳戶或預設設定時可能會準備本機工作階段。只有使用者明確按下按鈕後，才會啟動官方 CLI 進行登入或狀態檢查。供應商與 CLI 路徑在明確儲存前都只是草稿；重新開啟精靈不會變更既有 provider 模式或每個帳戶的記憶同意設定。

App 與 CLI 共用已保存的根目錄。CLI 可用 `agentbridge workspace set /absolute/path/to/folder` 設定，並以 `agentbridge workspace show` 查看；需要該資料夾的命令若發現尚未設定，會顯示可直接執行的設定指令。

使用者選擇的資料夾採用 `<root>/workspaces/<小寫工作階段 UUID>/` 存放每個工作階段的獨立 Git 複本，以 `<root>/shared-memory/` 存放 App/CLI 共用對話記憶，以 `<root>/discussions/` 存放先聊天後選專案的討論，以 `<root>/discussion-attachments/` 存放這些討論附加的圖片，以 `<root>/handoffs/` 存放同提交 provider 交接 Markdown，並以 `<root>/task-board/` 存放平行任務看板。App 設定、帳戶設定資料、各 provider CLI 專用的 profile 資料夾（CLI 會在其中保存該 profile 的登入資料）、工作階段索引、稽核事件、用量控制、預算帳本、擴充功能政策授權、啟用擴充功能的執行同意及自主執行狀態，仍存放在私有的 `~/Library/Application Support/AgentBridge`，因為自選資料夾可能被同步或共享。舊版本將擴充功能政策與執行同意存放在自選資料夾；首次啟動時，若私有位置尚無文件，通過該儲存區完整性檢查的舊文件會一次性匯入私有資料。無效的舊文件會被略過，舊副本永不修改或刪除。已選根目錄也會保存在該私有資料夾。

變更根目錄時，AgentBridge 會將既有工作區、共用記憶、討論與任務看板記錄複製到新位置，再以單次寫入更新既有工作階段記錄以指向新副本。根目錄會先於工作階段記錄保存，因此中斷時工作階段仍使用先前完整的副本；再次選擇同一根目錄即可完成更新。舊資料夾仍保持原樣。若目的地已有不同內容的工作區、記憶檔、討論或任務記錄，遷移會停止且不會覆寫任一副本。新根目錄不能位於目前或先前根目錄中任何由 AgentBridge 管理的資料夾內。新工作階段會建立在目前所選的根目錄。變更的是存放位置，不會改寫工作階段的來源 Repository 路徑或固定提交版本。若根目錄位於 iCloud Drive、Dropbox、OneDrive、Google Drive 或 Box，App 與 CLI 會提出警告但不拒絕：逐字稿、共用記憶與工作區副本會因此離開這台 Mac，而檔案鎖只能協調同一台 Mac 上的程序。

## 會話、隔離與切換

建立 session 時，AgentBridge 讀取來源 Repository 的已提交版本，在 `<selected root>/workspaces/<小寫工作階段 UUID>/` 建立獨立 clone，並記錄完整 commit hash。唯讀為預設。隔離變更工作階段只支援訂閱模式，使用同一個固定 clone，且 provider 寫入前必須先檢視並明確核准工作計畫。Codex 使用官方 `workspace-write` sandbox；Claude 使用 `acceptEdits` 與狹窄工具允許清單。原生互動 TUI 是另一種模式。切換 Codex/Claude 或切換帳戶時，以同一來源路徑和原固定提交建立或重用對應工作階段，來源 Repository 的 HEAD 即使後續改變也不會偷偷改變既有對話範圍。未提交與未追蹤檔不會複製。

每個 session 綁定建立時所選的 provider 帳戶，也同樣綁定當時選定的模型與推理強度；未選擇代表 CLI 預設，在此功能之前建立的 session 也是如此。自主工作流程的角色綁定帶有同樣的設定，且只有在有設定時才納入計畫摘要值，因此先前核准的計畫摘要值不變。切換帳戶後，舊 session 不會改用新帳戶續行；需切回原帳戶或建立新的 session。Codex 和 Claude 各自有內建「目前本機登入」 profile，以及可選擇新增的獨立 profile。新增 profile 使用專屬 `CODEX_HOME` 或 `CLAUDE_CONFIG_DIR`，憑證由官方 CLI 建立及讀取，AgentBridge 不解析或複製憑證。內建帳戶不提供重新登入按鈕，避免改動既有登入。

### 變更審查、驗證、任務與擴充政策

專案需求（唯讀執行、計畫草稿和變更執行）可以附帶圖片。Claude 和 Local 直接在請求中收到圖片；Codex 則讀取該次執行專用暫存目錄中的私密複本，該目錄位於工作區之外，無論執行如何結束都會刪除複本。圖片不會進入工作區、共用記憶、交接或稽核事件；儲存的回合與稽核事件只記錄張數。`@path` 參照由核心在送出時解析，範圍是固定提交版本的一般檔案；在變更工作階段中，另加未被忽略的新檔案。Codex 和 Claude 只會收到以標記分隔的路徑清單，不含內容。對 Local，檔案內容會經過 Local 修補所用的檔案檢查和輸入預算。沒有對應檔案的參照會保持為一般文字。自主工作流程不解析參照。

變更流程會將計畫摘要綁定工作階段；計畫內容變更會使先前核准失效。模型可依簡短需求草擬計畫的標題、摘要與步驟：這是同一工作階段、同一固定工作區中的一般無狀態唯讀供應商執行，使用唯讀參數（Codex `read-only` sandbox，或 Claude 以 `dontAsk` 搭配 `Read,Glob,Grep`），絕不使用變更參數，也不含共享記憶或 handoff。它會占用執行名額與工作階段租約，並像其他執行一樣被記錄，只回傳經嚴格解析的草稿；計畫仍須由使用者編輯、儲存並核准。除非計畫選擇包含，否則變更執行看不到共享記憶或專案 handoff：這些記憶由先前的執行寫入，且其資料夾可能被同步，因此只有在明確要求時才會進入會修改檔案的執行。核准這類計畫時會記錄當下記憶的摘要；若記憶已不相符，執行會被拒絕，記憶變更後需重新核准。唯讀執行與自主流程不變；後者原本就在核准時綁定記憶快照。修改留在隔離工作區，不會寫入來源樹。App 提供完整逐檔 diff、單檔／全部還原與 patch 匯出。驗證是由使用者另行啟動的程序，不在工作階段工作區執行，而是在由固定提交版本加上完整 patch 建立的拋棄式副本中執行，因此通過驗證的內容就是摘要涵蓋的內容。未變更的指令碼仍會執行 patch 修改的程式碼，所以驗證在 Seatbelt 設定檔（`sandbox-exec`）中執行，無法使用時會拒絕執行：它無法讀寫家目錄、資料根目錄與來源 Repository，只能寫入該副本、`/tmp` 及每位使用者的暫存與快取資料夾，也無法傳送 Apple 事件或啟動 `launchctl`、`open`、`osascript`、`security`。網路仍保持開啟，以便全新副本取得相依套件；macOS 不允許巢狀沙箱，因此會自行啟動沙箱的工具須在設定 `AGENTBRIDGE_VERIFICATION_SANDBOX` 時關閉該功能，`.codex/ci.sh` 會對 SwiftPM 傳入 `--disable-sandbox`。預設為 `.codex/ci.sh`，且因供應商可編輯工作區，只有它仍是固定提交版本中的可執行檔時才會執行，變更過的指令碼需以自訂命令核准後執行；自訂 executable 路徑和 argv 必須明確核准，並直接傳入程序，不經 shell 拼接。被 Git 忽略的工作區檔案不會複製，因此驗證看不到它們；檢視畫面會列出它們，若驗證改變了副本的 diff 即視為失敗，且因受驗證程式可寫入副本的 Git 設定，會先重新檢查這些設定。建置快取不會在兩次驗證之間保留。接受或套用必須先成功驗證與目前 diff 完全相同的內容；若有過長或非 UTF-8 檔案未完整顯示，還需另行確認，且確認綁定該摘要。套用前檢查來源 Repository 是否仍有此工作階段的 base commit，並在具名本機 branch 上從該提交建立未提交 worktree；來源可以已經前進，其自身的工作目錄不會被變動。AgentBridge 不會自行 commit、push 或 merge；只有使用者確認的拉取要求動作會在該 worktree 中 commit 並 push（詳見下方）。

活動時間軸呈現排序後且已遮蔽的 `AuditEvent`，provider 輸出只在官方 CLI 確實回報時才顯示。任務看板保存每個實際啟動的操作、進度、核准狀態、終止狀態及 diff／驗證參照。App、CLI 與自主流程合計最多同時進行三個供應商執行（唯讀、變更、驗證與討論執行；本機模型的討論回合與互動終端機不計入）。手動啟動的執行在三個名額都被占用時會立即失敗，讓使用者決定要停止哪一個；已核准的自主流程則會等待空出的名額，取消時停止等待。每個執行持有工作階段租約，再加上私有根目錄中三個名額鎖檔之一；檢視差異、核准計畫、接受變更等短操作只取工作階段租約，不受此上限阻擋，因此上限跨程序有效，程序當掉也會釋放名額。同一個租約也會阻止同一工作階段重複執行。取消與執行租約以各工作階段為範圍。若工作階段仍標示為執行中，但其租約已可取得，表示執行它的程序已停止；下次列出工作階段或變更資料根目錄時，它會被標示為失敗。未啟動的操作不會被記為執行中。

匯入的 GitHub issue 會透過使用者自己的 `gh` 讀取一次，來源是工作階段儲存庫的 GitHub 遠端，或 `gh` 已登入之 GitHub 主機上的網址。是哪個 issue 以回應本身的網址為準；若是拉取要求的網址則拒絕。文字會先遮蔽再截短，放在無法自行結束的引用區塊中，並標明為他人撰寫。`FileReferenceSyntax.withoutReferences` 會在每個可能開始檔案參照的 `@` 前加上反斜線，解析器本來就會拒絕這種寫法，因此 issue 無法指定檔案，使用者自己的參照仍然有效。檢視草稿檔會保留加入了哪些 issue，供拉取要求選用的 `Refs` 行使用。

舊版擴充描述資料與每專案政策授權仍只是中繼資料。獨立的擴充執行器可匯入真正且有大小限制的 Skill 指令快照，或已安裝的本機 stdio MCP 設定。啟用時須依專案、供應商與帳戶檢視摘要並明確同意執行。Skill 指令加入受管理提示；MCP 伺服器透過每次執行的代理啟動，依核准工具清單過濾工具發現與呼叫。Mac Control 另有目標 App 限制、畫面／輸入同意、即時撤銷與取消；截圖包含整個主螢幕。不修改供應商全域設定、不安裝套件，也不執行 Skill hooks／腳本。詳見[自主工作流程與擴充執行](docs/AUTONOMY_AND_EXTENSIONS.zh-TW.md)。

自主規劃使用唯讀訂閱工作階段，並嚴格驗證產生的任務圖。使用者核准會綁定來源提交、角色帳戶、任務提示、修改範圍、擴充、共享、驗證程式及執行上限。排程器平行執行獨立調查，再協調隔離實作與完整 diff 審查，並限制修正輪數。流程可執行已核准的驗證，但不自動接受或套用結果。綁定變更、前置任務失敗、無效審查或取消都會停止後續工作。持久化狀態與 CLI 共用，中斷流程不自動重跑。

方案與帳戶資訊只顯示官方 CLI 驗證狀態實際回報的欄位。Claude CLI 可回報登入帳號和訂閱方案；Codex CLI 若未提供方案欄位，畫面不自行推測。建立其他帳戶時，使用者必須在官方登入流程完成登入。

Local 隔離變更工作階段可在訂閱或 Claude API 用量模式下使用，且不提供原生互動終端。草擬計畫只會把使用者需求和工作區候選路徑傳到本機回送模型。寫檔前必須明確核准計畫，並由使用者選取 UTF-8 一般檔案和明確列出的新相對路徑；不會包含共享記憶或工具。Local 模型必須回傳含摘要與已選檔案操作的嚴格 JSON 單一物件，提供完整檔案內容而非 diff。Core 會驗證完整回應、限制路徑在隔離工作區內、拒絕被忽略檔案、符號連結、超出預算或過大的內容，並在寫入失敗時回復。請求預覽以每位元組一個 token 計算上下文視窗減去輸出保留量及 512 token 緩衝，最多 2 MiB。每次執行都會消耗計畫核准並使驗證失效；修復失敗驗證時只傳送有界輸出尾端和選填備註。

## 共用記憶

App 與 CLI 的唯讀聊天回合只在 provider 執行成功後寫入 `<selected root>/shared-memory/`；兩者使用相同的自選根目錄。記憶範圍由來源 Repository 的 canonical 路徑及建立 session 時固定的 commit hash 組成，同一固定版本可由 Codex 與 Claude 共用。工作區資料根目錄不屬於記憶索引；選擇不同根目錄不會改變記憶識別。更換來源路徑或 commit 會得到另一份記憶。記憶內容包含明確送出的提示、成功回應及使用者備註，經敏感字串遮蔽、Unicode 安全截短及大小/回合數上限後寫入 owner-only 檔案。

跨提交延續必須明確操作。使用者從來源工作階段選取 App 保存的回合與／或備註，並指定相同 canonical Repository、不同固定提交版本的目標工作階段；目標綁定帳戶也必須允許共用記憶。交接存於 `<selected root>/shared-memory/project-handoffs/`。只有符合目標 commit 的交接會進入目標工作階段下一次允許的提示，包含所選文字及來源／目標 provenance，並標示為有 16 KiB 上限的不可信歷史 JSON。原生 TUI transcript 永不匯入。

同一提交的 provider 切換是另一條較輕量的路徑。專案對話的快速接續會將遮蔽後的 Markdown 條目附加到 `<所選根目錄>/handoffs/`（依相同 canonical Repository 與固定提交），再切換到或建立目標 provider 帳戶的工作階段。除非使用者為該帳戶關閉，否則共用記憶是開啟的；若已關閉，同一次點擊會將其開啟，條目無法儲存時則恢復為關閉。寫入條目不會呼叫任何模型或 API，因此額度用盡後仍可使用；「已完成」、「下一步」與提示欄位留白時，由本機產生保守的預設文字。受管理的 App 與 CLI 對話只載入最新一筆，並視為不受信任的歷史內容，且僅在工作階段綁定的帳戶允許共用記憶時載入。建議提示可填入空白的 App 輸入框供檢視，絕不會自動送出。切換時不會複製來源工作階段工作區中未提交的檔案。清除某提交的共用記憶時也會清除這份歷程；變更根目錄時會與其他資料一併複製。原生 TUI 工作階段不會自動注入；使用者可在 Finder 顯示該檔案或複製最新條目。

內建帳戶與新建帳戶預設都允許讀取和保存 AgentBridge 共用記憶。使用者可在每個帳戶設定中關閉；關閉不會刪除歷史內容，只會停止該帳戶自動載入或保存回合。既有帳戶的已儲存同意設定不會因更新而改變。記憶可在 App 內查看或清除。

provider CLI 決定原生互動 TUI transcript 是否保存。AgentBridge 不會截取一般 TUI 畫面或解析供應商 session 檔；訂閱用量的獨立解析流程見下文。互動工作階段開始時，若帳戶允許共用記憶且已有內容，AgentBridge 會以私有、短暫 context 檔提供歷史資料，結束後刪除檔案。互動期間新增的 TUI 文字不會自動回寫；使用者可在備註區手動保存交接重點。記憶內容是歷史資料，provider 提示要求其不得覆蓋權限、政策或付款規則。

## 執行安全與權限

非互動程序使用直接 executable/argv，不經 shell；提示透過標準輸入提供。子程序環境採白名單，不繼承 API key、proxy 或雲端憑證。輸出與錯誤緩衝有上限，稽核事件會遮蔽常見祕密。執行有每 session 租約、取消標記、程序群組終止及 bounded escalation。每次執行的逾時由 AgentBridge 自己執行，因此每個供應商與驗證執行，以及 App 或 CLI 為了檢查或測試而自行啟動的每個 MCP 伺服器，另有一個位於獨立群組的小型 shell 看門狗：App 或 CLI 一旦停止（即使是 SIGKILL），它會在數秒內結束該執行的程序群組；執行結束後它也會自行退出。供應商執行期間由 AgentBridge 代理啟動的 MCP 伺服器，會留在該執行的群組中並隨之結束。原生互動 TUI 也有同樣的看門狗：在 Terminal 中啟動它的 CLI 被結束時，shell 會收回終端機，否則 TUI 會被遺留下來；在 App 內，PTY 關閉時的 SIGHUP 本來就會結束它。CLI 的 SIGINT/SIGTERM/SIGHUP 也會轉為取消。

唯讀 Codex 非互動使用 read-only sandbox 且不要求升權；唯讀 Claude 將內建工具限於 `Read,Glob,Grep` 並使用 `dontAsk`，hooks 與未核准 MCP 仍停用。明確核准的 MCP 經過代理，因為 Claude 的 `--tools` 只限制內建工具，不能過濾 MCP。外部工具仍可能影響 Repository 以外的系統，其獨立核准能力必須保持可見。隔離變更使用 Codex `workspace-write`（Codex 自身的 macOS 沙箱），或 Claude `acceptEdits` 與狹窄內建工具。Claude 的檔案工具在其自身程序內執行，因此 AgentBridge 另以 Seatbelt 設定檔執行 Claude 變更：它只能寫入工作區、其暫存資料夾、Claude 設定資料夾、`/tmp` 及每位使用者的暫存與快取資料夾；工作區的 `.git` 為唯讀；除了 Claude 讀取登入資訊所用的登入鑰匙圈檔案外，無法讀取家目錄其餘部分、資料根目錄或來源 Repository。Claude 變更中的 MCP 伺服器經由 AgentBridge MCP 代理，沿用同一設定檔。設定檔只加入代理所需的例外：可讀取該次執行私人 MCP 資料夾中的票證及擴充功能授權，並在該資料夾寫入回條與私人家目錄；票證與授權維持唯讀。伺服器可讀取其執行檔所在資料夾與已釘選的入口腳本，但無法讀取家目錄其餘部分。包含 Mac Control 的 Claude 變更不使用此沙箱，因為設定檔會拒絕 Mac Control 需要的 Apple 事件與 Launch Services。非互動 Codex 無法在執行中提示額外權限，AgentBridge 不會繞過核准。原生互動模式保留供應商 TUI：Codex 維持唯讀，Claude 使用 Manual 權限；原生 TUI 中核准的指令可能存取工作區外檔案或網路。

Repository 指示同樣以固定提交版本為準。Codex 會自行讀取工作階段工作區中的 `AGENTS.md`。Claude 以 `--safe-mode` 或空的 `--setting-sources` 執行，會停用 CLAUDE.md 與其他自訂設定；本機模型只收到請求本身。因此 AgentBridge 會自行把工作區根目錄的 `AGENTS.md` 交給它們：唯讀、隔離變更與 API 執行放在提示最前面（共享記憶之前）；原生 Claude 終端放進 `--append-system-prompt-file` 的脈絡檔案；本機模型則放進請求中。只讀取這一個檔案，不跟隨符號連結，上限 32 KiB（較長的檔案會在 UTF-8 邊界截斷並標示已截斷）；不是一般檔案或不是有效 UTF-8 的檔案會略過。在隔離變更或互動工作區中，只有檔案仍與固定提交版本相同時才會使用，因此供應商自己的修改不會被當成專案指示傳下去。對本機模型，它最多占用一半的輸入預算，放不下時會縮短或略過。每次納入或略過都會記錄供應商、位元組數、SHA-256 與是否截斷，或略過原因，但不記錄檔案內容。Git 專案以外的聊天不會收到任何指示。

內嵌終端直接將 PTY 接到官方 CLI，不保存原始終端畫面或輸入。只有按下固定的 `/usage` 按鈕後，App 才會將有限數量的可見 SwiftTerm 列暫存在記憶體供盡力解析；辨識到用量值或 15 秒後停止取樣，再按固定按鈕可重新啟動。正規化報告產生後即丟棄原始文字，不會記錄、保存或傳給模型。SwiftTerm 不允許 OSC 52 剪貼簿讀寫及 terminal link 開啟，並限制 scrollback。獨立「本機終端機」使用者 shell 以目前 macOS 帳戶權限執行；Repository clone 不會限制其檔案或網路存取。

Git clone 停用 hooks、fsmonitor、untracked cache 及 LFS smudge，移除 origin 並使用私有 Git 設定目錄。在工作區供應商或終端機中的命令可以編輯隔離變更工作區，包括其中的 `.git`，因此 AgentBridge 檢視時絕不讀取該 `.git`。建立工作階段時，它只從來源 Repository 抓取固定的提交，存入 Application Support 下的私人 bare repository（`base-repositories/<工作階段-id>.git`），Git 會重新雜湊收到的每個物件。diff、被忽略檔案清單、還原動作、`.codex/ci.sh` 檢查與驗證用副本，都以該私人 repository 的物件與設定、工作區的檔案作為工作樹，並搭配固定提交的全新 index 執行 Git。因此工作區自己 `.git` 中的 `filter.*.clean`、`info/exclude`、index 旗標、被替換的物件或移動過的 `HEAD`，都無法隱藏修改或執行程式。工作區中若有資料夾本身是 Git Repository，檢視會停止，因為 Git 不會查看其內部。在此變更前建立的工作階段，會在第一次檢視時從來源 Repository 取得私人副本；若來源已沒有該提交，檢視會要求建立新的工作階段。未提交內容、LFS 實體檔及未另行初始化的 submodule 不會因此成為完整快照。AgentBridge 不會自動對來源 Repository 做 commit、push、merge 或清理；只有在套用 worktree 中、透過經使用者確認的拉取要求動作才會 commit 與 push。該動作只提交已驗證的檔案、不使用 force 推送，並以 `gh` 開啟 GitHub 拉取要求；每一步都記錄在工作階段上以便重試接續，且不呼叫模型。新驗證的變更也可在使用者確認後，以一個新提交加入同一個拉取要求。在變更任何內容之前，`gh` 必須回報拉取要求為開啟且屬於所記錄的 branch 與 Repository，遠端 branch 必須位於上次推送的提交，套用 worktree 也必須乾淨且位於所記錄的提交。新的 tree 是基準提交加上已驗證的 patch，在獨立的 index 中建立，並與私人 base repository 得到的 tree 比對；其父提交為所記錄的提交。提交物件會先建立並存入工作階段（`pendingUpdateCommit`），之後才變更 worktree 或 branch；移動 branch 之前與推送之前都會再次檢查 worktree 的摘要。當機後，若 branch 位於已儲存的提交，會辨識出來並只推送；若 worktree 中每個檔案都與兩個提交之一相同，會先還原再重新建立提交；其他情況一律拒絕。推送時指定確切的提交，絕不使用 force。這些指令以使用者自己的 Git 與 `gh` 執行，環境只保留 home 資料夾、PATH、SSH agent、gh 設定與 token 變數、GnuPG home 及 proxy 設定，並關閉提示與 hook，而非其他地方使用的私人 Git home。

## Claude API 額度

預設只使用官方 CLI 的訂閱登入。Claude API 只能明確切換，並且每次執行都要求 API key、單次 USD 預算和付費確認；Codex 畫面沒有 Claude API 控制項，切至 Codex 會強制回到訂閱模式。App 和 CLI 共用以整數微美元保存的 US$140 UTC 月度本機帳本。每次執行預留單次預算兩倍，以協調並行呼叫；API key 只放入該次子程序環境，不寫入設定或稽核檔。

Claude CLI 的 `--max-budget-usd` 依客戶端估算，不是供應商帳單的硬上限。有效回應的 `total_cost_usd` 用於自動結算；費用缺漏、失敗或取消時保留預算，避免把未知支出當成免費。使用者可在 App 或 CLI 依 provider 帳單手動結算，可用相同金額安全重試。帳單尚未顯示時，也可用完整預留金額保守結算以恢復 API 執行，之後不能改為其他金額。舊版本分別保存月度與日／工作階段帳本；首次使用時，每個帳戶的紀錄會依工作階段合併到單一帳本，任一舊帳本已結算的呼叫即視為已結算，舊檔案保持不變。之後若再開啟舊版本，它只會看到合併前的紀錄。API 執行不續用訂閱 session，也不會在開發測試中呼叫模型。內建 Claude 帳戶沿用舊版 US$140 本機月度帳本；每個新增 Claude 帳戶必須設定獨立月上限並使用自己的帳本，帳本建立後上限固定。App 與 CLI 共用各帳戶帳本；每次呼叫會在啟動前，針對月、選用 UTC 日與工作階段上限預留所輸入單次預算的兩倍，App 與 CLI 會在呼叫前顯示此金額。同一工作階段可進行多次付費呼叫，每次各有預留，工作階段上限會計入全部呼叫。最多允許一筆費用未確認的付費呼叫。API key 只提供給該次子程序，不會寫入設定或稽核檔。本機帳本無法查看其他工具或 AgentBridge 外部的用量；需供應商端限制時，請另在 Anthropic Console 設定。

## 用量統計與提醒

App 依選取帳戶動態統計 AgentBridge 管理的執行嘗試，顯示滾動近 5 小時、24 小時、7 天及目前 AgentBridge 工作階段，並提供 7 天活動圖表。可選擇設定訂閱和 API 的本機執行次數上限，管理執行啟動前會檢查。Claude API 另有月度已用／保留／可用額度，以及選用 UTC 日和工作階段 USD 上限。達到 50%、75%、90% 和 100% 時依帳戶及週期只提醒一次；macOS 通知為選用，門檻事件保存在有筆數上限的本機稽核歷程。這些數字只統計 AgentBridge 管理的執行和支出。儀表板與 `agentbridge usage` 也會依相同時間區間與所選工作階段，顯示每次成功的 AgentBridge 執行中供應商 CLI 回報的 Token：Claude 的 `result` 事件與 Codex 的 `turn.completed` 事件會帶有這些數字，本機模型伺服器則回報自己的計數。Codex 的輸入總數包含快取輸入，Claude 則不包含，因此兩者都以未快取輸入、快取輸入、快取寫入與輸出儲存。缺少或格式錯誤的計數會略過，不會使執行失敗；失敗的執行、互動終端機與其他 App 都不會計入。每個帳號可選擇設定近 5 小時、24 小時、7 天及目前工作階段的 Token 上限，計算所有回報的 Token（包含快取輸入），訂閱與 API 模式都適用。它們與執行次數上限一樣在每次受管理的啟動前檢查，並發出相同且不重複的 50%、75%、90% 與 100% 提醒。Token 只有在執行後才知道，因此越過上限的那次執行仍會完成，下一次才會被拒絕。

此 App 使用的官方介面沒有提供 Codex 或 Claude 訂閱額度百分比和重置週期的穩定機器可讀來源。用量面板會引導使用者查看官方 CLI `/usage` 畫面，再以 provider 專用的盡力辨識器填入統一資料卡；只會從已辨識的用量區段讀取百分比，未知欄位顯示「Not provided / 未提供」。解析器不是穩定 API，原生 TUI 仍是依據。原生互動 TUI 回合不會計入或受本機上限控制。

訂閱用量面板可透過內嵌 PTY 開啟目前所選帳戶的官方互動 CLI。命令列輔助程式會針對該帳戶重新檢查訂閱登入，套用其既有的 CODEX_HOME 或專屬 CLAUDE_CONFIG_DIR，並在全新、私有的空白暫存工作資料夾中啟動；程序結束後會刪除資料夾。Codex 使用唯讀 sandbox、不提出核准提示，並停用選用整合。Claude 使用 restricted Plan 模式，不載入內建工具、hooks 或 MCP，強制 claude.ai 登入，並設定 CLAUDE_CODE_SKIP_PROMPT_HISTORY=1。Claude 在 --print 以外拒絕 --no-session-persistence，因此終端機關閉時，AgentBridge 會以同一帳號對該資料夾執行 `claude purge --yes`，移除該資料夾在 `.claude.json` 中的信任紀錄（使用者接受 Claude 的資料夾信任提示時寫入）及任何 transcript。Claude 自行輪替的 `.claude.json` 備份可能保留該紀錄，直到被輪替掉。啟動時不提供模型提示或非互動命令。使用者看到 CLI 提示符並完成登入後，可按另一個固定 UI 按鈕送出 /usage 和 Enter。Claude API 模式會隱藏此操作，核心也會拒絕 API 模式啟動。子程序環境不包含 API key 變數。正規化報告只包含 provider、所選帳戶、已辨識的方案／用量視窗百分比／重置文字、來源、狀態和擷取時間；無法辨識的值維持空值。不會宣稱這些是結構化額度資料，也不會呼叫 API、SDK 或模型。

訂閱執行因用量上限失敗時，`UsageLimitContinuationModel`（每個視窗一個）會在記憶體中保留該請求：文字、圖片、帳戶、模型，以及工作階段或聊天的快照。只有使用者按下按鈕才會排定。只有在有排定項目時才會設定單一的實際時間計時器，於重置後一分鐘觸發；若期間睡眠，喚醒後會再等 20 秒。接著從儲存區重新讀取工作階段或聊天、設定與帳戶，任何差異都會取消並說明原因。請求會先從排定清單移除，再經由一般送出路徑送出，因此不會送出兩次。所有視窗共用的佇列讓每個帳戶一次只執行一個自動請求，並在帳戶再次達到上限時停止其餘請求。變更執行不在此列：`runChanges` 一開始就會清除核准，重新執行需要新的核准，而中斷的執行可能已修改檔案。稽核事件只記錄請求已排定、已送出或已取消。

更新檢查是對公開 GitHub releases API 的單一 HTTPS 請求，只在按下按鈕或執行 `version --check-updates` 時送出。它使用不含 cookie、憑證與快取的暫時性工作階段、固定的 User-Agent、1 MiB 上限，並只允許重新導向至 `api.github.com` 與 `github.com`。版本以數字比較；草稿與預先發布版本會忽略，且只能開啟此儲存庫的版本頁面。

## 資料與剩餘邊界

私有設定、帳戶設定資料、各 provider CLI 專用的 profile 資料夾（CLI 會在其中保存該 profile 的登入資料）、工作階段／稽核中繼資料、未送出的訊息、變更請求與差異留言（`review-drafts/`，每個工作階段一個檔案，隨工作階段刪除）、用量控制及預算帳本位於 `~/Library/Application Support/AgentBridge`，並由私有目錄權限與檔案鎖保護。隔離工作區、共用記憶、討論與任務看板位於使用者自選的工作區資料根目錄；擴充功能同意與自主執行狀態則不在其中。已選根目錄保存在私有 Application Support，讓 App 與 CLI 使用相同位置。變更根目錄會複製既有工作區、記憶、討論與任務看板並更新工作階段路徑，不會刪除原本資料。敏感遮罩採最佳努力，無法識別所有未知秘密。內建 profile 仍使用 provider CLI 原本的登入資料夾。同一 macOS 使用者也能手動更改本機資料、用量控制及帳本；此工具不適合作為多人或遠端不受信任服務。

## 建置及驗收

封裝腳本會將 `Assets/AppIcon-1024.png` 轉成標準 macOS iconset，再產生 `Contents/Resources/AgentBridge.icns` 並在 Info.plist 設定 App icon 欄位。

`.codex/ci.sh` 是主要本機驗證入口，會以 SwiftPM 的 native 建置系統及其預設的 `swiftbuild` 各建置 CLI/App 並跑所有測試，因為兩者的資源配置方式不同。`scripts/package-app.sh` 會建立未簽署的 Release `.app`，包含 CLI helper、SwiftTerm 資源及授權。正式交付需使用 Developer ID Application 憑證，先簽署嵌入的 helper，再簽署 `.app`，送交 Apple 公證、staple ticket 並驗證。SwiftPM 狀態、模組快取和 DerivedData 等建置資料放在 Repository 的 `build/`。封裝仍使用 SwiftPM 的 native backend，因為其預設 Metal shader backend 先前無法在較早的 Xcode 工具鏈編譯 SwiftTerm；該 native backend 目前已棄用，升級 Xcode 或 SwiftTerm 前要重新確認工具鏈相容性。

測試使用 mock CLI、臨時 Git Repository 和本機程序，不需要 API key、登入或付費呼叫。通過自動檢查不代表真實 provider 執行、新增帳戶登入、Anthropic 帳務或 GUI 操作已驗收；交付時分別列出各項實際結果。

官方 CLI 文件連結、建置步驟與對 CLI 限制的說明請見 [繁體中文版 README](README.zh-TW.md)。

---

### 先聊天的討論流程

本機模型傳輸與可讀上下文投影見[本機模型與上下文](docs/LOCAL_MODELS_AND_CONTEXT.zh-TW.md)。受管理的唯讀對話使用 App 歷史；壓縮後不能再續接不透明的供應商逐字稿，讓輸入預算失效。來源儲存、已同意的上下文投影及模型回報用量是分開的層次。

討論以獨立 UUID 識別，不依賴 Git；有界逐字稿放在使用者選定的資料根目錄，後續脈絡依來源與目標帳戶的逐次共享同意決定。每次使用訂閱登入、本機用量控制及不啟用工具的全新執行脈絡。檢視並核准摘要後，才建立含空白初始提交的新本機儲存庫，或只讀連結既有儲存庫，將核准內容另行複製到一般專案記憶，保留原始討論。詳見[先聊天流程](docs/CHAT_FIRST_WORKFLOW.zh-TW.md)。
