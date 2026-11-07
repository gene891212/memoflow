## Why

用户反馈笔记「⋯」展开的菜单特别小。共享菜单将宽度、字体、图标与间距统一缩放为 0.56，导致正文约 8.4 logical pixels、最大宽度约 193 logical pixels，影响阅读与触控。

## What Changes

- 移除统一缩小倍率；根据用户第二次反馈，采用 14 logical pixels 正文、20 logical pixels 主图标、40 logical pixels 图标底圆及 288 logical pixels 最大宽度。
- 主操作网格按文字缩放决定高度，不再将项目固定为正方形；列表操作保留至少 48 logical pixels 触控高度。
- 保留现有动作、分组、定位、安全区边界与滚动，列表及详情复用相同组件。
- 将标题与分隔线拉开，并缩减删除区多余留白，使用一致的紧凑间距。
- 根据后续确认，下方列表与删除内容左右内缩统一为 16，标题上下留白统一为 12 / 8；保留上方网格及列表触控高度。

## Impact

仅调整 feature-local 菜单呈现，不修改 API、资料或 Apple 文件。Architecture phase: `evolve_modularity`；不触及跨层耦合热点，保持现有共享 seam，并通过窄屏、大字及触控尺寸测试防止回归。
