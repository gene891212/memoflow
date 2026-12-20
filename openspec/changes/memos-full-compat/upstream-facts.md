# usememos/memos 上游事實核對（依 tag 原始碼）

查核方式：從 codeload.github.com 下載各 tag 的原始碼 tarball，再於本機 grep / 閱讀檔案（沒有執行任何程式）。tag 名稱由 `api.github.com/repos/usememos/memos/tags` 與 `/releases` 取得。
**確認的 tag 名稱**：`v0.30.0`、`v0.31.0`、`26.10.0`、`26.11.0`、`26.11.1`、`26.11.2`、`26.11.3`（26.x 系列沒有 `v` 前綴；另有 `26.12.0-rc.1`、`26.10.0-rc.2`、`26.10-rc.1`）。
**路徑搬移**：
- v0.30.0：`server/router/api/v1/*.go`、`proto/api/v1/*.proto`
- v0.31.0：`server/api/v1/*.go`、`proto/api/v1/*.proto`
- 26.x：`server/api/*.go`、`proto/api/*.proto`（proto package 是 `memos.api`）
- 26.x 新增 `proto/api/CHANGELOG.md`，裡面專門記錄 API 的破壞性變更。

標記：✅ CONFIRMED（原始碼中看到）／⚠️ INFERRED（由原始碼推論，未實測）／❓ UNVERIFIED

> **重要旁註**：26.11.3 的 `proto/api/CHANGELOG.md` 頂端寫著 `## Unreleased`，但其中的條目其實分別已經出貨：
> - MEMO_RELATED 設定移除 → 26.11.1
> - 「comment 即 memo」 → 26.11.2
> - AI 相關變更 → 26.11.3
>
> 歸屬是逐 tag 比對 CHANGELOG 與 proto diff 得出的。

---

## 1. UpdateMemo

| 項目 | v0.30.0 | v0.31.0 | 26.10.0 – 26.11.3 |
|---|---|---|---|
| 路由 | `PATCH /api/v1/{memo.name=memos/*}` | 同左 | `PATCH /api/{memo.name=memos/*}` |
| update_mask | 必填，空的會回 `update mask is required` | 同左 | 同左 |
| 支援的 path | content、visibility、pinned、state、create_time、update_time、location、attachments、relations | 另加 `space` | content、visibility、space、pinned、state、create_time、update_time、location、attachments、relations（`memo_service.proto@26.11.3:384-386`） |
| `display_time` | 拒絕。實測（phase 7a，真實 0.30.0、0.31.0）在解碼 body 時就回 400 `{"code":3,"message":"could not find field \"displayTime\" in \"memos.api.v1.Memo\""}`，不會走到 UpdateMemo 的 `display_time is not supported` | 同左 | 同左，訊息中的型別是 `memos.api.Memo`（實測 26.10.0、26.11.2、26.11.3）。App 每版都不送這個欄位 |
| 只改 content 會不會動到 visibility | 不會。content 分支只改 Content 與 Payload | 不會 | 不會。visibility 只在 mask 含 `visibility` 時才寫入（`memo_service.go@26.11.3:378-385`） |
| visibility 的特殊規則 | comment 的 visibility 會被強制設成 parent 的值（`server/router/api/v1/memo_service.go@v0.30.0:452-464`） | 不再強制同步 parent。`SPACE` 需要 space；移動 SPACE memo 時 mask 必須同時含 visibility | 同 v0.31；`VISIBILITY_UNSPECIFIED` 會被拒絕（`memo_service_converter.go@26.11.3:444`） |
| 樂觀並行控制（etag / If-Match / update_time 前置條件） | **無** | **無** | **無**。memo 相關原始碼沒有 etag、If-Match 或 update_time 比對；`update_time` 只是可寫入的值。`ErrMemoMutationConflict` 是 server 內部 transaction 的衝突，對應 `FailedPrecondition "memo state changed"`，不是 client 能用的版本前置條件 |
| 其他限制 | content 長度受 `content_length_limit` 限制；實測超過回 400 `content too long (max 8192 characters)` | 同左 | content 改走 usage limit（`checkMemoContentQuota`）。實測（26.10.0、26.11.2、26.11.3，預設 8192 bytes）CreateMemo 與 UpdateMemo 都回 429 `quota exceeded`，`ErrorInfo.reason = QUOTA_EXCEEDED`、metadata `metric = MEMO_CONTENT_BYTES`、`limit`、`usage`，另附 `QuotaFailure`（description `The content is larger than the limit of 8192 bytes per memo.`）。一般使用者可讀 `users/{u}/usage` 的 `limits.memoContentBytes`，讀不到 `USAGE_LIMITS` 設定（403）。memo 放在 Space 時，作者必須是該 Space 的 active 成員才能修改（`memoWritePolicy`；設計文件 `docs/design/multi-spaces.md@26.11.3:117`） |

