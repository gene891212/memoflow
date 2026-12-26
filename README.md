# MemoFlow 社群版

<p align="center">
  <img src="docs/memoflow-logo.png" alt="MemoFlow 標誌" width="120">
</p>

<p align="center">
  <b>繁體中文</b> | <a href="README_EN.md">English</a>
</p>

MemoFlow 是 [Memos](https://github.com/usememos/memos) 筆記伺服器的第三方用戶端，以 Flutter 開發，支援 Android 與 Windows，可離線使用。

> 本專案是獨立的第三方用戶端，與 Memos 官方沒有任何關係。

## 關於這個版本

這是 MemoFlow 的社群分支，由 [gene891212](https://github.com/gene891212) 維護，以原作者 [hzc073](https://github.com/hzc073/memoflow) 最後公開的原始碼為基礎，依 GPL-3.0 授權繼續開發。

原作者之後的開發已轉為不公開。官方網站、Google Play 與官方安裝檔屬於原作者的版本，與本專案無關。

社群版主要增加：

- **支援新版 Memos**：可用於 0.21 到 26.11.x，登入時會自動偵測伺服器版本。
- **繁體中文介面**：完整的台灣繁體中文翻譯。
- **伺服器升級提示**：伺服器升級後若需要重新登入，App 會主動提示，裝置上的筆記會保留。
- **多裝置編輯保護**：離線修改的文字與另一台裝置的修改衝突時，兩份內容都會保留。

## 安裝

社群版目前還沒有提供安裝檔，請自行建置。需要 Flutter `3.41.9`（stable）。

```powershell
cd memos_flutter_app
flutter pub get
pwsh .\tool\build_apk.ps1       # Android
pwsh .\tool\build_windows.ps1   # Windows
```

社群版與官方版的簽章不同，不能直接覆蓋安裝官方版。更換前請先確認筆記都已同步到伺服器，或已匯出備份。

## 功能

- **登入**：支援帳號密碼與存取權杖（PAT），可自動偵測或手動選擇伺服器版本。
- **離線優先**：筆記存在本機，連線後自動同步，可查看與重試同步佇列。
- **筆記**：新增、編輯、搜尋、置頂、封存、刪除、標籤篩選、留言、按讚與探索。
- **Markdown**：任務清單與進度、表格、註腳、LaTeX 公式、雙向連結。
- **附件**：上傳、拍照、錄音，以及圖片、音訊、影片的預覽與下載。
- **歷史版本與回收桶**：查看並還原舊版本，還原或永久刪除筆記。
- **提醒**：筆記提醒、勿擾時段、鈴聲與震動設定。
- **匯入與匯出**：匯出 Markdown ZIP，匯入 flomo 或 Markdown ZIP。
- **本機資料庫**：不連伺服器也能使用，並可與伺服器帳號切換。
- **WebDAV**：同步、備份與還原。
- **AI 與回顧**：AI 摘要、隨機回顧、統計與熱力圖。
- **個人化**：小工具、應用程式鎖、主題、字型與語言。

## 介面語言

| 語言 | 狀態 |
| --- | --- |
| 繁體中文、简体中文、English | 完整 |
| Deutsch、日本語、한국어、Português (Brasil) | 部分翻譯，其餘顯示英文 |

## 截圖

<p align="center">
  <img src="docs/screenshots/zh-Hant-login.png" alt="登入" width="24%">
  <img src="docs/screenshots/zh-Hant-home.png" alt="首頁" width="24%">
  <img src="docs/screenshots/zh-Hant-drawer.png" alt="側邊欄" width="24%">
  <img src="docs/screenshots/zh-Hant-settings.png" alt="設定" width="24%">
</p>

## 問題回報

請到 [Issues](https://github.com/gene891212/memoflow/issues) 回報，並附上 App 版本、Memos 伺服器版本與重現步驟。請勿貼上密碼或存取權杖。

## 授權與致謝

本專案採用 [GPL-3.0](LICENSE) 授權。

- [MemoFlow](https://github.com/hzc073/memoflow)：原作者 hzc073 的專案
- [Memos](https://github.com/usememos/memos)
- [MoeMemos](https://github.com/mudkipme/MoeMemos)
