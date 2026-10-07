## Changes

- MemoComposeBackdrop 在 Android 不执行背景滤镜，普通/全屏共用；其他平台保留原 blur 参数。
- MemoComposeKeyboardPadding 隔离 viewInsets 订阅，连续键盘高度更新不重新 build 稳定 child。
- NoteInputSheet、MemoEditorScreen、MemosListScreen 的键盘恢复状态直接读取当前 View.viewInsets；不再因完整 MediaQuery 订阅重建父组件。
- 文章列表与媒体卡片仅订阅所需尺寸/安全区；增加订阅与展示层独立性 guardrail。

## Verification

使用临时独立 Flutter 3.41.9 / Dart 3.11.5 工具链，没有更改用户默认 Flutter 安装。

- `flutter analyze --no-pub`：No issues found。
- `flutter test test/features/memos/widgets/memo_compose_backdrop_test.dart test/features/memos/note_input_sheet_fullscreen_test.dart test/features/memos/android_memo_keyboard_resume_controller_test.dart test/features/memos/memo_editor_screen_edit_draft_test.dart --reporter expanded`：37 个测试全部通过。
- `flutter test --no-pub test/architecture test/features/memos/memos_list_screen_test.dart --reporter expanded`：186 个测试通过，1 个既有失败。`macos_public_shell_guardrail_test.dart:51` 匹配 LF 字符串，但未修改的 AppDelegate.swift 使用 CRLF；按照 Apple 隔离要求不修改该文件或检查。
- `git diff --check`：本次修改无空白错误；未修改 API、Apple 文件或已有提醒任务改动；未 stage、commit 或 push。

默认 Flutter 3.47.1 首次测试遇到既有图示套件与 final IconData 不兼容；已使用 3.41.9 完成验证，并恢复首次运行自动修改的 pubspec.lock 与 analysis_options.yaml。

## Limitations

尚未执行 Android 真机 profile 帧率量测，不能量化改善幅度。Android 背景不再模糊是有意的视觉调整。自动聚焦和键盘恢复时机保持原行为。

## Device Installation

用户授权安装后，使用 Flutter 3.41.9 执行 `flutter build apk --debug --flavor full --target-platform android-arm64 --no-pub`，构建成功。通过 `adb install -r` 更新 Xiaomi 15（24129PN74G，Android 16）上的 `com.memoflow.hzc073.pro.debug`，安装返回 Success，启动返回 Status: ok。未卸载应用或清除资料。这是 debug 测试版安装验证，不代表完成 profile 帧率量测。

## Second Iteration

第一轮安装后用户反馈卡顿仍存在。debug timeline 采样中 build 工作高于 raster；启用 widget build profiling 后仍观测到 MemosListScreen 重建。发现 AppMotion.isEnabled 在调用者 context 上订阅完整 MediaQuery，是第一轮未隔离的间接依赖。

AppMotion 改为只订阅 disableAnimations 与 accessibleNavigation；测试验证连续 IME inset 更新不重建消费者，而辅助功能开关即时生效，缺少 MediaQuery 时保持默认动画开启。

- 第二轮 `flutter analyze --no-pub`：No issues found。
- `flutter test --no-pub test/core/app_motion_test.dart test/core/app_motion_widgets_test.dart test/features/memos/memos_list_screen_test.dart test/features/memos/note_input_sheet_fullscreen_test.dart test/architecture/compose_keyboard_subscription_guardrail_test.dart --reporter expanded`：89 个测试通过。
- 第二轮 Android debug APK 构建成功，已通过 `adb install -r` 安装到小米 15，启动 Status: ok，安装时间 2026-10-07 22:43（Asia/Taipei）。
- 当前真机多次键盘开关的自动化采样未能稳定复现同一序列，不能报告可比的改善百分比；不将不完整采样当作 before/after 性能证明。
- 用户询问键盘与卡片顺序；当前 TextField 自动聚焦与 bottom sheet 进场重叠，下一步确认顺序偏好后处理。

## Removal of Compose Route Animation

用户最终明确要求删除动画，取代前一轮顺序偏好问题。Android NoteInputSheet.show 使用 AnimationStyle.noAnimation；platform_action_sheet 与 platform_popover_or_sheet 仅转发可选 Material 参数，既有平台分支未修改。卡片与遮罩的 route 正反向动画均为零；系统键盘动画仍由系统控制。

- `flutter test --no-pub test/features/memos/note_input_sheet_fullscreen_test.dart test/core/app_motion_test.dart --reporter expanded`：18 个测试全部通过，包括立即显示与关闭的专项验证。
- `flutter analyze --no-pub`：No issues found。
- Android debug APK 构建成功，`adb install -r` 返回 Success，启动 Status: ok；小米 15 安装时间 2026-10-07 22:47（Asia/Taipei）。未卸载应用或清除资料。
- 本轮未宣称全部键盘卡顿已解决；已验证并安装用户要求的无卡片进出场动画版本。

## Play Comparison and Profile Installation

用户确认不卡顿的对照应用是官方 MemoFlow。小米 15 已安装 `com.memoflow.hzc073`，versionName 1.0.39、versionCode 46、installerPackageName com.android.vending，已打开确认，无需重新安装或替换官方版本。对照仓库 v1.0.39 的编辑器代码仍包含背景 blur、route 进场和立即聚焦，因此不能仅由这些效果推断版本性能差异。

新增 Android profile buildType 的 `.debug` applicationIdSuffix，使 profile APK 能覆蓋原测试版而不清除资料。使用 Flutter 3.41.9 执行 `flutter build apk --profile --flavor full --target-platform android-arm64 --no-pub` 成功；aapt 检查 package 为 `com.memoflow.hzc073.pro.debug`，apksigner 验证签名与原 debug APK 相同，APK 包含 AOT `lib/arm64-v8a/libapp.so`。`adb install -r` 返回 Success，启动 Status: ok，安装时间 2026-10-07 22:56:45（Asia/Taipei）。截图确认无 DEBUG 标记且既有列表正常显示。保留用户要求的无卡片动画设置与官方 Play 应用。

本轮仅修改 build.gradle.kts 的 profile 标识并完成实际构建、签名、安装与启动验证，未更改运行逻辑。`git diff --check` 无空白错误。没有可比的 profile/Play 帧率测量，尚不能确认 debug 开销是唯一原因，也不能宣称卡顿已解决；交由用户在此次 profile 版本上复测。

## User Acceptance

2026-10-08 用户反馈当前版本可以接受，并明确授权 commit。本次仅提交 Android 编辑器键盘性能、无卡片动画、profile 安装配置及对应测试与 OpenSpec 文件；已有 daily-writing-reminder 改动保持未暂存。用户体感验收不等同于量化帧率结论，未授权 push。