✅ 全部 CONFIRMED。

## 2. DeleteMemo

| tag | 行為 | force | 附件 |
|---|---|---|---|
| v0.30.0 | 先刪 COMMENT 關聯的子 memo（直接 comment），再刪本體；store 清除雙向 relation（`server/router/api/v1/memo_service.go@v0.30.0:567-580`、`store/memo.go@v0.30.0:141-154`） | 欄位存在 | 刪除（`store.DeleteAttachment`） |
| v0.31.0 | **只刪本體**，comment 不刪，只移除與它相連的 relation（`proto/api/v1/memo_service.proto@v0.31.0:47-48`："deletes only the named memo… never deletes another memo"；`store/memo_delete_policy.go@v0.31.0`） | 欄位存在 | 刪除，並清理 storage |
| 26.10.0 – 26.11.3 | 刪本體加**整棵 comment 子樹**（包含巢狀回覆）與它們擁有的資源，並移除所有相關 relation（`memo_service.proto@26.11.3:56-58`；`store/db/sqlite/memo_delete_policy.go@26.11.3` 的 `listSQLiteCommentSubtreeMemoIDs`） | `bool force = 2`，註解寫「Currently ignored by the server; deletion always includes the comment subtree」（`memo_service.proto@26.11.3:399-401`） | 刪除 DB 列，並刪除 storage 檔案（`store/memo.go@26.11.3:462` 的 `deleteAttachmentStorageSnapshots`） |

權限（v0.31 起）：memo 作者或 instance admin。✅ CONFIRMED。

## 3. Memo `creator` 格式

| tag | 格式 |
|---|---|
| ≤ v0.26.2 | `users/{數字id}`（`fmt.Sprintf("%s%d", UserNamePrefix, memo.CreatorID)`） |
| **v0.27.0 起**，包含 v0.30、v0.31、26.x | `users/{username}`（`BuildUserName(creator.Username)`：`memo_service_converter.go@v0.27.0:49`、`@26.11.3:55`） |

- 26.x 的 `ResolveUserByName` 只用 username 查詢，沒有數字 id 的 fallback（`server/api/user_resource_name.go@26.11.3`）。⚠️ 由此推論：傳 `users/1` 給 GetUser，只有在某人的 username 剛好是 "1" 時才會查到。
- filter 的 `creator` 比對的是 `'users/' || username`（`filter/schema.go@26.11.3:138-147`）。proto 註解裡的範例 `"users/1"` 已經過時。要用數字 id 篩選，可用 `creator_id`（int）。
- ✅ CONFIRMED

## 4. Shortcuts 與 Views（儲存的篩選）

| tag | 服務 | 路由 | CRUD |
|---|---|---|---|
| v0.30.0 | `ShortcutService`（`shortcut_service.proto`） | `/api/v1/{parent=users/*}/shortcuts`、`/api/v1/{name=users/*/shortcuts/*}` | List、Get、Create、Update（PATCH）、Delete |
| v0.31.0 | Shortcut **移除**，改為 `UserService` 的 MemoView（舊 Shortcut 在升級時遷移成 View，見 `CHANGELOG.md@v0.31.0` 的 Upgrade notes） | `/api/v1/{parent=users/*}/views`、`/api/v1/{name=users/*/views/*}` | List、Get、Create、Update、Delete |
| 26.10.0 – 26.11.1 | `UserService` MemoView | `/api/{parent=users/*}/views` 等（沒有 v1） | 同上 |
| 26.11.2 – 26.11.3 | 同上，另加 `ReorderMemoViews`：`POST /api/{parent=users/*}/views:reorder` | | 同上加 Reorder |

