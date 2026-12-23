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

## 已知限制：遠端刪除（Known limits - remote deletes，階段 2c）

以下情況目前不處理。除了特別註明的以外，都不會遺失資料：被移走的筆記進的是不會到期的回收桶，只有使用者自己能清掉。

- **登入憑證在同一次同步中忽然失效又恢復**：0.27 以上的伺服器對非作者會把封存筆記回答成「不存在」。同步在讀取前後各確認一次登入身分，中間那幾個請求若剛好被伺服器當成訪客，仍存在的封存筆記會被暫時移進回收桶。憑證恢復後的下一次同步會自動把它們接回來。
- **伺服器的身分查詢回答是本人，清單與讀取卻是訪客看到的內容**：帳號的筆記全部公開，而且有筆記在別的裝置上被封存（本機還是一般狀態）時，0.27 以上會把那些筆記暫時移進回收桶，之後的正常同步自動接回。上游原始碼裡沒有找到會出現這種不一致的情況。
- **一次缺少一半以上的筆記時，同步仍完全不動；使用者可以確認「這些筆記確實已刪除」**：提示改成帶這個動作的訊息列。按下後 App 重新讀一次清單、逐筆以名稱讀取缺少的筆記，再用對話框說明會有幾則移到回收桶；按確定才移動，移到的是同一個不會到期的回收桶。清單在這之間有變（筆記回來或又少了）時不動作，改顯示新的數字。以下情況不提供這個動作：同步中有請求被拒（401/403）、身分查詢不是本人、清單是空的、0.27 以上清單裡沒有只有本人讀得到的筆記、一般清單看起來是訪客看到的內容。所以**真的刪光全部筆記**（清單是空的）時仍然沒有出口，筆記會一直留在裝置上。提示仍是一個 App 執行期間只出現一次；確認內容只存在記憶體，App 重新啟動後要重新確認。確認時讀取的筆記數沒有上限（一般同步每次最多 20 則），確認動作本身會送出清單與逐筆 GET；其他時候 0.21–26.11.3 的請求都沒有變化。
- **帳號唯一一則非公開筆記在伺服器被刪除後不會被移走**：一般狀態的清單只回來公開筆記，而本機還有一則非公開的一般筆記不在清單裡時，整批都不處理，也沒有提示。這正是訪客會看到的清單樣子，所以不採信；保留這條規則的原因是：伺服器的身分查詢回答本人、清單與讀取卻是訪客內容的狀況若連續兩次同步都出現，沒有這條規則時 0.27 以上會把在別的裝置封存的筆記暫時移進回收桶。
- **0.24 的清單查詢退回不帶 parent 條件時**：上游 0.24.0 在那種查詢下不會列出自己的私人筆記，這些筆記會被算成缺少；超過一半時會出現「伺服器上缺少大量筆記」的提示，實際上什麼都沒少，也什麼都不會被移動。
- **提示只是首頁的 8 秒浮動訊息**：同步在背景結束時使用者看不到，事後也沒有紀錄；唯一留下的線索是回收桶項目的副標「已在伺服器上刪除」。
- **0.23 以下的編號會重複使用**：筆記回到伺服器上時一律當成另一則筆記。原本跟著筆記的提醒、收藏等資料留在回收桶項目裡，不會自動回到新出現的那則筆記上；使用者從回收桶還原時才會帶回來，而那會在伺服器上多建立一則筆記。
- **確認讀取的代價**：0.27 以上，移走筆記之前會多讀一則「只有登入者讀得到」的筆記（清單中的私人、封存或受保護筆記）來確認連線仍是本人。清單裡完全沒有這種筆記的帳號（全部公開，伺服器上也沒有其他封存筆記），本機已封存的筆記在伺服器被刪除後不會被移走，也沒有提示。每次有筆記讀到「不存在」的同步會多一個 GET。若被選來確認的筆記連作者都讀不到（例如所屬 space 已不存在的 SPACE 筆記），該帳號的遠端刪除會一直不處理。
- **RSS 項目與筆記的連結不會還原**：RSS 項目記錄「存成了哪則筆記」的欄位（`saved_memo_uid`）在筆記被移進回收桶時清空，筆記被接回或還原後不會填回去。影響只是該 RSS 項目不再記得它對應的筆記。

## 已知限制：文字筆記寫入（Known limits - text memo writes，階段 3）

細節與行為在 `disabled-features.md` 的「已知限制（第 3 階段）」。

- **v0.31 桌面仍使用保護規則**（PATCH 前先 GET），沒有改用欄位意圖規則。這個階段在桌面只有兩處請求變化：置頂建立後多一個 `update_mask=pinned` 的 PATCH；使用者明確改可見範圍時，GET 之後會送 `visibility,update_time`。
- **重試「可見範圍衝突」的保留項目不會再提醒伺服器上目前的可見範圍**（審查 S5）。使用者主動重試時，內文會寫進那則筆記，即使它已被另一台裝置改成公開。尚未處理。
- **含位置或關聯的建立整筆保留**（位置：26.x、v0.31 Android；關聯：26.x）：文字不會先建立到伺服器。含附件的建立則是文字先上去、上傳單獨保留。
- **0.21–0.30 的請求變化**：(1) 建立回 409 之後多一個 GET，比對內容與作者後才決定是否視為成功；不符時不再送 `create_time` 的 PATCH，工作保留。(2) 從佇列畫面重試 `remote_missing_memo` 的編輯、而筆記已回到伺服器時，409 之後改送那筆編輯（PATCH 欠送的欄位），不再送 `create_time`。(3) 0.24–0.30 建立時要置頂的筆記，建立後多一個 `update_mask=pinned` 的 PATCH。0.21–0.23 的置頂寫入沒有改。

