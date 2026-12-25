## Context

`MemosListMemoCardContainer` 是应用列表卡片的统一组合入口。`MemoListCard` 已有完整正文模式，媒体网格不传 `maxCount` / `maxHeight` 时支持完整展示。

## Decisions

- 在组合入口固定完整展示策略，避免历史 `collapseLongContent` / `collapseReferences` 配置改变结果。保留内部组件参数和偏好序列化兼容，避免扩大到配置迁移及无关控制器重写。
- 无折叠模式下，`collapseFromFloating` 不得收起内容，且不发布浮动收起几何信息。
- 列表完整模式和草稿不限制媒体数量及总高度；详情和阅读器默认限制改为 null。内部旧版折叠组件参数兼容保留，但应用组合入口只使用完整模式。
- 用户确认图片逐张完整显示：`MemoMediaGrid.fullWidthImages` 在 memo 展示入口启用，单列按原比例排版，使用 `BoxFit.contain`，保留预览点击和媒体顺序。视频使用完整宽度的 16:9 预览，不自动播放。
- `ImagePreviewTile` 支持自然高度及优先完整图片源；已知尺寸提前保留比例，未知尺寸由解码后的图片确定高度。缓存仅约束解码宽度，避免改变比例。
- `MemoMarkdown.fullWidthImages` 在阅读表面启用，内文图片占满可用宽度并取消展示高度上限；原本的本地文件授权、认证请求和图片预览保持有效。
- 详情、草稿不显示折叠控制；引用核取框按完整正文索引切换，避免显示策略与历史偏好造成索引错位。
- 继续使用现有 inline-image 策略，避免图片重复展示及未经授权的本地文件读取。
- 内文去重仅排除实际由当前语法模式渲染的图片；混合 Markdown / HTML 内容中未内嵌渲染的 HTML 图片保留在媒体网格，避免完整展示模式下消失。

## Modularity

Architecture phase: `evolve_modularity`。整体依赖方向保持 `features -> state/core/data`，不改动低层模块。触及 `memo_detail_screen.dart` 共享阅读展示热点时，移除 `features -> workspace_preferences_provider` 的直接依赖，并扩展阅读器架构 guardrail，防止展示再依赖工作区旧偏好。不新增 `state -> features`、`application -> features` 或 `core` 向上依赖。

## Review

项目指定的 `openspec/checklists/requirements.md` 和 `openspec/checklists/ai-review.md` 不存在。已核对：授权范围为 memo 阅读展示；旧偏好必须不影响列表；引用、内文图片、未引用附件均可见；保留图片去重、缓存、预览和任务交互；不修改 API 或 Apple 文件。工作区已有 daily-writing-reminder 改动，本次独立保留。

## Risks

完整正文与全部图片会增加卡片高度；缩图缓存继续有效，但没有进行大规模性能基准测试。默认 Flutter 3.47.1 / Dart 3.13.1 与旧图示套件不兼容；最终使用本机独立 Flutter 3.41.9 / Dart 3.11.5，与 CI 一致。已还原新版工具产生的锁文件和分析配置变更。