- MemoView 欄位：`name`、`title`、`filter`（CEL，語法同 ListMemos）、`icon`（emoji 或 lucide）。icon 是 v0.31 起才有。
- v0.31 起 server 原始碼裡已找不到 `shortcuts` 路由，沒有相容層。

**ListMemos 可用的 CEL 欄位**（取自 proto 註解與 `cel.Variable` 定義）：

| tag | 欄位 |
|---|---|
| v0.30.0 | content、creator、creator_id、created_ts、updated_ts、pinned、visibility、tags／tag、has_task_list、has_link、has_code、has_incomplete_tasks、now |
| v0.31.0 | 上列，加 space（可與 null 比較）、has_location，visibility 多了 `SPACE` |
| 26.10.0 – 26.11.1 | 上列，加 has_attachments、has_image |
| 26.11.2 – 26.11.3 | 上列，加 **parent**（memo 名稱或 null）與 **name**（支援 `name in [...]`） |

注意：filter 用 `created_ts` / `updated_ts`，order_by 用 `create_time` / `update_time`。

✅ CONFIRMED

## 5. 路由前綴與 410

| tag | REST | Connect／gRPC |
|---|---|---|
| v0.30.0、v0.31.0 | `/api/v1/...` | `/memos.api.v1.<Service>/<Method>` |
| **26.10.0 起** | `/api/...`（例如 `GET /api/memos`） | `/memos.api.<Service>/<Method>` |

- **410 Gone**：26.10.0、26.11.0、26.11.1、26.11.2、26.11.3 **都還保留** `removedAPIVersionHandler`。`/api/v1/*` 回 `410` 加 JSON `{"code":12,"message":"API v1 has been removed…"}`；`/memos.api.v1.*` 回 `410` 加 `{"code":"unimplemented",…}`（`server/api/api.go@26.11.3:249-252,268-279`）。
- CHANGELOG 寫「next release removes these routes」，但到 26.11.3 都還在。❓ 26.12 之後未查。
- 其他改名（26.10.0）：proto package `memos.api.v1` 改為 `memos.api`；所有 message 欄位編號重排（JSON 欄位名稱不變）；enum 數值重排；部分欄位與請求改名：
  - `parent` 取代 `name`
  - `SignInResponse.access_token_expires_at` 改為 `access_token_expire_time`
  - `PersonalAccessToken.created_at` / `expires_at` / `last_used_at` 改為 `create_time` / `expire_time` / `last_use_time`
  - `ListUserStats` 改為 `GET /api/users/-/stats`
  - `MemoRelation.Memo` 改為 `MemoRef`

  （`proto/api/CHANGELOG.md@26.10.0`）
- **Connect**：26.x 仍提供，註解寫「Connect handlers for browser clients (replaces grpc-web)」（`api.go@26.11.3`）。⚠️ connect-go handler 預設同時支援 Connect、gRPC、gRPC-Web 三種協定，這點屬於推論。REST 由 grpc-gateway 提供，在 `/api/` 與 `/file/` 之下。
- ✅ CONFIRMED（推論部分已個別標示）

## 6. 即時更新

| tag | 端點 | 事件內容 |
|---|---|---|
| v0.30.0 | SSE `GET /api/v1/sse` | 有型別的事件 `memo.created`、`memo.updated`、`memo.deleted`、`memo.comment.created`、`reaction.upserted`、`reaction.deleted`，payload 含 `name`／`parent`（`sse_hub.go@v0.30.0`） |
| v0.31.0 | SSE `GET /api/v1/sse` | **只剩** `{"type":"memo.changed"}` 與 `{"type":"space.changed"}`，**不帶 memo 名稱** |
| 26.10.0 – 26.11.3 | SSE `GET /api/sse` | 同 v0.31（`sse_hub.go@26.11.3:7-8`） |

