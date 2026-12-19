# MemoFlow × Memos「完整可用」實作計畫

## Context

Hermes 做的 Memos 伺服器相容工作（v0.30 → 26.11.3）已全部保存在 `feat/memos-compat-history`。但新版本被一路縮成「試用版」：26.x 只能在 Android 用帳密登入、已同步筆記不能編輯或刪除、沒有附件／位置／Views 寫入／SSE，版本號還寫死成完全相等。

你的需求是「每個版本都可以在 MemoFlow 上完整使用」。核對上游 `usememos/memos` 各 tag 原始碼後確認：**這些限制幾乎都不是伺服器做不到，而是 App 這邊沒做**（`update_mask` 每版都支援單一欄位更新、PAT 在 26.x 仍可用、Views／附件／位置 API 都在、26.10.0–26.11.3 筆記 API 幾乎相同）。

目標：同一個 App 在 0.21.0–26.11.3 都能完整使用文字筆記功能（登入、讀、增、改、刪、置頂、封存、位置、附件、Views、留言、即時更新），Android 與桌面皆可，舊版行為不變。

已確認的決定：
- 由本 session 派 **Opus 子代理**實作，另派獨立子代理審查；我負責協調與驗收。
- **不動 main**，全部在新分支上做，做完再談合併。
- Space：**只求不出錯**（正確顯示、無權限時說明原因）。
- **一個階段做完就回報，你說繼續才做下一個。**
- 本計畫核准即視為核准下列範圍內的 API 層修改（`lib/data/api`、`test/data/api`）。超出範圍會先問。

## 工作方式

- **工作區**：`git worktree add D:/code/memoflow-compat-full -b feat/memos-full-compat feat/memos-compat-history`。現有的 worktree 與分支都不動。
- **每個階段的流程**：
  1. 實作子代理（`model: opus`）：先寫失敗測試再實作（TDD），只做該階段範圍。
  2. 審查子代理（`model: opus`，全新上下文，只給 diff 與上游事實，不給實作者的結論）。
  3. 有阻擋就退回修正，**最多兩輪**；仍不過就停下來向你說明，不硬闖。
  4. 我自己跑 `flutter analyze` 與測試確認，再用明確路徑 `git add`、檢查 `git diff --cached`、commit（`feat:`／`fix:`）。**不 push、不開 PR。**
  5. 回報：做了什麼、測了什麼、沒測什麼、剩下的風險。
- **Flutter**：一律用 釘選的 Flutter 3.41.9（PATH 上的 3.47.1 不用）。
- **架構守門**：`test/architecture` 失敗就改程式碼，不放寬 allowlist。
- **不碰**：main、正式服務、Zenfone 實機、任何憑證檔內容。

## 階段

### 階段 0：準備與基準
- 建 worktree；把設計文件寫進 `openspec/changes/memos-full-compat/`：本計畫、停用功能清單、上游事實（來源 `scratchpad/memos_upstream_facts.md`，scratchpad 會被清掉所以要搬進 repo）。
- 跑一次完整 `flutter test` 記錄**基準**（已知既有失敗：Windows CRLF 下的 macOS 架構守門、shader-format），之後只看「新增的失敗」。
- **修 26.11.3 登入 PAT 清理**（安全項，Hermes 卡住的地方）：依 canonical endpoint 比較「驗證成功後實際生效的版本」決定是否送撤銷，不再比帳號 metadata 組合；在傳輸層補兩個反例測試（端點被改回舊版時 DELETE 次數為 0；同版本重驗時只撤銷本次簽發的 PAT）。
  - 檔案：`lib/state/system/session_provider.dart`、`test/state/system/session_provider_test.dart`

