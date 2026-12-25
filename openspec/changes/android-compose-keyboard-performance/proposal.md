## Why

Android 新增文章时，键盘弹出伴随全屏 BackdropFilter 和编辑器重建，增加 UI 与 raster 工作量。用户确认本次只处理 Android 键盘出现时的卡顿。

## What Changes

- Android 普通与全屏编辑器停用背景模糊，保留遮罩和编辑内容。
- 将键盘 inset 订阅隔离到小型布局 widget，避免键盘高度逐帧变化重建整个 NoteInputSheet。
- 背后的文章列表与媒体卡片改用 MediaQuery 的尺寸/安全区专项订阅，避免无关键盘 inset 更新重建列表。
- 保留键盘恢复、草稿、工具栏和自动聚焦行为。
- 用户后续要求删除动画：Android 新增文章卡片与遮罩改为立即进出场，保留系统键盘动画。

## Impact

修改 features/memos 展示层、core/AppMotion 的指标订阅、platform sheet 参数转发、Android profile 应用标识及相关测试；不修改 API、Apple 文件、商业逻辑或已有提醒功能改动。Architecture phase: evolve_modularity；涉及模块化检查项 4、8、10，共享展示逻辑提取到独立 widget，不增加反向依赖。配置与 AGENTS.md 的评分记录不一致，本次不修改治理配置。
