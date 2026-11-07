## Implementation

- Android 写作通知独立于 memo 开关、模板、音效和勿扰，ID 为 2147483646，测试 ID 为 2147483645。memo hash 排除这两个保留 ID。
- ReminderReconciler 串行合并核对与取消请求，最新成功状态覆盖旧失败。写作排程失败仍尝试重建 memo 排程，再向调用方报告错误。
- 设置载入完成、语言、账户和 lifecycle resume 触发核对；账户加载期间先清理旧排程，载入完成后重建。过期 controller 不发布 loaded 状态。
- 写作通知返回现有根首页，不重新创建首页或清空草稿。等待 AppLockState loaded/unlocked，并在 resume 后再次核对，防止移除锁定对话框。

## Verification environment

独立安装 Flutter 3.41.9 / Dart 3.11.5 于用户工具缓存；未替换全局 Flutter 3.47.1，未改变依赖锁文件。Pixel_10_Pro / emulator-5554 / Android 17 API 37 用于装置验证。

24 个功能及新增边界测试通过，涵盖旧 JSON、账户隔离、每日时间、DST、时区、快速更新/取消、权限拒绝、精确降级、native 排程错误、两种提醒隔离、测试通知、非 Android、冷启动及解锁前导航等待。

完整测试最初 2186 个通过、1 个失败；失败指向未修改的 macOS AppDelegate.swift。macos_public_shell_guardrail_test.dart:51 使用 LF 字符串匹配，Windows 工作区该文件为 CRLF。此 change 不修改 Apple 文件或该测试。

装置测试使用 build/ 下临时入口，将虚拟装置 debug 应用配置为本机测试账户，服务地址仅为 127.0.0.1:1。入口直接打开实际 ReminderSettingsScreen；不检验服务器同步。该临时入口不作为交付代码。

已确认：首次拒绝通知权限后开关保持关闭并提供系统设置入口；再次允许后独立开关启用，而 memo 开关关闭；缺少精确权限显示可能延迟，dumpsys alarm 可见每日 20:00 排程。授予虚拟装置精确权限后测试通知和每日通知均使用 exactAllowWhileIdle。

最终 `flutter analyze --no-pub` 无问题；最终完整测试 2189 个通过、1 个既有 macOS 换行匹配失败。功能测试 24 个全部通过。正常 full debug APK 构建成功，测试入口已删除。

Pixel 10 Pro 一分钟 exact 测试通知在 App 背景时送达，系统记录 ID 2147483645、独立 daily_writing_reminder channel、系统通知音效与正确 title/body。点击实际系统通知后返回现有根首页，未出现笔记不存在提示。

重新安排测试后重启虚拟装置，未启动 App 即可在 dumpsys alarm 查到 boot receiver 恢复的每日 20:00 排程和一分钟测试排程，均为 exactAllowWhileIdle。恢复的测试通知成功送达；点击后日志显示 didLaunch=true、hasPayload=true，冷启动后显示 MemoFlow 首页，未打开设置或笔记详情。

装置验证未等待跨日实际送达；每日重复参数和 DST/日期逻辑由自动化测试覆盖。实际应用锁密码输入流程未在装置上配置，解锁前的导航等待由 widget test 覆盖。

验证结束后将虚拟装置中新安装的 debug 应用恢复为正常入口并清除该测试应用的数据，移除本机测试账户；不修改虚拟装置中的其他应用。

## 2026-10-07 Test delivery regression

用户反馈小米 15 测试通知未出现。检查发现常规核对中的 cancelAll 会删除一分钟测试通知；lifecycle resume 和设置变化都会触发核对，因此已反馈成功的测试仍可能被后续核对取消。

修正后同一账户的测试使用原生 pendingNotificationRequests 判定和保留，测试 payload 新增 account_key；重排不重设测试时间。每日和笔记开关均关闭时也可执行并保留主动测试。账户切换、注销、撤销通知权限及显式 cancelAll 仍取消测试。测试新增操作纳入 ReminderReconciler 的串行执行，避免建立测试与清理原生排程并发；执行期间注销不回报测试成功。

Pixel_10_Pro / Android 17 验证使用 build/ 下临时 provider fixture，只注入内存测试账户和关闭的两类提醒设置，调用真实 ReminderScheduler 和 Android plugin。未修改服务器 API，也未访问真实服务器。系统通知权限与精确权限在虚拟装置上允许；首次排程原定 17:34:40 UTC，手动返回前景及再进入背景后，dumpsys alarm 的原定时间保持不变。一分钟后系统 NotificationRecord 和通知栏画面均确认 ID 2147483645、daily_writing_reminder、正确 title/body。截图保存于忽略的 build/writing-delivery.png。该 UTC 时间只用于装置日志核对。

临时入口已删除，重新构建正常入口 APK 并恢复安装到 Pixel。小米 15 随后重新连线：POST_NOTIFICATIONS granted=true，通知频道 importance=4，现有每日通知使用一小时非精确窗口；仅存在下一日的每日排程，取消历史中有多次 alarm_cancelled。这些记录与代码问题一致，但不能单凭历史断言每次取消的来源。正常修正版 APK 已成功更新到小米，保留应用数据。小米上的精确权限未自动修改，修正后的小米实际通知送达仍需独立确认。

新增 8 个回归测试，写作 scheduler 共 19 个测试，功能及边界相关共 32 个测试均通过。最终完整 flutter test：2197 个通过、1 个既有 macOS CRLF/LF 字符串匹配失败；提醒加架构专项运行也只有同一失败。Flutter 3.41.9 的 flutter analyze 无问题，正常 full debug APK 构建成功。未修改 API、Apple 文件或依赖锁文件；未暂存、提交或推送。