## 已知限制：位置、附件、關聯（Known limits - location, attachments, relations，階段 4a）

細節在 `disabled-features.md` 的「已知限制（第 4a 階段）」。

- **v0.31 桌面仍使用保護規則**：改用欄位意圖規則會讓 21 個既有測試失敗，原因是兩套規則結清舊工作的方式不同。
- **分享的行內圖片自動寫回在 v0.31、26.x 仍停用**。
- **分段上傳沒有續傳**，整個檔案先讀進記憶體。
- **上傳失敗或上傳後的編輯被保留時**，0.31、26.x 的文字與附件清單一起等待使用者重試（0.30 以下文字照舊先送）。例外：檔案因使用量或大小上限被保留時，文字與其他檔案照常送出。
- **0.21–0.30 的請求沒有變化**：34 個動作（含附件、位置、關聯）× 10 個版本 × 2 平台，與 HEAD 匯出版逐筆比對相同。

## 已知限制：Views 與即時更新（Known limits - Views and live updates，階段 4b）

細節在 `disabled-features.md` 的「第 4b 階段後的現況」與「已知限制（第 4b 階段）」。

- **試用期間存在裝置上的 View 不會自動搬到伺服器**；之後新增的都在伺服器。
- **Views 排序只有 26.11.2 以上**；另一台裝置期間增刪 View 時伺服器拒絕整份排序，使用者要重排。
- **事件同步只讀不寫**：佇列的工作仍等一般同步送出。伺服器把所有使用者的變更都廣播給每條連線，所以事件同步至少相隔 15 秒。
- **0.30 沒有改**：0.30 的事件仍只刷新已開啟筆記的留言與表情，不觸發同步。
- **0.21–0.30 的請求沒有變化**：含 View 與事件串流動作，與 HEAD 匯出版逐筆比對相同。

## 已知限制：留言（Known limits - comments，階段 4c）

細節在 `disabled-features.md` 的「第 4c 階段後的現況（留言）」。

- **編輯／刪除留言只在 0.31、26.x**，且只對自己的留言；0.30 以下維持只能讀與新增（App 原本就沒有這兩個功能）。
- **0.31 刪除筆記後，留言在伺服器上成為一般筆記**（上游只移除關聯），會同步進 App；刪除確認沒有提示。
- **一次只讀 50 則留言**；26.11.2 起留言數最多顯示 50。
- **0.21–0.30 的請求沒有變化**：含留言列表、新增、View 與探索列表，與 HEAD 匯出版逐筆比對相同。

## 已知限制：Space（Known limits - Spaces，階段 6）

細節在 `disabled-features.md` 的「第 6 階段後的現況（Space，只求不出錯）」。

- **只在 26.x 開放編輯 SPACE 筆記**（內文、置頂、封存、時間），寫入不帶 `visibility`／`space`；0.31 維持唯讀。
- **SPACE 筆記不能在 App 刪除或還原**；App 也不會把筆記設成 SPACE。
- **0.31 與 26.x 對 SPACE 筆記留言會多一個 GET**（讀筆記的 `space`，否則上游回 400）。0.30 以下沒有改。
- **本機不存 `space`**，沒有資料庫遷移。
- **0.21–0.30 的請求沒有變化**：與 HEAD 匯出版逐筆比對相同。

## 已知限制：登入方式與平台（Known limits - sign-in and platforms，階段 5）

階段 5 大部分已在登入線完成（`a12ccc30`、`9e3df718`）；這個階段再拿掉 26.x 的裝置時鐘檢查，並讓 26.x 與 0.30 一樣跟隨同來源轉址。細節在 `disabled-features.md` 的「第 5 階段後的現況」。

- **26.x 登入時讀的那一頁筆記不接受轉址來的回應**（`memos_api_memos.dart`，這個階段沒有改）；反向代理連筆記清單也轉址時登入仍失敗。
- **0.30、0.31 登入後的一般請求仍照平台處理轉址**（轉到上層網域時會帶 token）；為了保持 0.21–0.30 請求不變，沒有改。
- **多視窗只在假伺服器上驗證**，沒有在真的 Windows 雙視窗上跑過。

## 已知限制：離線編輯與另一台裝置的文字（Known limits - offline edits vs another device，第 7d 修正）

細節在 `disabled-features.md` 的「第 7d 修正後的現況」。

- **送文字前多一個 GET**（0.22–26.11.3，0.31 桌面除外）；伺服器文字已被另一台裝置改過時保留伺服器文字，本機文字另存成新筆記並提示。除了這個 GET，0.21–0.30 的請求不變（978 組與 `git archive HEAD` 匯出版比對，差異只有這個 GET）。
- **GET 與 PATCH 不是原子操作**；只改置頂／封存／可見範圍的離線工作不先讀，編輯時間仍可能比伺服器舊。
- **沒有編輯起點的舊工作**依裝置時鐘判斷（與拉取相同），時鐘不準時可能漏判或多一則副本。

## 已知限制：另一台裝置的留言、讚與 View（Known limits - cross-device engagement and Views，第 7d 修正 D2／D3）

細節在 `disabled-features.md` 的「第 7d 修正後的現況」。

- **下拉刷新與開啟留言面板**會重讀畫面上的留言、讚與 View 清單；0.31／26.x 的事件同步只重讀 View 清單與開著的留言面板。這些是刻意加的讀取，0.21–0.30 在下拉刷新與開啟面板時也多了請求。一般同步與寫入的請求不變。
- **0.31、26.x 事件同步後，卡片上的留言數與讚不會更新**，要下拉刷新或打開面板。
