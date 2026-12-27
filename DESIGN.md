---
name: Codex-bar
description: 本机用量浮层的视觉与交互规范
colors:
  sand-light-1: "#fdfdfc"
  sand-light-2: "#f9f9f8"
  sand-light-3: "#f1f0ef"
  sand-light-4: "#e9e8e6"
  sand-light-5: "#e2e1de"
  sand-light-6: "#dad9d6"
  sand-light-7: "#cfceca"
  sand-light-8: "#bcbbb5"
  sand-light-9: "#8d8d86"
  sand-light-10: "#82827c"
  sand-light-11: "#63635e"
  sand-light-12: "#21201c"
  sand-dark-1: "#111110"
  sand-dark-2: "#191918"
  sand-dark-3: "#222221"
  sand-dark-4: "#2a2a28"
  sand-dark-5: "#31312e"
  sand-dark-6: "#3b3a37"
  sand-dark-7: "#494844"
  sand-dark-8: "#62605b"
  sand-dark-9: "#6f6d66"
  sand-dark-10: "#7c7b74"
  sand-dark-11: "#b5b3ad"
  sand-dark-12: "#eeeeec"
  chart-input-light: "#64748b"
  chart-input-dark: "#94a3b8"
  chart-cache: "#16a34a"
  chart-cache-dark: "#34d399"
  chart-output-light: "#2563eb"
  chart-output-dark: "#60a5fa"
  warning-light: "#ce2c31"
  warning-dark: "#ff9592"
  warning-bg-light: "#feebec"
  warning-bg-dark: "#3b1219"
  warning-border-light: "#f4a9aa"
  warning-border-dark: "#8c333a"
typography:
  primary-reading:
    fontFamily: "var(--default-font-family, \"Segoe UI Variable\", \"Segoe UI\", \"Microsoft YaHei UI\", sans-serif)"
    fontSize: "26px"
    fontWeight: 600
    lineHeight: "1.08"
    letterSpacing: "-0.03em"
  secondary-reading:
    fontFamily: "var(--default-font-family, \"Segoe UI Variable\", \"Segoe UI\", \"Microsoft YaHei UI\", sans-serif)"
    fontSize: "11px"
    fontWeight: 600
    lineHeight: "16.5px"
  conversation-reading:
    fontFamily: "var(--default-font-family, \"Segoe UI Variable\", \"Segoe UI\", sans-serif)"
    fontSize: "14px"
    fontWeight: 700
    lineHeight: "16px"
  title:
    fontFamily: "var(--default-font-family, \"Segoe UI Variable\", \"Segoe UI\", \"Microsoft YaHei UI\", sans-serif)"
    fontSize: "12px"
    fontWeight: 600
    lineHeight: "16px"
    letterSpacing: "-0.01em"
  period:
    fontFamily: "var(--default-font-family, \"Segoe UI Variable\", \"Segoe UI\", \"Microsoft YaHei UI\", sans-serif)"
    fontSize: "11px"
    lineHeight: "1"
  body:
    fontFamily: "var(--default-font-family, \"Segoe UI Variable\", \"Segoe UI\", \"Microsoft YaHei UI\", sans-serif)"
    fontSize: "11px"
    fontWeight: 400
    lineHeight: "15px"
  legend:
    fontFamily: "var(--default-font-family, \"Segoe UI Variable\", \"Segoe UI\", \"Microsoft YaHei UI\", sans-serif)"
    fontSize: "10.5px"
    lineHeight: "15px"
  day-label:
    fontFamily: "var(--default-font-family, \"Segoe UI Variable\", \"Segoe UI\", \"Microsoft YaHei UI\", sans-serif)"
    fontSize: "9px"
    lineHeight: "18px"
rounded:
  panel: "17px"
  conversation: "16px"
  group: "10px"
  track: "9px"
  inset: "8px"
  control: "6px"
  cell: "4px"
  pill: "99px"
spacing:
  panel-inset: "12px"
  grid-columns: 4
  grid-gutter: "8px"
  component-gap: "8px"
  item-gap: "12px"
  group-gap: "16px"
  track-inset: "2px"
  row-gap: "8px"
  legend-gap: "8px"
components:
  button-apply:
    textColor: "{colors.sand-light-2}"
    backgroundColor: "{colors.sand-light-12}"
    rounded: "{rounded.control}"
    padding: "2px 8px"
  button-apply-dark:
    textColor: "{colors.sand-dark-2}"
    backgroundColor: "{colors.sand-dark-12}"
    rounded: "{rounded.control}"
    padding: "2px 8px"
  button-ghost:
    rounded: "{rounded.control}"
    padding: "4px 8px"
  period-track:
    backgroundColor: "{colors.sand-light-3}"
    rounded: "{rounded.track}"
    padding: "{spacing.track-inset}"
  endpoint-input:
    rounded: "{rounded.control}"
    height: "28px"
  daily-bar:
    rounded: "{rounded.cell}"
    height: "46px"