- 認證用 `Authorization: Bearer`，沒有 token 回 401。每 30 秒送一次 `: heartbeat`。
- 所有 tag 都**沒有 websocket**。
- ✅ CONFIRMED

## 7. 附件（Attachments）

**路由（26.x）**：
- `GET /api/attachments`（List）
- `GET /api/{name=attachments/*}`
- `POST /api/attachments`（body 是 `attachment`，content 為 inline bytes）
- `PATCH /api/{attachment.name=attachments/*}`（只能改 `filename`）
- `DELETE /api/{name=attachments/*}`
- `POST /api/attachments:batchDelete`（最多 100 個）
- `POST /api/attachments:upload`（分塊上傳，v0.31.0 起才有）

v0.30.0 / v0.31.0 的路由相同，只是加 `/api/v1` 前綴。v0.30.0 沒有 `:upload`。

**大小限制**：

| 版本 | 限制 |
|---|---|
| v0.30 / v0.31 | instance 設定 `StorageSetting.upload_size_limit_mb` |
| 26.10.0 起 | 該欄位移除，改為 `USAGE_LIMITS` 設定，欄位有 `upload_bytes`（單檔）、`storage_bytes`（總量）、`memo_content_bytes`（`instance_service.proto@26.11.3:509-537`）。超過時回 `RESOURCE_EXHAUSTED`，reason 為 `QUOTA_EXCEEDED`，metadata 含 metric／limit／usage |

**26.x 的 HTTP body 上限**：
- CreateAttachment（inline）：256 MiB
- 分塊上傳：每次請求 4 MiB，chunk 2 MiB。實際上限以回應中的 `max_chunk_size` 為準；上傳 30 分鐘沒有活動就過期，server 重啟後不保留
- 其他 API：16 MiB

（`server/api/api.go@26.11.3:29-58`、`upload_session.go@26.11.3:18-19`）

**memo 如何引用附件**：
- `Memo.attachments`：設定時會整組取代
- `SetMemoAttachments`：`PATCH /api/{name=memos/*}/attachments`，整組取代，傳空陣列就清空
- `ListMemoAttachments`：`GET /api/{parent=memos/*}/attachments`
- 建立附件時可帶 `Attachment.memo`，直接連到 memo
- 更新 content 或 attachments 時，server 會驗證 content 內引用的附件（`resolveMemoAttachmentReferences`）

26.11.1 新增 `UploadAttachmentSpec.replace_attachment`，屬於增量變更。

✅ CONFIRMED

## 8. Comments

| tag | ListMemos 是否包含 comment | 專用 API |
|---|---|---|
| v0.30.0、v0.31.0 | 不含（`ExcludeComments: true`） | `POST/GET /api/v1/{name=memos/*}/comments` |
| 26.10.0、26.11.0、26.11.1 | 不含（`memo_service.go@26.11.1:88` 的 `ExcludeComments: true`）；filter 沒有 `parent` | `GET/POST /api/{parent=memos/*}/comments`（參數從 `name` 改為 `parent`，回應欄位 `memos` 改為 `comments`） |
| **26.11.2、26.11.3** | **包含 comment**。要只看頂層 memo，在 filter 加 `parent == null`；要看某篇的 comment，用 `parent == "memos/{id}"` | **ListMemoComments 與 CreateMemoComment 已移除**。改用 `CreateMemo` 並帶 `memo.parent`（建立後不可改）。`Memo.comment_count` 是新欄位；`MemoRelation.Type.COMMENT` 移除，relations 只剩 REFERENCE |

- `Memo.parent` 欄位在 26.10 – 26.11.1 已經存在（output only），所以 client 也能靠「parent 有沒有值」在本機自行排除 comment。
- 26.11.2 起每則 comment 依它自己的 visibility 決定能否列出。
- ✅ CONFIRMED

## 9. Memo relations（26.x）

