# MemoFlow Community Edition

<p align="center">
  <img src="docs/memoflow-logo.png" alt="MemoFlow logo" width="120">
</p>

<p align="center">
  <a href="README.md">繁體中文</a> | <b>English</b>
</p>

MemoFlow is a third-party client for the [Memos](https://github.com/usememos/memos) note server. It is built with Flutter, runs on Android and Windows, and works offline.

> This is an independent third-party client with no affiliation with the official Memos project.

## About this edition

This is a community fork of MemoFlow, maintained by [gene891212](https://github.com/gene891212). It continues from the last source code published by the original author, [hzc073](https://github.com/hzc073/memoflow), under GPL-3.0.

The original author now develops MemoFlow privately. The official website, the Google Play listing and the official installers belong to that version, not to this project.

The community edition mainly adds:

- **Newer Memos servers**: works with 0.21 to 26.11.x and detects the server version at sign-in.
- **Traditional Chinese**: a complete translation for Taiwan.
- **Server upgrade prompt**: the app tells you when an upgraded server needs you to sign in again. Memos on the device are kept.
- **Protection for edits on several devices**: when text you edited offline conflicts with a change from another device, both are kept.

## Installation

There are no community installers yet, so please build the app yourself. Flutter `3.41.9` (stable) is required.

```powershell
cd memos_flutter_app
flutter pub get
pwsh .\tool\build_apk.ps1       # Android
pwsh .\tool\build_windows.ps1   # Windows
```

The community edition is signed differently and cannot be installed over the official app. Before switching, make sure your memos are synced to the server or exported.

## Features

- **Sign-in**: password or personal access token (PAT), with automatic or manual server version selection.
- **Offline first**: memos are stored locally and sync when you are online. The sync queue can be viewed and retried.
- **Memos**: create, edit, search, pin, archive, delete, filter by tag, comment, react and explore.
- **Markdown**: task lists with progress, tables, footnotes, LaTeX and backlinks.
- **Attachments**: upload, camera, voice recording, and preview and download of images, audio and video.
- **History and recycle bin**: view and restore earlier versions, restore or permanently delete memos.
- **Reminders**: memo reminders, do-not-disturb hours, ringtone and vibration.
- **Import and export**: export Markdown ZIP, import flomo or Markdown ZIP.
- **Local library**: use the app without a server, and switch between local and server accounts.
- **WebDAV**: sync, backup and restore.
- **AI and review**: AI summaries, random review, statistics and heatmap.
- **Personalization**: widgets, app lock, themes, fonts and languages.

## Interface languages

| Language | Status |
| --- | --- |
| Traditional Chinese, Simplified Chinese, English | Complete |
| German, Japanese, Korean, Brazilian Portuguese | Partial, the rest is shown in English |

## Screenshots

These show the original version. The community edition may look slightly different.

<p align="center">
  <img src="docs/登录en.png" alt="Sign-in" width="24%">
  <img src="docs/首页en.png" alt="Home" width="24%">
  <img src="docs/导航栏en.png" alt="Navigation" width="24%">
  <img src="docs/设置en.png" alt="Settings" width="24%">
</p>

## Reporting problems

Please use [Issues](https://github.com/gene891212/memoflow/issues) and include the app version, the Memos server version and steps to reproduce. Do not post passwords or access tokens.

## License and credits

Licensed under [GPL-3.0](LICENSE).

- [MemoFlow](https://github.com/hzc073/memoflow) by the original author, hzc073
- [Memos](https://github.com/usememos/memos)
- [MoeMemos](https://github.com/mudkipme/MoeMemos)
