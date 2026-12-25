## ADDED Requirements

### Requirement: Android compose keyboard rendering

Android 新增文章的普通与全屏编辑器 MUST 避免全画面背景 blur，并保留编辑、草稿和键盘避让行为。

#### Scenario: Keyboard opens in compact or fullscreen compose

- **WHEN** Android 键盘高度变化
- **THEN** 编辑器 MUST 随键盘调整底部间距，文本和焦点 MUST 保留
- **AND** 键盘 padding widget MUST 不因 inset 更新重新 build 稳定的 child
- **AND** Android 背景 MUST 不使用 BackdropFilter

### Requirement: Presentation boundary

共享背景与键盘避让组件 MUST 保持在 features 展示层，MUST NOT 新增低层到 features 的反向依赖。

### Requirement: Immediate Android compose presentation

Android 新增文章卡片 MUST 直接显示和关闭，MUST NOT 播放 route 进出场动画；其他平台的默认过渡与系统键盘动画 SHALL 保持原有行为。

#### Scenario: Open or close a new memo

- **WHEN** 用户在 Android 打开或关闭新增文章卡片
- **THEN** route 的 transitionDuration 与 reverseTransitionDuration MUST 为 Duration.zero
- **AND** 草稿与自动聚焦行为 MUST 保留
