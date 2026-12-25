## Context

现有 ReminderScheduler Android 重排会 cancelAll，且关闭笔记提醒和空笔记列表提前退出。设置按账户存储，并通过现有 JSON 备份/同步。通知冷启动在 session 和 navigator 尚未准备时可能丢失。

## Decisions

- ReminderSettings 新增 writingReminderEnabled=false、writingReminderMinutes=1200；旧 JSON 安全回退，合法时间为 0–1439 分钟。权限和运行状态不写入同步数据。
- 每日通知独立使用系统音效，不套用笔记模板、音效及勿扰。通知内容使用当前设备语言的 slang catalogue。
- 用 timezone 日历构造下一次当地时间及 DateTimeComponents.time 重复，不用 Duration(days: 1) 表示夏令时跨日。不补发过期写作通知。
- 排程入口串行合并后续更新，重建写作提醒后才处理可提前退出的笔记分支。取消笔记提醒改为重排，避免删除写作提醒。
- 保留旧 memo_uid payload，新增 writing 类型和独立 homepage target。点击首页时等待导航和启动 gate；应用锁保留在现有 root builder。通知点击不清除草稿。
- 启用时请求通知权限，精确闹钟权限缺失时降级并显示延迟提示。错误反馈给设置页；已有启用配置在系统撤销权限后保留用户意图并显示权限状态。

## Architecture

现有 state -> application / data 和 presentation -> features 方向保持不变。新增纯时间计算与执行合并逻辑置于 application/reminders，不导入 state 或 features。UI 不拥有排程算法或数据库写入。增加架构 guardrail，不新增反向依赖或治理豁免。

## Risks / Validation

2026-10-07 测试反馈后的修正：一分钟写作测试通知 MUST 在同一账户的 lifecycle resume、时间或笔记重排时保留原生排程，不重新延后测试时间。测试 payload 记录所属 account_key，切换账户、注销、撤销通知权限或显式 cancelAll 时取消。测试新增与常规核对通过同一串行执行入口，防止并发重排清除刚建立的测试通知；每日/笔记开关均关闭也不取消用户主动发起的测试。

Android 强制停止及 OEM 后台限制不保证送达。沿用已存在的 ScheduledNotificationBootReceiver。装置时区在启动/恢复/重排时重新读取；不新增常驻服务。实机背景、重启及一分钟测试需独立验证。测试设置兼容、DST、两类通知隔离、竞态、失败和导航 gate。
