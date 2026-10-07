## 1. 实现

- [x] 1.1 提取 Android 背景与键盘 padding 展示 widget。
- [x] 1.2 接入普通与全屏编辑器，隔离键盘指标读取；文章列表与媒体卡片使用专项尺寸/安全区订阅。

## 2. 验证

- [x] 2.1 增加键盘 inset 与 Android 绘制回归测试，以及展示边界 guardrail。
- [x] 2.2 运行编辑器、键盘恢复和架构回归测试及 flutter analyze，结果见 implementation-notes.md。
- [x] 2.3 检查最终 diff，记录真实设备验证限制。

## 3. 用户要求移除卡片动画

- [x] 3.1 Android NoteInputSheet.show 使用 AnimationStyle.noAnimation，平台 wrapper 仅转发可选参数。
- [x] 3.2 验证正反向 route duration 为零，运行 18 个相关测试与 flutter analyze。
- [x] 3.3 构建并覆蓋安装小米 15 测试版，保留已有资料并确认启动成功。

## 4. Play 版本对照

- [x] 4.1 确认官方 Play MemoFlow package、版本及安装来源。
- [x] 4.2 将 profile buildType 标识与 debug 测试应用统一，构建并检查 APK 后覆蓋安装。
- [x] 4.3 确认 profile 模式启动，记录对照限制并交由用户复测键盘体感。
