# 試用版停用的功能（起點：commit 1731562b）

來源：程式碼中的版本／平台開關，以及 upstream-facts.md 的上游核對。

## 所有新版本共同
- 版本辨識只認完全相等的 `0.31.0`、`26.10.0`、`26.11.3`（`memo_api_version.dart`）。
- 手動選版清單沒有 26.x。
- SSE 在 v0.31、26.x 關閉（`memos_live_refresh_api.dart`）。
- GET 後 PATCH 非原子：上游各版本都沒有 ETag 類前置條件，只能靠欄位級 `update_mask` 降低影響。

## 26.10.0、26.11.3（`isCalendarTextPilot`）
- 已同步筆記全面唯讀：編輯、刪除、置頂、封存、調整時間、回收桶、還原。
- 只能建立 PRIVATE 純文字筆記；含圖片、附件、檔案連結的內容被拒。
- 附件、位置、關聯寫入、留言、Views 寫入皆不可用；日期 View 丟棄 `nextPageToken`。
- 遠端刪除不會同步到本機。
- 同步佇列重試／刪除、flomo 與 Swashbuckler 匯入被擋。
- 只允許 Android + 自動選版 + 帳號密碼登入；PAT、手動選版、非 Android 平台直接拒絕（`session_provider.dart`）。

## v0.31.0（僅 Android 生效）
- 位置新增／修改／清除暫停。
- 遠端缺件不清本機（NORMAL 與 ARCHIVED）。
- 歷史版本、回收桶、附件還原只能檢視。
- 行內附件自動寫回停用；正文 ACK 後附件失敗會重送正文。
- 桌面版沒有擋也沒有驗證，多視窗問題 #2、#3 未修（見分支 `wip/v031-desktop-multiwindow`）。

## 從未實作
Spaces、表情回應、SSO。

## 上游核對後的結論
除了「刪除會連帶刪留言（26.10 起）」與「沒有樂觀並行控制」是伺服器行為，其餘限制都可以在 App 端解除。詳見 upstream-facts.md。