### 階段 1：版本與能力層
- `parseMemoApiVersion`（`lib/data/api/memo_api_version.dart`）改成**範圍判斷**：`0.31.x`、`26.10.x`–`26.11.x` 都對應到路由族，不再只認三個字串；未知的更新版本走「最新已知路由族 + 明確提示未驗證」，不直接拒絕。
- **能力旗標集中在既有的 `MemosRouteAdapter`**（`lib/data/api/server_route_adapter.dart`，已有 `usesMemoViews`、`apiPrefix`、`supportsMemoParentQuery`），新增：`listMemosIncludesComments`（≥26.11.2）、`hasCommentEndpoints`（≤26.11.1）、`deleteCascadesComments`（≥26.10）、`sseEventsCarryMemoName`（僅 v0.30）、`usesChunkedUpload`、`usesUsageLimits`、`supportsSpaces`。
- 移除試用開關 `isCalendarTextPilot`／`usesGuardedTextWrites`／`isV031AndroidTextPilot`／`isCalendarAndroidPilot` 的「版本等於」判斷，呼叫點改讀能力旗標（此階段**行為先不變**，只換判斷來源；實際解除限制在階段 3、5）。
- 手動選版清單補上 26.x。
- 檔案：`memo_api_version.dart`、`memo_api_discovery.dart`、`memo_api_probe.dart`、`memo_api_facade.dart`、`server_route_adapter.dart`、`lib/state/memos/memo_sync_constraints.dart`；測試 `test/data/api/server_route_adapter_test.dart`、`v2610_discovery_test.dart`。

### 階段 2：同步佇列重設計（分三步，各自實作＋審查）
- **2a 欄位級任務**：`update_memo` 的 payload 明確記錄每個欄位的變更意圖（沿用已有的 `content_changed`／`visibility_changed`／`location_changed` 旗標），送出時 `update_mask` 只含變更欄位；ACK 逐欄位確認。
- **2b 舊任務作廢**：同一筆記同一欄位，較新的任務 ACK 後，較舊且未送的任務該欄位作廢（沿用已有的 `superseded_*` 機制並擴及位置），不再靜默蓋回。舊格式任務（無意圖旗標）保留原 payload 進「待檢視」，不丟資料。
- **2c 遠端刪除與還原**：只在 exact UID GET 回明確 not-found 時才清本機；creator 以 `users/{username}` 比對（修 v0.27 起的舊 bug）；歷史版本／回收桶還原改走一般佇列。
- 檔案：`lib/state/memos/memos_remote_sync_outbox.part.dart`、`memos_remote_sync_state_sync.part.dart`、`remote_sync_mutation_service.dart`、`lib/data/db/outbox_db_persistence.dart`、`app_database_write_dao.dart`、`lib/data/api/memos_api/memos_api_memos.dart`
- 測試：`test/state/memos/remote_sync_superseded_fields_test.dart`、`remote_sync_create_memo_attachments_regression_test.dart`、`sync_queue_controller_test.dart`；新增反例（舊任務晚送、離線連改兩次、他端修改或刪除）。

### 階段 3：解除寫入限制
- 拿掉 26.x 全面唯讀（`calendarAndroidReadOnlyProvider`、`ensureCalendarMemoMutationAllowed`、`_ensureTimelineWritable`、`calendarReadOnlyError`、`isCalendarPrivateText` 的建立限制）。
- 編輯只送 `content`；可改可見度、置頂、封存；可建立公開／受保護筆記。
- 刪除：`deleteCascadesComments` 為真時，確認對話框顯示「會一併刪除 N 則留言」（`comment_count`）。
- 調整時間改用 `create_time`（`display_time` 每版都被拒絕）。
- 恢復同步佇列重試／刪除、flomo 與 Swashbuckler 匯入；拿掉 v0.31 Android 的還原暫停。
- 檔案：`lib/state/memos/memo_mutation_service.dart`、`memo_timeline_provider.dart`、`memos_api_provider.part.dart`、`note_input_controller.dart`、`sync_queue_controller.dart`、兩個 import controller；畫面 `lib/features/memos/{memo_detail_screen,memo_editor_screen,memos_list_screen,recycle_bin_screen,draft_box_screen,memo_version_preview_screen}.dart`；新字串加進 `lib/i18n/*.yaml` 三份。

