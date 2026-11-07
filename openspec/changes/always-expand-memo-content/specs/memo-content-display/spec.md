## ADDED Requirements

### Requirement: Memo content is fully visible

应用 memo 列表、详情和草稿 SHALL 默认展示完整正文和引用，不因历史折叠偏好隐藏内容，不显示正文展开或收起按钮，也不允许浮动收起操作隐藏内容。支持内文图片的阅读表面 MUST 直接显示内文图片。引用任务 MUST 采用完整正文索引。

#### Scenario: Long memo with historical collapse settings
- **GIVEN** 历史正文及引用折叠偏好为 true，memo 包含长文和引用
- **WHEN** 打开 memo 列表
- **THEN** 完整正文及引用直接可见，正文无行数截断，没有展开或收起按钮

#### Scenario: Inline images
- **GIVEN** memo 包含内文图片及未引用的图片附件
- **WHEN** 卡片首次显示
- **THEN** 内文图片直接渲染，未引用附件仍展示，已内嵌图片不会在附件网格重复显示

### Requirement: All memo media is displayed

列表、草稿及阅读器 SHALL 默认展示全部媒体，不以固定数量隐藏剩余图片，不限制媒体区域总高度；MUST 保留缓存及点击预览行为。

#### Scenario: Full-width pictures without cropping
- **GIVEN** memo 含横向图片、竖向图片或没有尺寸元数据的图片
- **WHEN** 显示 memo
- **THEN** 图片逐张占满可用卡片宽度并保持原比例，不裁切为九宫格缩图，未知尺寸在解码后采用自然高度，点击仍能打开预览

#### Scenario: Tall inline image
- **GIVEN** memo 包含内文长图
- **WHEN** 阅读 memo
- **THEN** 长图按可用宽度完整展开，不受旧展示高度上限压缩

#### Scenario: More than nine media items
- **GIVEN** memo 含有超过九个媒体项目
- **WHEN** 展示 memo
- **THEN** 全部项目显示，无 `+N` 隐藏入口，媒体网格随内容增高

### Requirement: Reading display preserves modularity

共享 memo 阅读 UI MUST 接收显示输入，MUST NOT 直接依赖 `workspace_preferences_provider` 来决定正文折叠，MUST NOT 新增低层向 `features` 的反向依赖。

#### Scenario: Reading UI dependency audit
- **WHEN** 运行阅读器 architecture guardrail
- **THEN** 详情共享阅读与 `MemoReaderContent` 不导入 `workspace_preferences_provider.dart`
