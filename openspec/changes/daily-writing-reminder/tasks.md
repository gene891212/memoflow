## 1. Implementation
- [x] 1.1 扩展设置及兼容序列化，补充 slang 文案。
- [x] 1.2 提取时间规划与合并执行 seam，实现 Android 重复通知及独立开关。
- [x] 1.3 接入首页点击、冷启动等待、权限状态和测试通知。

## 2. Verification
- [x] 2.1 添加设置、时间/DST、合并执行、通知及导航测试。
- [x] 2.2 添加架构 guardrail，运行 flutter analyze、focused tests、architecture tests、完整 flutter test。既有 macOS 换行检查失败详见 implementation-notes.md。
- [x] 2.3 记录工具链、实际结果及 Android 装置验证；确认没有 API/Apple 修改或提交推送。

## 3. Test notification regression
- [x] 3.1 确认同一账户重排会清除一分钟测试通知，修正保留及账户隔离，并串行执行测试排程。
- [x] 3.2 补充回归测试，运行分析、提醒和架构测试，并使用 Pixel 10 虚拟装置验证原生排程及送达。正常修正版已更新到小米 15；该实机的修正后送达尚未验证。