- `GET /api/{parent=memos/*}/relations`：列出雙向的 relation
- `PATCH /api/{name=memos/*}/relations`（body `*`）：整組取代，空陣列就清空
- 26.10 – 26.11.1：只能設定 REFERENCE；COMMENT 會被拒絕，且是 output only
- 26.11.2 起：只有 REFERENCE 一種
- v0.30 / v0.31：`/api/v1/{name=memos/*}/relations`
- 也可以用 UpdateMemo 的 `relations` mask
- ✅ CONFIRMED

## 10. Location

26.x 仍然支援：
- `Memo.location`，型別 `Location{placeholder, latitude, longitude}`（`memo_service.proto@26.11.3:217-218, 404-414`）
- UpdateMemo 的 `location` path
- filter `has_location`（v0.31 起）
- v0.31 起官方前端有 Map 頁面

✅ CONFIRMED

## 11. 認證

| 項目 | v0.31.0 | 26.x |
|---|---|---|
| 密碼登入 | `POST /api/v1/auth/signin`，body `{passwordCredentials:{username,password}}` | `POST /api/auth/signin`，body 同左 |
| 登入回應 | `user`、`access_token`、`access_token_expires_at` | `user`、`access_token`、`access_token_expire_time`（26.10 改名） |
| refresh | `POST /api/v1/auth/refresh`（讀 HttpOnly cookie） | `POST /api/auth/refresh`，refresh token 會輪替並給新的 30 天效期 |
| me / signout | `/api/v1/auth/me`、`/api/v1/auth/signout` | `GET /api/auth/me`、`POST /api/auth/signout` |
| access token 效期 | 15 分鐘（`server/auth/token.go@v0.31.0:40`）；refresh token 30 天 | 同（`token.go@26.11.3:41,44`）；v0.30 也是 15 分鐘 |
| PAT 路由 | `GET/POST /api/v1/{parent=users/*}/personalAccessTokens`、`DELETE /api/v1/{name=users/*/personalAccessTokens/*}` | 同路徑，前綴為 `/api/` |
| PAT 當 Bearer | 接受，前綴 `memos_pat_` | **接受**（`authenticator.go@26.11.3:141,251-264`：`Authenticate` 會把 PAT 解析成 user） |

- 26.10.0 起 access token 綁定使用者的密碼雜湊：改密碼後立即失效，升級前發出的舊 access token 也全部失效，client 必須 refresh 或重新登入（`CHANGELOG.md@26.10.0`）。
- 26.11.3：SSO 的 `redirect_uri` 必須等於 instance URL 加 `/auth/callback`（有設定 instance URL 時）。
- ✅ CONFIRMED

## 12. 版本探測

| tag | 端點 | 匿名可用 | version 格式 |
|---|---|---|---|
| v0.30.0 / v0.31.0 | `GET /api/v1/instance/profile` → `version` | 可以（列在 `acl_config.go` 的 PublicMethods） | `0.31.0` 這類 semver；沒有注入時是 `"dev"` |
| 26.10.0 – 26.11.3 | `GET /api/instance/profile` → `version`（另有 commit、access_mode、needs_setup、admin…；26.11.3 加 `ai_features`） | 可以，**私有 instance 也可以**（列在 PublicMethods 與 AuthBootstrapMethods） | 曆法版本 `YY.MM.N[-rc.K]`，開發版是 `YY.MM.D-dev.<sha7>`（`internal/version/version.go@26.11.3:19` 的 regex） |

⚠️ 推論：client 若用「0.x semver」的規則比較版本，遇到 26.x 會判斷錯誤；另外 `/api/v1/instance/profile` 在 26.x 回 410。可以把「新路徑 200、舊路徑 410」當成判斷 26.x 的依據。

✅ CONFIRMED

## 13. 26.11.0 / .1 / .2 / .3 之間影響 client 的 API 差異

