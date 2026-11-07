## ADDED Requirements

### Requirement: Independent daily Android reminder
系统 SHALL 提供独立写作提醒开关与每日时间，默认关闭、20:00。系统 SHALL 在 Android 启用该功能，且不依赖笔记提醒开关、已有笔记或勿扰时段。

#### Scenario: Writing reminder enabled without memo reminders
- **GIVEN** 写作提醒启用，笔记提醒关闭或列表为空
- **WHEN** 重排通知
- **THEN** SHALL 保留一个每日重复写作通知

#### Scenario: Change or disable either reminder
- **WHEN** 快速修改时间、切换开关或账户
- **THEN** SHALL 串行核对最新状态，两类提醒不能互相误删，无账户时取消通知

### Requirement: Persistence and scheduling
设置 SHALL 使用现有账户级 JSON 存储、备份和同步；旧数据缺失新字段 MUST 默认为关闭。排程 SHALL 使用当地日历时间，不补发已过的写作提醒，通知 ID MUST 不与笔记提醒冲突。

#### Scenario: Today time already passed
- **WHEN** 今日配置时间已过或等于当前时刻
- **THEN** 首次提醒 SHALL 从下一日开始，并每日重复

### Requirement: Permissions and navigation
用户启用时 SHALL 请求通知权限；缺少精确鬧钟权限 SHALL 允许非精确排程并提示可能延迟。排程失败 MUST 不反馈成功。通知点击 SHALL 打开首页，等待冷启动 gate 并保留登录、应用锁和草稿。

#### Scenario: Denied notification permission
- **WHEN** 用户拒绝通知权限
- **THEN** SHALL 不启用并提供系统设置入口

#### Scenario: Cold launch from writing notification
- **WHEN** 点击写作通知启动应用
- **THEN** SHALL 等待可用导航后回到首页，不显示笔记不存在提示，不绕过应用锁

#### Scenario: Resume after scheduling a writing test
- **GIVEN** 用户已安排一分钟写作测试通知
- **WHEN** 同一账户返回前景、修改每日时间或笔记设置并核对排程
- **THEN** SHALL 保留测试通知原定时间，即使每日和笔记开关均关闭
- **AND** 切换账户、注销、撤销通知权限或显式取消全部时 SHALL 取消该测试通知

### Requirement: Layer boundaries
纯排程及执行合并逻辑 MUST 位于 application 层，不导入 state 或 features；导航 MUST 留在 presentation 层。