### 階段 4：補功能（每項一個實作＋審查）
| 項目 | 做法 | 主要檔案 |
|---|---|---|
| 位置 | 拿掉 `v031AndroidLocationWritesPausedProvider` 與 `_V031AndroidLocationWritePaused` | `memos_v031_android_text_pilot.part.dart`、outbox |
| 附件 | 26.x 分塊上傳（每請求 4 MiB、chunk 2 MiB）、限制讀 `USAGE_LIMITS`、`SetMemoAttachments` | `memos_api_resources.dart`、`memos_remote_sync_attachments.part.dart` |
| Views | 新增／改名／刪除／排序走 `…/users/*/views`；日期 View 用 `nextPageToken` 真分頁 | `user_settings_provider.dart`、`memo_search_coordinator.part.dart`、`shortcuts_settings_screen.dart` |
| 留言 | ≤26.11.1 用 `/comments`；≥26.11.2 用 `parent` 篩選＋`CreateMemo{parent}` | `memos_api_memos.dart`、詳情頁 |
| 關聯 | 26.x 開放寫入 | `memos_relations_provider.part.dart` |
| SSE | v0.31／26.x 收到 `memo.changed` 觸發一次增量同步 | `memos_live_refresh_api.dart` |

### 階段 5：登入方式與平台
- 拿掉 `session_provider.dart` 裡「26.x requires Android Auto password login」；開放 PAT 登入與手動選版；`memo_api_probe.dart` 的 26.x 直接失敗改成真的探測（純文字建立／讀回／刪除）。
- 桌面多視窗：從 `wip/v031-desktop-multiwindow` 移植 #2（過期視窗採用最新狀態）與 `memo_login_dispatch.dart`；補完 #3 三個例外路徑（僅存在記憶體的拒絕、HTTP redirect 繞過 gate、除錯探測殘留資料）。
- 檔案：`session_provider.dart`、`lib/data/api/memo_login_dispatch.dart`、`password_sign_in_api.dart`、`memos_api_client.dart`、`lib/application/desktop/desktop_window_manager.dart`、`lib/features/auth/login_screen.dart`

### 階段 6：Space（只求不出錯）
- 模型接受 `SPACE` 可見度與 `space` 欄位，列表／詳情正確顯示；無權限修改時（非成員）顯示清楚原因而不是通用錯誤。不做建立、移動、成員管理。
- 檔案：`lib/data/models/memo.dart`、`local_memo.dart`、`memos_api_memos.dart`、`sync_error.dart`

## 驗證

每個階段結束都跑（在 `D:/code/memoflow-compat-full/memos_flutter_app`）：
1. `flutter analyze` 無新問題。
2. `flutter test test/architecture`、`flutter test test/data/api`（CI 必跑的兩組）。
3. 該階段相關目錄：`test/state/memos`、`test/state/system`、`test/features/memos`、`test/features/auth`、`test/features/settings`。
4. 階段 3、5 結束時跑完整 `flutter test`，與階段 0 的基準比對。
5. **每個版本族都要有 fixture 測試**：v0.30、v0.31、26.10.0、26.11.1、26.11.2、26.11.3，加一個舊版（0.23／0.29）回歸。

真實環境驗證（階段 3、4、5 結束時各一次，其餘階段不跑）：
- **測試 VM** （內部測試機）：只用既有測試實例（15232 v0.30、15233 v0.31、15234 26.10.0、15235 26.11.3），用一次性測試帳號做 API 層驗證，結束後只清自己建的資料並讀回確認。需要 26.11.0／26.11.2 實例時會先問你再架。
- **Pixel_10_Pro 模擬器**：登入、新增、編輯、刪除、下拉、冷啟。
- **Windows**：階段 5 用 `pwsh .\tool\build_windows.ps1` 建置，主視窗＋設定視窗雙開驗多視窗登入。
- 每次回報會分開寫「fixture／VM API／Pixel／Windows」各層的結果，沒測的明講沒測。

## 風險
- 階段 2 改動同步核心，是最可能出回歸的地方，所以拆三步、每步獨立審查，並保留舊格式任務不丟。
- 上游事實中「26.11.0–26.11.3 可共用一套程式碼」是依原始碼推論，階段 1 會用 fixture 驗證，階段 3 在 VM 上實測。
- CI 釘 Flutter 3.38.5，本機用 3.41.9；此分支的 workflow 檔暫不動，合併前再統一。