| 從 → 到 | 差異 |
|---|---|
| 26.10.0 → 26.11.0 | memo_service.proto **完全相同**，API CHANGELOG 只把 Unreleased 改名為 26.10.0 |
| 26.11.0 → 26.11.1 | 移除 `InstanceSetting.MemoRelatedSetting` 與 `MEMO_RELATED` key（reaction 清單設定沒了，改成任意 Unicode emoji）；新增 `UploadAttachmentSpec.replace_attachment`（增量） |
| 26.11.1 → 26.11.2 | **破壞性**：ListMemos 改為包含 comment；ListMemoComments 與 CreateMemoComment（及其 REST 路由）移除；filter 新增 `parent` 與 `name`；`Memo.parent` 可在建立時設定；新增 `comment_count`；移除 `MemoRelation.COMMENT`；新增 `ReorderMemoViews` |
| 26.11.2 → 26.11.3 | memo_service.proto **相同**；變更集中在 AI 設定（admin only、provider type、`InstanceProfile.ai_features`）與 SSO redirect_uri 驗證 |

**能不能用同一條程式路徑支援四個版本**：可以，但 comment 需要分支或 fallback。⚠️ INFERRED（未實測）：
- 列表：一律不帶 parent filter，在 client 端丟掉 `parent` 有值的項目。四版都可行，因為 `Memo.parent` 欄位都存在。
- 讀取某篇的 comment：先打 `GET /api/memos/{id}/comments`，在 26.11.2+ 不存在時（gateway 沒有對應路由，預期 404）改用 `ListMemos filter: parent == "memos/{id}"`。
- 建立 comment：先打 `POST /api/memos/{id}/comments`，不存在時 fallback 到 `CreateMemo{parent}`；或者依 profile.version 分支。
- 注意：在 26.11.0 / .1 對 ListMemos 帶 `parent` filter，預期會被拒絕。
- 其他 memo、附件、認證、view 的路徑在四版之間一致。

## 14. Visibility 與 Spaces

| tag | 值 |
|---|---|
| v0.30.0 | PRIVATE、PROTECTED、PUBLIC |
| v0.31.0 – 26.11.3 | PRIVATE、PROTECTED、PUBLIC、**SPACE**（= 4，`memo_service.proto@26.11.3:171-182`） |

- 任何 tag 都沒有 `WORKSPACE` 這個值（grep 為空）。
- **Spaces（v0.31.0 起）**：`Memo.space`（`spaces/{space}`，可選）表示 memo 放在哪個 Space，與 visibility（audience）**互相獨立**。
  - `SPACE`：只有該 Space 的 active 成員可讀，且 memo 必須有 space。
  - 放進 Space **不會**收窄 PROTECTED / PUBLIC 的讀者：非成員可以直接讀，但看不到 space 欄位。
  - 編輯已放入 Space 的 memo，作者必須是 active 成員。
  - SPACE memo 不能建立分享連結。
  - instance admin 可依名稱讀取與管理任何 memo，但列表仍套用 audience 過濾。

  （`docs/design/multi-spaces.md@26.11.3:66-133`、`core/access/memo.go@26.11.3:125-149`）
- 建立 SPACE 筆記（含留言：`CreateMemoComment` 與 `CreateMemo{parent}` 都走 `prepareMemoCreate`）必須帶 `space`，否則回 400 `SPACE visibility requires a space`（`memo_create_helpers.go@v0.31.0:56`、`@26.11.1`、`@26.11.3:56`）。UpdateMemo 只在 mask 含 `visibility`／`space` 時才改這兩個欄位；改成 SPACE 而沒有 space、移動 SPACE 筆記卻沒同時改 visibility，都回 400（`memo_service.go@26.11.1:360-367`）。✅ CONFIRMED（第 6 階段核對）
- SpaceService 路由：`/api/spaces`、`/api/{name=spaces/*}/members`、`…/invitations`、`:accept`、`:decline`。
- 26.11.3 的 release note 說「Space 內新建的 memo 預設 SPACE、comment 預設與 parent 相同 audience」。⚠️ 依該 note 所述（「You can still pick any audience before saving」），這是 Web UI 的預設值，不是 API 的強制規則。API 在 visibility 未指定時預設為 PRIVATE。
- ✅ CONFIRMED（release note 部分已標示）
