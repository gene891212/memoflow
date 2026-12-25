## Decisions

1. 使用 MemoComposeBackdrop 统一普通与全屏背景处理。仅 Android 不执行背景 blur，其他目标保留既有参数；所有逻辑留在 features 展示层。
2. 使用 MemoComposeKeyboardPadding 单独读取 MediaQuery.viewInsetsOf，child 保持稳定；键盘显示状态读取 View 的当前 viewInsets，避免恢复控制器在父级建立完整 MediaQuery 依赖。
3. 不增加固定延时，也不改变自动聚焦时机；先消除可见的多余绘制和重建工作。
4. MemosListScreen 与媒体卡片仅订阅实际需要的 size/padding，避免背景列表参与每帧 IME 更新；增加源代码 guardrail 防止恢复宽泛 MediaQuery 订阅。专项订阅对其他平台的布局值保持一致。
5. 第一轮安装后用户反馈卡顿仍存在。小米 15 的 debug timeline 显示 UI 工作明显高于 raster，且键盘切换仍重建 MemosListScreen；追查发现 AppMotion.isEnabled 间接订阅完整 MediaQuery，令第一轮局部订阅优化失效。改为只订阅 disableAnimations 与 accessibleNavigation，并使用专项 widget 测试验证键盘 inset 不触发消费者重建、辅助功能开关仍即时生效。core 保持仅依赖 Flutter，不引入 features/state/application 依赖。
6. 用户确认仍卡顿，并要求删除动画。Android 的 NoteInputSheet.show 使用 AnimationStyle.noAnimation，去除卡片与遮罩的进出场过渡；系统键盘动画保持系统控制。平台 sheet wrapper 只转发可选的 Material sheetAnimationStyle，既有默认值不变，不修改任何 Apple 分支。验证 Android route 的正反向 duration 为零、卡片立即可见且关闭无残留。

## Boundaries

改动前后均为 features -> core/platform/state。共享展示 widget 不依赖业务 state，不引入 state/application/core -> features。此次未触及耦合热点。

## Play Comparison Build

用户确认官方 Play 商店 MemoFlow 1.0.39 使用相同手机与键盘不卡顿。下一轮采用 Flutter profile 模式排除 debug 编译开销；尚不能将 debug 与 Play 版本的差异归因于系统键盘。Android profile buildType 显式使用与 debug 相同的 `.debug` applicationIdSuffix，以覆蓋测试应用并保留其资料，避免创建需要重新配置账号的第三个应用。官方 Play package 和 release/play 的标识保持不变。安装前检查 APK package 与签名，安装后确认启动和 build mode；体感改善仍需用户复测。

## Verification and Risks

使用 widget 测试检查 Android 无背景 blur、键盘高度变化不重建稳定 child、普通/全屏模式文本及焦点保留。运行已有编辑器与键盘恢复回归测试和 flutter analyze。无法用 widget 测试证明真实 Android 帧率改善，需要设备 profile 验证。Android 遮罩不再模糊背景是有意的视觉调整。

仓库缺少 openspec/checklists/requirements.md 与 ai-review.md；按范围、依赖方向、回归风险、验证证据逐项复核，不虚构检查文件内容。
