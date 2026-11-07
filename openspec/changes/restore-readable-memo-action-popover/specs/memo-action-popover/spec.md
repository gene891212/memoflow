## ADDED Requirements

### Requirement: Memo actions are readable and touchable

笔记列表与详情的共享操作菜单 SHALL 使用可读且紧凑的 logical pixel 尺寸，正文基础字号 SHALL 为 14，最大宽度 SHALL 为 288，列表操作触控高度 SHALL 不小于 48。主操作底圆 SHALL 为 40，分组标题 SHALL 与分隔线留有间距。

下方列表、删除与标题的内容左右内缩 SHALL 为 16；标题上、下留白 SHALL 分别为 12、8，删除分隔线两侧垂直留白 SHALL 为 8。上方主操作网格排列 SHALL 保持不变。

#### Scenario: User opens memo actions
- **GIVEN** 用户在列表或详情打开「⋯」菜单
- **WHEN** 显示可用操作
- **THEN** SHALL 使用正常字号和触控尺寸
- **AND** SHALL 保留动作、分组和回调

### Requirement: Enlarged actions remain viewport-safe

菜单 SHALL 在窄屏与字体放大时避免网格内容溢出，SHALL 遵守安全区与屏幕边界，并允许纵向滚动。

#### Scenario: Large text on a narrow viewport
- **GIVEN** 视口宽度为 320 logical pixels 且字体缩放为 2
- **WHEN** 用户打开菜单
- **THEN** SHALL 不发生布局溢出
- **AND** SHALL 能滚动至底部动作