---

# Design System: Codex-bar

## Overview

依据 2026-12-08 确认的交互原型及 v3.7 界面与配色升级。统计首屏按本机与成员周额度估算、账号实测变化、Token 与 API 等值、用量图形与明细/成员折叠区的顺序排列。预设区间与自选结果共用读数布局。

## Colors

浮层优先继承宿主主题表面与文字令牌（`--p-bg`、`--p-ink`），回退中性层级使用 Sand 十二级（浅深主题分别对应 `sand-light-*` 与 `sand-dark-*`）；这些值仅作用于组件作用域内的 CSS，不是全局主题替换。

### Primary

强调色默认跟随 Codex 宿主（`codex`），并支持在设置中切换为跟随系统（`system`）、中性单色（`neutral`）或自定义主色（`custom`）；选中分段使用宿主或中性滑块底板。

### Secondary

默认柔和语义图表配色（`semantic`）下，非缓存输入使用石板灰，缓存输入使用绿色，输出使用蓝色（经 oklab 与宿主表面柔和调和）；另提供中性单色（`monochrome`）与 Okabe-Ito 色觉友好（`colorblind`）两套可选图表配色。每日柱从下向上为缓存、非缓存、输出；构成横条从左向右为非缓存、缓存、输出。非缓存段无缓存底座时加细边，构成横条最左段也保留细边。

**The Stable Data Color Rule.** 消耗图形默认用灰、绿、蓝区分非缓存输入、缓存输入和输出。账号实测覆盖完整时用强调色。部分实测和 Credits 使用中性色，采样间断、时钟回拨和触顶使用警示色。所有状态都有文字说明。

警示使用 red 的文字、底和边框组合，不拿缓存绿表示成功。Sidecar 中额外生成的色带只服务预览，不是新增生产颜色。

### Neutral

Sand 1 用于宿主背景语境，2 为宿主背景色不可用时的浮层底色，3 为内嵌和轨道，4／5 表达悬停／按下，6 为细分隔，7 为边框，8 为浮层外边。12 为主文字，11 为次文字。10 用于未来日期等非正文元素。

## Typography

字体继承宿主 `--default-font-family`，缺失时使用前置表中的系统字体栈。数字使用等宽数字 `tabular-nums`，不为本轮引入字体资源。

主读数、次读数及正文的三层尺度分别对应 `primary-reading`、`secondary-reading`、`body`。标题、时间选项、图例、日标使用各自较紧凑的角色；单位可以降级，数值本身不能为塞进并排列而缩小。

本机主读数左对齐，26px、600 字重。成员合计靠右，与本机估算按数字基线对齐，共用行首较轻的「≈」。并排时本机估算的「部分」改用百分号后的星号，悬停和屏幕阅读器保留原因。账号实测紧邻查询时间，长区间或窄窗口下另起一行。展开可查看采样首末时间、间断和成员采样等说明。标题旁的累计浮层按行对齐标签和读数。金额、近似符号与单位成组排版，长估算可在范围连接符处换行。

## Layout

新版统一侧栏下，统计入口嵌入侧栏底部官方额度圆环左侧（兼容旧版窄导航轨）；浮层默认宽 252 CSS px，旧版窄导航轨下若原生头像菜单更宽则随其宽度展开。视口较窄时收缩，两侧各留 12px。

浮层常规布局使用四列栅格，左右各 12px，列距 8px。标题与分段控件通栏，刷新与设置在标题右侧，更新时间和本机控件版本在页脚。弹层根据宿主缩放和可用视口计算边界，四周留 12px。常规窗口固定页头和页脚，高度不足时依次让页脚、页头和分段控件随正文滚动。累计用量浮层可向上展开，超长内容可用键盘滚动到末行。

近 10 分钟、今日和单日自选可在「用量明细」中查看构成条。本周期从实际重置时间开始，缺少重置记录时从统计时区的周一开始。本周期和跨日自选按七天分页。Token 与 API 等值卡下方提供「用量明细」（展开可见输入/缓存/输出比例、套餐内/Credits/待确认/免计费构成、按模型分布、账号 Credits 与复制/CSV/JSON 导出）及多人同步开启后的「成员」列表。区间标题上的日历图标进入时间编辑。

## Elevation & Depth

统计、设置和累计用量浮层复用宿主菜单背景色，选中的分段按钮由中性底板标识。内容分区主要依赖调性和细分隔。

**The Material With Content Rule.** 材质与内容共同进入和退出；中断或反向从当前可见状态继续，结束清理临时样式与动画。

设置往返、折叠和展开均从当前可见的上下边缘接续，收尾后清理临时样式。入场中收到用量结果时同步过渡高度，期间进入设置会保留当前边缘、横向位置和透明度。动画尺寸按 CSS 缩放比例换算，文字和图标保持原大小。时间范围、快捷时长、设置分组的选中底板使用同一套 220ms 位移过渡。日明细为 140ms。减少动态效果或进入后台时立即完成并清理。

