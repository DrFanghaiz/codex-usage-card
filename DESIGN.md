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
  chart-input-light: "#d8dce0"
  chart-input-dark: "#4a5058"
  chart-cache: "#30a46c"
  chart-output-light: "#0d74ce"
  chart-output-dark: "#70b8ff"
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
    fontWeight: 700
    lineHeight: "1.1"
    letterSpacing: "-0.022em"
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
  panel: "22px"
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

依据 2026-12-08 确认的交互原型。统计首屏按周额度估算、账号实测变化、Token 与 API 等值、用量图形的顺序排列。预设区间与自选结果共用读数布局。

## Colors

中性使用 Sand 十二级，浅深主题分别对应 `sand-light-*` 与 `sand-dark-*`；这些值来自当前作用域内的 CSS，不是全局主题替换。

### Primary

主交互使用 Sand 主文字与浮层表面的反相组合；选中时间使用中性滑块，不引入额外品牌色。

### Secondary

非缓存输入使用浅灰／深灰，缓存输入使用固定绿，输出使用浅深蓝。每日柱从下向上为缓存、非缓存、输出；构成横条从左向右为非缓存、缓存、输出。非缓存段无缓存底座时加细边，构成横条最左段也保留细边。

**The Stable Data Color Rule.** 消耗图形用灰、绿、蓝区分非缓存输入、缓存输入和输出。账号实测变化用深浅主题可读的绿色和百分点，采样不足和覆盖缺口用文字标明。

警示使用 red 的文字、底和边框组合，不拿缓存绿表示成功。Sidecar 中额外生成的色带只服务预览，不是新增生产颜色。

### Neutral

Sand 1 用于宿主背景语境，2 为宿主背景色不可用时的浮层底色，3 为内嵌和轨道，4／5 表达悬停／按下，6 为细分隔，7 为边框，8 为浮层外边。12 为主文字，11 为次文字。10 用于未来日期等非正文元素。

## Typography

字体继承宿主 `--default-font-family`，缺失时使用前置表中的系统字体栈。数字使用等宽数字 `tabular-nums`，不为本轮引入字体资源。

主读数、次读数及正文的三层尺度分别对应 `primary-reading`、`secondary-reading`、`body`。标题、时间选项、图例、日标使用各自较紧凑的角色；单位可以降级，数值本身不能为塞进并排列而缩小。

本机主读数左对齐，26px、700 字重，「≈」使用较轻字重。账号变化单独一行，标签在左，11px 的读数在右，部分采样紧跟标签。展开可查看采样首末时间和其他设备的说明。标题旁的累计浮层各行均左对齐标签、右对齐数值，周额度估算使用 14px 加粗。长估算可在范围连接符后换行。

## Layout

浮层从官方额度按钮上方的统计入口向右展开，默认宽 260 CSS px。原生头像菜单更宽时随其宽度展开。视口较窄时收缩，两侧各留 12px。

浮层使用四列栅格、左右各 12px、列距 8px。统计、日历和设置复用相同的水平边距。标题与分段控件通栏，刷新在标题右侧，更新时间和本机控件版本在页脚。卡片随当前内容调整高度，视口不足时保留上下各 12px 安全距离。统计及设置正文保留细滚动条和键盘操作。

近 10 分钟、今日和单日自选显示 Token 构成条。本周显示固定七格的每日图，跨日自选显示可翻页的每日图。Token 与 API 等值行右侧提供「明细」，展开可见精确计数、缓存命中率、模型、Credits 与导出。区间标题上的日历图标进入时间编辑。

## Elevation & Depth

统计、设置和累计用量浮层复用宿主菜单背景色，选中的分段按钮由中性底板标识。内容分区主要依赖调性和细分隔。

**The Material With Content Rule.** 材质与内容共同进入和退出；中断或反向从当前可见状态继续，结束清理临时样式与动画。

设置往返、折叠和展开均从当前可见的上下边缘接续，收尾后清理临时样式。入场中收到用量结果时同步过渡高度，期间进入设置会保留当前边缘、横向位置和透明度。动画尺寸按 CSS 缩放比例换算，文字和图标保持原大小。时间范围、快捷时长、设置分组的选中底板使用同一套 220ms 位移过渡。日明细为 140ms。减少动态效果或进入后台时立即完成并清理。

## Shapes

统计浮层用 22px 圆角，累计浮层用 16px。设置分组用 10px，分段轨道用 9px，嵌入卡与日历用 8px。常用按钮与输入用 6px，日格与柱用 4px，开关和构成条使用全圆角。数据图形的圆角由父级裁切，堆叠段相接。焦点使用中性两像素轮廓与两像素间距。

## Components

### Buttons

「应用」使用中性反相实底，编辑后在按钮内显示小圆点。「现在」使用低权重文字按钮。其余主要是透明背景的文字或图标按钮，悬停使用 Sand 4，按下使用 Sand 5。焦点轮廓保持可见，动画期间允许再次操作。

### Time navigation and inputs

首次打开进入「今日」，再次打开恢复上次应用的区间。10 分钟、今日、本周、自选共用四格轨道，每格高 24px。自选编辑时只显示时间表单，刷新暂时停用。两行快捷键提供 30 分钟、1 小时、3 小时、5 小时、昨日、近 24 小时、近 7 天和近 30 天。开始与结束共用日期、秒级时间和日历按钮的列线，较窄时换行。手动输入和预设都写入草稿。点击「应用」提交精确区间，收到结果之后显示对应额度。按 Esc 先关闭日历，再取消草稿并恢复原结果。自选日期按统计时区显示与解析。

### Reading blocks

浮层用百分比显示本机额度估算，用百分点显示账号采样变化，覆盖不完整时在同一行标「部分」。Token 和 API 估算口径在「参考」中查看。首次读取显示骨架，刷新同一区间保留读数和更新时间。应用新的自选区间后先显示读取状态，失败时标明仍在显示上次结果。

### Daily chart and composition

日柱轨道高度由 `daily-bar` 控制，图例旁显示当前页峰值。无记录用基线上的虚线短桩，未来日期保留空位，降低日标层级。点日期显示星期、日期和该日模型入口，整段读数和查询区间照旧。选中底板与对应日期柱共用中心线，非缓存段保持可见边界。精确构成明细只列数值，比例条留在适用区间的主页面。

### Disclosures and settings

设置分为「通用」「提醒」「参考」「维护」。通用包含逐条回复用量、回复显示口径、12 小时制和统计时区。提醒包含阈值、恢复提醒、系统通知与相邻的测试按钮、本机预算。参考包含 Pro 套餐、ModelDial、OpenAI 价格与估算说明。维护集中自检、诊断复制、版本与网络代理，诊断原文放在有内边距的独立区域。分组卡片使用 Sand 底色，开关为 32 × 18px。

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

设计依据与实现见 [产品事实](PRODUCT.md) 和 [渲染源码](native-patch/native_patch.source.js)。
