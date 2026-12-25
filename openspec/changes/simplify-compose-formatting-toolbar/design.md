## Design

默认 top row 包含三个独立的 H1、H2、H3 按钮，以及 bold、italic、strikethrough、list、orderedList、taskList、codeBlock。其余格式 action 默认隐藏，但保留偏好解析和设置中的可恢复能力；插入功能仍在 bottom row。

feature-local 布局解析与按钮组件集中在 compose_toolbar_shared.dart。全屏工具列复用此 seam，避免主编辑、快捷输入与全屏表面重复实现。2026-10-24 按用户要求移除标题菜单与分组合并逻辑，H1、H2、H3 以文字按钮直接显示，各自遵守 supported、hidden、enabled 与 callback 状态及原有 row 排列；点击仅调用对应 heading callback，重复点击继续沿用原有取消标题行为。窄屏使用既有水平滚动。

旧默认布局使用完整 row、hidden actions 与空 custom buttons 判定，仅完全匹配的布局迁移；自定义布局、隐藏设置和自定义按钮保持原值。直接从旧 defaults 拷贝但未经持久化的偏好不强制覆盖。

## Modularity

保持 features -> data 的依赖方向，不新增 state/application/core -> features。抽取一般与全屏工具列重复的布局和按钮呈现，两个入口使用共同实现。治理文件记录不一致不在此次范围内更改。

## Review

openspec/checklists/requirements.md 与 openspec/checklists/ai-review.md 当前不存在。按同等项自检：用户授权为编辑工具列简化及 H1-H3 直接显示；保留草稿、附件和自定义；标题按钮必须实际调用原有格式处理；不改 API、不改 Apple 文件、不覆盖工作区其他未提交修改。

## Verification

验证新旧默认偏好、自定义布局保留、H1-H3 独立按钮、禁用状态、全屏和窄宽度工具列，并运行相关编辑回归及 flutter analyze。

### Results (2026-10-11)

- 使用 Flutter 3.41.9：`flutter analyze --no-pub` 通过，无问题。
- `flutter test --no-pub` 针对 memo_toolbar_preferences_test、memo_compose_toolbar_test、memo_toolbar_settings_screen_test、note_input_sheet_fullscreen_test、note_input_decoupling_guardrail_test、compose_keyboard_subscription_guardrail_test 全部通过，共 50 项。
- 集成测试确认 compact 选择 H2 后产生 `## Draft heading`，切换 fullscreen 再选 H2 取消标题；desktop quick input 选择 H3 后产生 `### Quick heading`。
- 更新设置拖放断言，使其验证相邻顺序；清空测试先滚动至按钮，避免工具箱扩大后点击未命中。
- `git diff --check` 通过；本次未修改 API 或 Apple 文件，未 stage、commit 或 push，保留工作区其他既有修改。

### Results (2026-10-24)

- 使用 Flutter 3.41.9，`flutter analyze --no-pub` 通过，无问题。
- 工具列、NoteInputSheet 全屏与快速输入、note input 解耦及键盘订阅 guardrail 共 27 项测试通过。
- 验证默认直接显示 H1-H3，每个按钮调用独立回调，自定义跨 row 排列及隐藏/禁用状态保留；compact 与 fullscreen 重复点击 H2 可取消标题，desktop quick input 点击 H3 可直接套用。
- `flutter build apk --profile --flavor full --target-platform android-arm64 --no-pub` 成功；`adb install -r` 成功，在 Mi 15 启动 `com.memoflow.hzc073.pro.debug`，确认进程存在且为 foreground activity。
- 安装前设备仅有正式版 `com.memoflow.hzc073`，按此前用户指定安装独立的 MemoFlow Pro 测试版；未卸载、清除或替换正式版数据。
- `git diff --check` 通过，无 API 或 Apple 修改，未 stage、commit 或 push。
