## 1. 实现

- [x] 1.1 固定列表、详情和草稿完整正文和引用策略，禁止浮动收起，统一引用任务索引。
- [x] 1.2 移除折叠设置，取消列表、草稿和阅读器默认媒体数量与高度限制。
- [x] 1.3 更新已有组件回归覆盖旧偏好、长文引用、内文图片、混合 HTML 图片保留和多图展示。
- [x] 1.4 移除详情阅读 UI 的 workspace preferences 直接依赖，并扩展架构 guardrail。

## 2. 验证

- [x] 2.1 运行相关 memo 展示测试及 architecture checks。
- [x] 2.2 运行 `flutter analyze`，检查变更范围、编码和 diff。

## Verification notes

- 环境：Flutter 3.41.9 / Dart 3.11.5。
- 六份相关展示测试共 160 个案例；最后修正 clip 测试夹具，使源 memo 包含图片正文后，单独重跑全部 35 个卡片测试通过，其余五份测试已通过。覆盖列表、详情、草稿、媒体网格、图片预览和 Windows 列表交互。
- `flutter analyze --no-pub`：No issues found。
- 阅读器及模块边界 guardrails：38 个案例通过。
- 完整 `test/architecture`：120 个通过、1 个既有失败。`macos_public_shell_guardrail_test.dart:51` 使用 LF 字面量匹配继承文件中的 CRLF；已确认 `ios` / `macos` 无 diff，遵守隔离要求保留原文件。
- `git diff --check` 通过；锁文件和分析配置无变更；未暂存、提交或推送。
- 未执行大规模长文、多图性能基准；后续 APK 构建和设备更新记录见下方。

## 3. 用户后续确认：图片逐张完整展示

- [x] 3.1 添加原比例单列图片展示及自然高度支持，并在 memo 列表、草稿和阅读器启用。
- [x] 3.2 内文图片采用完整宽度，不限制展示高度，保留认证、本地授权和预览。
- [x] 3.3 验证宽图、竖图、未知尺寸、媒体顺序及点击预览，执行分析与相关回归。
- [x] 3.4 构建同套件的 full profile APK，覆盖更新 Mi15 并检查实际画面。

### Follow-up verification

- Flutter 3.41.9 / Dart 3.11.5；`flutter analyze --no-pub`：No issues found。
- 图片网格、内文图片及共享图片 tile 测试：22 个通过，包含未知尺寸图片实际解码后的自然高度、已知横竖比例、混合媒体顺序和完整源选择。
- 列表卡片、详情、草稿、列表页面、Markdown smoke / HTML 和阅读器 guardrail 回归：157 个通过。
- `git diff --check` 通过；未修改 API、Apple 文件、锁文件或 Android 配置。
- `flutter build apk --profile --flavor full --dart-define=APP_CHANNEL=full --target-platform android-arm64 --no-tree-shake-icons --no-pub` 成功。
- 使用 `adb install -r` 更新 Mi15 上的现有 `com.memoflow.hzc073.pro.debug`，保留原有数据；启动后确认原有 memo 列表可用，既有图片完整横向展示、保持原比例，不再显示方形裁切缩略图。
