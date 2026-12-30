# Mac 白模影棚的窄侧栏

调研工单 [现代创作工具怎样在窄侧栏组织分页、参数和保存反馈？](https://github.com/SakurazukaKen/luma/issues/322)

**值得先验证的是切页后能否接着调，以及能否看出哪些修改还没保存。** 按既定分工，「动作」「表情」各自保留另存姿势或表情预设，「镜头」负责取景调整，「其他」集中保存校正、出图、复制和 AI 重绘。可试着固定四个页签，只让当前页的参数纵向滚动。操作留在所属页，跨页仍能看到简短的校正状态。

以下本机 Mac 版代码核对基于构建 119 的影棚说明，文件路径相对项目根目录。现有右栏宽度默认 320 px，底部另有出图栏（`deploy/web/pose.css:522–564`）。

## 一手资料与可试的做法

| 问题 | 官方资料记录的行为 | 影棚评审假设 |
| --- | --- | --- |
| 滚到页底怎样换页？ | Capture One 的[工具页](https://support.captureone.com/hc/en-us/articles/360002480678-Tool-Tabs-overview)内有固定区和滚动区。指针停在滑杆上时，滚轮默认滚动列表，也可改为调值。[滚轮设置](https://support.captureone.com/hc/en-us/articles/360004339077-Using-the-mouse-scroll-to-change-a-slider-s-value) | 固定区只放页签与必要状态。各页各记滚动位置，触控板扫过滑杆时只滚列表。用小窗比较常驻状态行占掉几行可编辑内容。 |
| 精调后想撤回哪一项？ | Motion 为同一对象提供[四类检查器](https://support.apple.com/zh-cn/guide/motion/motna544e594/mac)，其中一类随对象变化。用户可收起参数组、拖滑块或输入数字，也可从行菜单还原单项。[属性检查器](https://support.apple.com/zh-cn/guide/motion/motnc0638308/mac) | 四页名称固定，页内随所选关节显示常用项。让滑杆、带单位的读数和单项复位相邻。整组「动作复位」、表情「恢复识别」与本机校正「还原已保存」各写清对象（`README.md:359–364`）。 |
| 看对照时还能调吗？ | Capture One 的全图对照在调整时自动退出，分屏对照允许多数调整实时反映在调整后的一侧，裁切等操作会退出对照。[前后对照](https://support.captureone.com/hc/en-us/articles/360008828758-Comparing-images-with-the-Before-After-feature) | 影棚原始 SAM 只读，按住对照期间也不能出图（`README.md:382–385`）。可在页签附近显示「原始 SAM · 只读」和「返回造型」。切页或滚动都不解除只读。临时对照则在松开时回到编辑结果。 |
| 切走后怎样确认出图？ | Final Cut Pro 转码时可继续编辑，完成后有通知，共享检查器能回查记录，导出的文件可在访达中定位。[共享状态](https://support.apple.com/zh-cn/guide/final-cut-pro/ver1632ec4a/mac) | 出图完成时可跨页报「已保存白模与深度」，在「其他」保留「在 Finder 中显示」或失败原因与重试。复制和 AI 重绘分别报「已复制深度」「已准备三图」，只说明已完成的一步（`README.md:385–409`）。 |

## 评审时走一遍

1. **调手指，切到表情，再回动作。** 两幅画布的观察角度和取景、选中的手、手指弯曲程度、展开组和页内位置能否保留？窄窗口下是否出现横向滚动或读数遮挡？现有检查还假设出图按钮常驻（`Tests/Luma2/PhotoPose/StudioLayout.js:15–37`），后续可把按钮可达性放在「其他」页检查。
2. **只用键盘从页签到滑杆，再回画布。** W3C APG 的[页签指南](https://www.w3.org/WAI/ARIA/apg/patterns/tabs/)建议横向页签用左右键移焦，无明显延迟才随焦点激活，也可用空格或回车确认。[滑杆指南](https://www.w3.org/WAI/ARIA/apg/patterns/slider/)则把方向键用于单步调值。影棚部分点击会向原生端发送焦点请求，画布和相机标记也响应方向键（`deploy/web/pose.js:1838–1849, 1569–1577`、`deploy/luma2/studio/scene.js:259–264`）。检查每次按键是否只改变当前聚焦对象。
3. **实拍调表情，另存预设，出图期间再改动作。** 能否同时辨认「已另存表情预设」「已出图」与「校正未保存」？再试保存校正后只改焦距、保存中继续试调、写入失败。实拍机位和镜头独立记入场景，默认 Maid 另有自动记录规则（`README.md:359–369`）。校正以发起保存时的数值为准（`deploy/luma2/studio/corrections.js:66–161`）。可用 VoiceOver 检查切页后结果是否仍能获知且不抢焦点。[WCAG 2.2 第 4.1.3 条](https://www.w3.org/TR/WCAG22/#status-messages)要求标记语言内容中的状态消息可供辅助技术无需聚焦即可呈现。

这些资料提供交互先例和键盘检查依据。固定区高度、跨页提示的持续时间和每页位置是否值得保留，仍需在双画布原型中验证。