## Shapes

统计浮层用 17px 圆角，累计浮层用 16px。设置分组用 10px，分段轨道用 9px，嵌入卡与日历用 8px。常用按钮与输入用 6px，日格与柱用 4px，开关和构成条使用全圆角。数据图形的圆角由父级裁切，堆叠段相接。焦点使用中性两像素轮廓与两像素间距。

## Components

### Buttons

「应用」使用中性反相实底，编辑后在按钮内显示小圆点。「现在」使用低权重文字按钮。其余主要是透明背景的文字或图标按钮，悬停使用 Sand 4，按下使用 Sand 5。焦点轮廓保持可见，动画期间允许再次操作。

### Time navigation and inputs

首次打开进入「今日」，再次打开恢复上次应用的区间。10 分钟、今日、本周期、自选共用四格轨道，每格高 24px，极窄时分两行。自选编辑时只显示时间表单，刷新暂时停用。快捷选项提供 30 分钟、1 小时、3 小时、5 小时、昨日、近 24 小时、近 7 天和近 30 天。日期、秒级时间和日历按钮共用列线，宽度不足时按组换行。手动输入和预设都写入草稿。点击「应用」提交精确区间。按 Esc 先关闭日历，再取消草稿并恢复原结果。自选日期按统计时区显示与解析。

### Reading blocks

浮层用百分比显示本机额度估算，用百分点显示账号周额度变化，部分采样在收起时标「部分实测」。Token 和 API 估算口径在「参考」中查看。首次读取显示骨架，失败时提供重试和自检。已有有效读数时，切换或刷新期间保留原区间、数值和更新时间，标出正在读取的选项。结果校验成功后同时更新时段、统计、成员和时间戳。失败时在原读数上方标明失败的区间并提供对应的重试操作。账号、套餐或统计时区改变后清除不兼容的读数。仅改变时制时就地重排时间，保留读数和展开状态。

### Daily chart and composition

日柱轨道高度由 `daily-bar` 控制，图例旁显示当前页峰值。无记录用基线上的虚线短桩，未来日期保留空位，降低日标层级。点日期显示星期、日期和该日模型入口，整段读数和查询区间照旧。同一区间收到补充结果时保留选中日、页码、展开状态和键盘焦点。窄窗口下，日期与翻页控件分行，模型名和用量分行对齐。

### Disclosures and settings

设置分为「通用」「提醒」「同步」「更多」，极窄时分两行。开关为 28 × 16px。校验、保存与复制结果紧邻对应控件，过期回执不能覆盖后续操作。

- 「通用」包含 Pro 参考套餐（Pro 账号）、逐条回复用量与显示单位、强调色与图表配色、12 小时制和统计时区。
- 「提醒」包含额度不足提醒与阈值、恢复提醒、系统通知与发送测试通知、本机预算。无效输入保留在原字段并提示纠正。预算留空或为零表示未设上限。
- 「同步」在创建或加入前说明共享范围。组主可比较两种全组周额度估算的误差并选择生效方式。区分近 14 天的平均绝对误差、上次可信误差及其日期、暂无可比样本。成员在线状态和用量是否过期分别显示。移出成员时确认区显示完整昵称。
- 「更多」集中版本检查与自更新、下载线路与加速代理设置、估算参考与价格说明、运行自检与复制诊断。诊断原文放在有内边距的独立区域。

### Conversation and replies

累计浮层与统计主卡共用 Sand 配色。后台用轮次标记确认对话归属并汇总该对话的本机记录，覆盖不足时显示实际状态。逐条回复使用「周估算」指明单位，悬停提示先显示 Token、缓存命中和可计价的 API 等值。缺少 Pro 参考档位时，两处入口均打开并聚焦套餐选择。

## Do's and Don'ts

### Do:

- **Do** 保持主读数上下堆叠；长范围按上下界分组换行。
- **Do** 使用 Sand 11／12 作为正文层级，保留标签和文字图例。
- **Do** 在编辑时收起额度和刷新，取消时恢复原结果及真实时间。
- **Do** 将来源、参考档位、价格与诊断集中在设置中。
- **Do** 遵守减少动态效果、键盘焦点与强制颜色模式。

### Don't:

- **Don't** 把本机估算、账号百分点变化或 API 等值改称真实本机扣量或实付费用。
- **Don't** 把无记录与采样不足填成零。
- **Don't** 让浅灰段无边界地贴住面板底色；无缓存底座时保留描边。
- **Don't** 把未来日期生成为可聚焦或可点击的按钮。
- **Don't** 恢复四个内容页签、旧 footer 额度卡、独立窗口或居中大 Modal。

设计依据与实现见 [产品事实](PRODUCT.md) 和 [渲染源码](native-patch/ui/)。
