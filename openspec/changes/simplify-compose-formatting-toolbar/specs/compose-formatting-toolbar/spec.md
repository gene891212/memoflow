## ADDED Requirements

### Requirement: Default compose toolbar stays compact

编辑工具列 SHALL 默认直接显示 H1、H2、H3、粗体、斜体、删除线、无序列表、有序列表、任务列表及代码块，SHALL 保留附件、草稿等插入功能。

#### Scenario: Existing default preferences are loaded
- **GIVEN** 工作区保存了此前未自定义的默认布局
- **WHEN** 读取 toolbar preferences
- **THEN** SHALL 使用简洁默认布局
- **AND** SHALL 不覆盖已自定义的布局或按钮

### Requirement: Heading actions are directly accessible

一般、全屏与快捷输入编辑 SHALL 使用同一 feature-local 标题按钮实现，SHALL 将可见且受支持的 H1-H3 直接显示为独立按钮，SHALL 保留其自定义 row 排列。

#### Scenario: Heading is selected
- **GIVEN** 编辑器有可见且受支持的标题 action
- **WHEN** 用户点击对应 H1、H2 或 H3 按钮
- **THEN** SHALL 调用该级别的原有格式回调
- **AND** SHALL 不调用其他级别的回调

#### Scenario: Headings are customized
- **GIVEN** 用户隐藏一个标题或把标题移动到另一 row
- **WHEN** 渲染编辑工具列
- **THEN** SHALL 遵守隐藏设置和排列，不合并标题按钮

#### Scenario: Compose is busy
- **GIVEN** 标题 action 被禁用
- **WHEN** 用户使用工具列
- **THEN** SHALL 不执行禁用的标题操作
