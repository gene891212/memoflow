## Why

现有提醒面向单篇笔记，不能独立建立每天打开 MemoFlow 写作的习惯。用户已批准 Android 每日单一时间、独立开关、点击首页的方案。

## What Changes

- 新增每日写作提醒，默认关闭，初始时间 20:00；不受笔记提醒开关、已写作状态及 App 勿扰时段影响。
- 使用 Android 本地重复通知，独立 channel、ID、payload；共享排程入口同时维护两种提醒。
- 保留首页启动、登录及应用锁；提供一分钟测试通知和权限/失败反馈。

## Capabilities

### New Capabilities
- `daily-writing-reminder`: Android 每日写作提醒及其设置、持久化和通知导航。

## Impact

涉及提醒模型、state 排程、presentation 导航、提醒设置及 slang 文案；不修改服务器 API、Apple 文件或依赖版本。Architecture phase 保持 `evolve_modularity`。抽取纯排程逻辑和串行合并执行 seam，加强 checklist 1–4、7–8 的边界保障。

本地 `openspec/config.yaml` 记录 4/10，AGENTS.md 记录 10/10；本次仅记录差异，不更改治理层。`openspec/checklists/requirements.md` 和 `openspec/checklists/ai-review.md` 均缺失，使用本 change 的可验证场景进行范围与补丁审查。
