## Design

移除 `memo_card_action_menu.dart` 的 0.56 全局缩放后，用户反馈原始尺寸又过大、分组间距不协调。根据 Mi 15 实际画面分别调整：最大宽度 288、水平 padding 12、圆角 18、底圆 40、图标 20、正文 14。主网格高度由底圆 40、间距 6、纵向 padding 8、2 pixels 字形取整余量及向上取整的 `TextScaler.scale(14) * 1.4` 决定，正文显式使用 1.4 行高，支持大字且避免为图标过度留白。列表触控高度仍至少 48。

主网格上下 padding 8、行间距 4；「更多设置」标题使用顶部 12、底部 8 间距，删除分隔线上下 padding 8，统一为 8 / 12 的分组节奏。下方列表内容及标题在容器原有 12 水平 padding 上再加 4，图标、标题、删除与箭头相对菜单边缘均内缩 16；点击区域与 48 最小列高保持不变。上方六格不受此内缩影响。列表图标与文字间距 12，箭头 18。

沿用现有 popover 的安全区、屏幕边距、宽度上限与最大高度约束；长菜单可滚动。选中动作及点击外部关闭的回调不变。

## Modularity and Scope

列表与详情继续使用同一 feature-local 组件；不新增 state/application/core -> features 依赖，不修改存储或 API。此 UI 组件不是跨层耦合热点，新增回归检查约束可读性与可用性。工作区已有工具列、提醒与内容展开修改，全部保留。

## Review

`openspec/checklists/requirements.md` 与 `openspec/checklists/ai-review.md` 不存在。以同等项自检：依据实际 0.56 倍率修复；只更改菜单大小；保留动作与权限；验证窄屏、大字、屏幕边缘、关闭与动作选择。

## Verification

运行菜单组件及详情菜单相关测试、`flutter analyze` 与 `git diff --check`。设备未连接时不声称已安装或已在手机验证。

### Results (2026-11-08)

- Flutter 3.41.9：`flutter test --no-pub test/features/memos/memos_list_memo_card_container_test.dart test/features/memos/memo_detail_screen_test.dart --reporter expanded` 共 61 项通过，包含 320 logical pixels 窄屏、2 倍字体、48 logical pixels 触控高度、边缘定位、滚动选择及外部关闭。
- `flutter analyze --no-pub` 无问题；`git diff --check` 通过。
- `flutter build apk --profile --flavor full --target-platform android-arm64 --no-pub` 成功。
- 用户重新连接 Mi 15 后，`adb install -r` 更新既有 `com.memoflow.hzc073.pro.debug` 成功，并启动 MainActivity。未卸载、清除数据或修改正式版。
- 本次仅修改共享菜单及其组件测试，并添加此 OpenSpec；保留原有未提交工作，未修改 API 或 Apple 文件，未 stage、commit 或 push。

### Proportion and spacing iteration (2026-11-08)

- 对照 Mi 15 实际菜单确认原始 344 宽度与 54 底圆过大，标题紧贴分隔线，删除分组留白过宽。
- 调整为 288 宽度、40 底圆、20 图标、14 正文，整理分组间距；保留列表 48 触控高度。
- 测试补充菜单宽度不超过 300、主网格正常高度不超过 80、标题与分隔线至少 8 间距、删除区分隔间距为 12-20。修复字形高度取整导致的 0.4 pixel 溢出，61 项测试最终全部通过。
- 最终 `flutter analyze --no-pub` 和 `git diff --check` 通过；Android arm64 profile 构建成功，`adb install -r` 更新 Mi 15 原有 Pro 测试版成功。
- 在手机重新打开同一笔记的菜单，对照更新前后实际截图，确认尺寸与分组留白已调整，且菜单完整显示；未选择或执行笔记动作。

### Inset and vertical rhythm follow-up (2026-11-08)

- 根据用户确认，将标题和下方全部列表内容（含删除与箭头）水平内缩统一至 16，标题顶部留白 12、底部 8；上方网格、列高与点击回调保持原值。
- 组件几何检查确认标题及三个列表图标距菜单左缘 16，两个箭头距右缘 16，标题上方 12、到首列 8；既有窄屏及大字测试继续通过，共 61 项。
- 最终 `flutter analyze --no-pub` 与 `git diff --check` 通过，Android arm64 profile 构建成功。
- `adb install -r` 更新 Mi 15 既有 Pro 测试版成功；重新打开同一菜单并检查实际截图，确认下方左右对齐及标题留白生效，未执行任何笔记动作。
