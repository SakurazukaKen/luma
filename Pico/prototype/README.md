# Luma 空间选片试用原型

用于试选并讨论[怎样用手势连续选片，又能随时进入白模并回到原来的照片？](https://github.com/SakurazukaKen/luma/issues/208)。这是独立分支中的一次性浏览器原型。请在包含 `deploy/web` 的这份仓库里双击 `Pico/prototype/index.html`。Mac 在仓库根目录也可运行 `open Pico/prototype/index.html`。

所有变更都在内存中。刷新会清空试选结果。原型不接 NAS，不向计算节点发送照片。合照采用手工标出的示意轮廓。白模由 Luma 现有的 `pose-model.js` 和 `pose-female.js` 配合预设姿势绘制。点按代替捏合，拖动旋转白模，滚轮缩放。真实推理、编辑关节、保存摆件和真机手势留给后续验证。

## 试选

底部左右按钮或键盘 ← → 切换布局，三者共用同一份选片状态。

| 入口 | 布局 | 试用重点 |
| --- | --- | --- |
| `?variant=A` | 底部胶片带 | 交替点缩略图和星级，观察主图的可用空间 |
| `?variant=B` | 侧边选片墙 | 多张跳选，观察缩略图、主图和评分之间的移动 |
| `?variant=C` | 环绕选片 | 连看前后动作，观察相邻照片会不会分散注意力 |

1. 选 12 月 18 日和「仅未评分」。点「缩略图」，打开第一张，滚轮放大，拖动平移。给它四星，仍停留原片。收藏后手动翻到下一张，再撤销两次，核对选中的照片、放大位置和筛选。
2. 清分用 × 或 0。J、K 翻片，1–5 评分，F 收藏，⌘Z 或 Ctrl+Z 撤销。100% 时左右滑动主图也能翻片。
3. 第一张直接打开「白模」。试试旋转、复位、收起照片再返回。第二张是合照，点轮廓或编号，确认模拟生成。马上返回选片，切换照片。约四秒后查「任务」，打开原人物，再为另一人生成，选「双人同场」。返回后检查刚才的选片位置。

## 桌面观察

Chrome 视口 1200 × 810。从 (600, 310) 开始，先点四星，再依次点击下一张的缩略图和四星，直到第六张。C 点右侧预览。只累加相邻点击中心的直线距离，未使用快捷键或翻片按钮。

| 布局 | 点击路径 | 方形主图边长 |
| --- | ---: | ---: |
| A | 1,528 px | 475 px |
| B | 9,865 px | 560 px |
| C | 5,837 px | 551 px |

该路径中 A 的缩略图和评分控件靠得最近，B 的主图最大。页面底部实时统计实际指针移动，带绕行时会不同。浏览器检查覆盖筛选后停留、手动翻片、撤销、清分、空列表恢复、切换布局、白模返回、合照异步完成和取消。A 窄屏横向滚动 97 px 和 B 侧栏纵向滚动 158 px 都能在对照后恢复。三个布局都已把缩放控件移到照片外面。

需要试用者选出舒适的布局或组合。指针距离不能估算捏合误触、抬臂疲劳、立体遮挡和空间舒适度，这些仍需真机测试。

## 样片

[九张合成样片](samples.png)由内置 ImageGen 生成，没有使用用户照片。以下是生成提示词。

```text
A precise 3 column x 3 row full bleed PHOTOGRAPHIC contact sheet, a single square file with 9 equal-sized SQUARE cells, perfect aligned 1/3,2/3 seams, zero margins, no borders, no type anywhere. A photographer's selection of stunning color editorial dance photographs for a test gallery. Nine different REALISTIC photographs, consistent exceptional photographic quality, professional full frame camera. Everyone fully dressed, adults age 25-35, realistic hands and anatomy, professional contemporary dancers, all full bodies framed with breathing space around feet and raised hands. Distinct poses, colorful flowing fabric and dramatic light. Each cell is its own frame. NO watermark, lettering, captions, numbers, logo, or text.
TOP THREE SQUARES: Wide seaside ballet photos with turquoise breaking waves at golden hour and luminous sunlight. Top left: one adult East Asian woman full length centered facing camera, waving her left hand gracefully above her left shoulder, her other arm down, in an orange tangerine billowing long sleeve silk dress blowing to the left standing on a wet reflective beach, breathtaking orange against teal, hair blowing, sea spray. Top middle: exactly TWO adult East Asian women dancing side by side on the beach with a clear gap between the two people, one at 29% and one at 71% across their square, one in a cream flowing dress other in an orange dress, outer arms up. Top right: one woman, white flowing fabric, outstretched arms spinning in sea breeze, blue ocean and rocks.
MIDDLE THREE SQUARES: Striking cinematic modern dance studio photography, moody colored shadows on sculptural backgrounds. Middle left: male dancer in cobalt wide leg pants and full navy tunic with one arm out, bright sky blue studio. Middle: woman in a flowing burgundy dress, arms high, sunlight on terracotta wall. Middle right: man in a loose black suit gracefully in motion backlit by a large round amber spotlight, dark red studio.
BOTTOM THREE SQUARES: Outdoor fashion dance in sunny brutalist architecture, strong graphic cast shadows. Bottom left: dancing adult woman wearing a butter yellow dress in front of a white stucco wall. Bottom center: man in cream full length dancewear dancing in front of a concrete geometric arch. Bottom right: one dancer in a flowing dark emerald outfit, leaning under a slanted patch of sunlight on a blush wall. Realistic COLOR photography on all nine cells, exactly three equal squares per row, three rows.
```
