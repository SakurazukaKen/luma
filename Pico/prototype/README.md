# Luma 空间选片试用原型

用于试选并讨论[怎样用手势连续选片，又能随时进入白模并回到原来的照片？](https://github.com/SakurazukaKen/luma/issues/208)。这是独立分支中的一次性浏览器原型。请在包含 `deploy/web` 的这份仓库里双击 `Pico/prototype/index.html`。Mac 在仓库根目录也可运行 `open Pico/prototype/index.html`。

所有变更都在内存中。刷新会清空试选结果。原型不接 NAS，不向计算节点发送照片。合照采用手工标出的示意轮廓。白模由 Luma 现有的 `pose-model.js` 和 `pose-female.js` 配合预设姿势绘制。点按代替捏合，拖动旋转白模，滚轮缩放。已接入可直接调整关节的白模摆姿试验。真实推理、真机手势、空间定位和头显长期存储留给后续验证。

## 先试摆姿

[用手抓整具白模与捏住关节摆姿，怎样切换才不会误操作？](https://github.com/SakurazukaKen/luma/issues/211)采用手眼协同。打开 `index.html?view=pose`，或从第一张样片进入「照片转白模」再点「摆姿」。合照先选具体人物。没有有效骨架先走完整识别。[早先三种交互的对照版](https://github.com/SakurazukaKen/luma/tree/94a1add1c9655224fc68d7397edb224f6c05bad3/Pico/prototype)仅供回顾。

| 头显上的目标行为 | 浏览器模拟操作 |
| --- | --- |
| 注视预选 | 移到关节圆点或整件菱形，确认高亮部位。重叠时可用右栏同名目标。只看不会改变姿势 |
| 抓取并移动 | 按住目标拖动，抓住后不随视线换目标。W / S 按相机方向调整关节深度。抓空不移动摆件 |
| 转腕调速 | 抓住时按 Q 或 E 模拟向两侧转腕，按 Shift 加大角度。松键回正停转。也可在抓住时滚轮每格调整 5°，按 R 回正 |
| 释放和取消 | 松手只记一步。Esc、双触点冲突和失焦取消本次编辑。撤销、重做保留最近 50 步 |

1. 抓住蓝色菱形平移整件，同时按 E，观察角速度和整件角度。松开 E 但保持抓取，继续移动。松手后撤销一次，检查位移和旋转一起还原。
2. 拖左腕让肘部弯曲，移过右腕，确认仍抓着左腕。右键拖动绕看，或用侧面预设调整前后深度。左右以白模自身为准，深度数字相对初始姿势沿模型正前方计算。
3. 固定两脚，再往斜下方拖动躯干，观察膝盖弯曲和脚底位置。复位姿势后可以撤销。转速和旋转轴的试用参数见[手眼协同](rendering.md#手眼协同)。
4. 点「另存」，在摆件架中试另存副本、打开和删除。未保存退出时可以放弃、保存或返回。仅当前网页内有效，刷新会清空。正式产品的[白模作为 VR 摆件时，哪些状态随空间保存，哪些随图库授权失效？](https://github.com/SakurazukaKen/luma/issues/210#issuecomment-8196311342)另有长期保存要求。

示范使用合成动作和现有三维求解器，移动整件用屏幕平移、转向和缩放模拟。真实眼动、抓握识别、腕部追踪、接触解除、房间锚点和关节限位仍需真机验证。

## 与当前 Luma 的衔接

参照[Luma 2 Mac 与 Web 界面重构与交互统一决策地图](https://github.com/SakurazukaKen/luma/issues/213)，保留轻量选片范围。顶部切换单张和网格，左侧可收起拍摄日，右侧用 I 展开照片信息。活动按钮显示本次模拟任务。界面用深灰画布、薄荷色选中态、金色星级和线性图标。PICO 保留手动换片、显式清分，评分或收藏变化后先留在当前照片。

按拍摄日、星级下限和「仅收藏」叠加筛选。条件可逐个移除。进入白模对照后，右侧改为人物和造型面板，退出后恢复原先的栏位和选片状态。合成图库只展示有依据的字段，不虚构 EXIF 或同步回执。

| 打开方式 | 可以检查的操作 |
| --- | --- |
| `?view=model&sample=1` | 并排、叠加、透明度、聚焦、原片视角、收起照片和整款换发 |
| `?view=model&sample=2` | 选定人物并模拟生成，切人、返回、从任务复查和双人同场 |
| `?view=model&sample=3` | 没有骨架即未识别。点「识别并生成白模」走完整识别，取消仍为未识别，成功后亮起白模角标并开放造型 |

预设动作由通用展示模型渲染。叠加位置和聚焦范围是示意。PICO 的对照对象是照片和当前白模，不提供原始 SAM 切换。正式摆件采用完成体型映射和接触修正的新版造型。浏览器中的关节编辑使用示范造型，不包含私有资源。已确定的规则与验收要求见[渲染与编辑衔接记录](rendering.md)。

### 离线打包

直接打开网页会使用本分支内的渲染器。也可在本目录运行 `node bundle.cjs Luma-PICO.html` 导出单文件。可选的第二个参数为本地 Luma 源码根目录，只从指定目录读取 `deploy/web/pose-model.js`。如果本地渲染器尚未发布，生成的文件只用于本机试用，不能提交到公开分支。

## 先看网格，再用单张精看

用户已确认默认使用 A 底部胶片带，并提出需要高密度网格。网格占用整个选片区，作为三个单张布局共用的独立视图。

- 顶部点「网格」或按 G。桌面可选 6、9、12、16 列，默认 12 列，窄屏按宽度调整。也可用 + 和 − 调整缩略图。可直接打开 `index.html?view=grid&columns=12`。
- 单击选中，用方向键在网格中移动。可以直接打星、清分、收藏、撤销，也可按 M 打开白模。双击、回车或点「查看单张」看大图，按 G 返回。返回时保留当前照片、放大位置、筛选、网格密度和滚动位置。
- 选「仅未评分」后打星，照片暂留原格。选择下一张时再把刚才那张移出筛选。选择 12 月 02 日可单独试选 64 张连续动作样片。每张照片分别记录选片结果。

## 单张布局试选

默认单张下用方向键或滚轮翻片，胶片带上的滚轮横移。附加参数 `?compare=1` 时可用底部左右按钮重看三种布局。

| 入口 | 布局 | 试用重点 |
| --- | --- | --- |
| `?variant=A` | 底部胶片带 | 交替点缩略图和星级，观察主图的可用空间 |
| `?variant=B` | 侧边选片墙 | 多张跳选，观察缩略图、主图和评分之间的移动 |
| `?variant=C` | 环绕选片 | 连看前后动作，观察相邻照片会不会分散注意力 |

1. 选 12 月 18 日和「仅未评分」。点「网格」，双击第一张，按 + 放大，拖动平移。给它四星，仍停留原片。收藏后手动翻到下一张，再撤销两次，核对选中的照片、放大位置和筛选。
2. 清分用划线星标或 0。J、K 翻片，1–5 评分，F 收藏，⌘Z 或 Ctrl+Z 撤销。100% 时左右滑动主图也能翻片。
3. 第一张直接打开「白模」。试试旋转、复位、收起照片再返回。第二张是合照，点轮廓或编号，确认模拟识别。马上返回选片，切换照片。约四秒后查「后台任务」，打开原人物，再为另一人生成，选「双人同场」。返回后检查刚才的选片位置。

## 重构前的桌面观察

在 1200 × 810 的 Chrome 窗口中，12 列可完整显示 72 张，16 列可一次显示全部 73 张。实测 6 列时选中第 43 张，打开单张并放大到 150%，返回网格时仍停在原来的 1093 px 位置。打开白模再返回，选中项和滚动位置不变。还核对了按方向键跨行、打星停留、切换照片后移出筛选、撤销及模拟生成完成后保持当前位置。列数是浏览器原型的试用参数，头显需按角尺寸和手势命中情况调整。

### 首次九张样片的布局比较

以下记录对应[最初的九张样片版本](https://github.com/SakurazukaKen/luma/tree/b58e89e92d3c36844ae7436eaa9e1ac9add93a0c/Pico/prototype)，增加连拍后胶片带会滚动。Chrome 视口 1200 × 810。从 (600, 310) 开始，先点四星，再依次点击下一张的缩略图和四星，直到第六张。C 点右侧预览。只累加相邻点击中心的直线距离，未使用快捷键或翻片按钮。

| 布局 | 点击路径 | 方形主图边长 |
| --- | ---: | ---: |
| A | 1,528 px | 475 px |
| B | 9,865 px | 560 px |
| C | 5,837 px | 551 px |

该路径中 A 的缩略图和评分控件靠得最近，B 的主图最大。旧版按实际指针移动统计，带绕行时会不同。浏览器检查覆盖筛选后停留、手动翻片、撤销、清分、空列表恢复、切换布局、白模返回、合照异步完成和取消。A 窄屏横向滚动 97 px 和 B 侧栏纵向滚动 158 px 都能在对照后恢复。三个布局都已把缩放控件移到照片外面。

指针距离不能估算捏合误触、抬臂疲劳、立体遮挡和空间舒适度，这些仍需真机测试。

## 样片

[新增 64 张连拍样片](sequence.png)由内置 ImageGen 生成，单格分辨率约 157 × 157，仅用于比较排列和操作。额外样片沿用示范姿势，不推断实拍结果。生成提示词如下。

```text
A square, photorealistic 8 by 8 contact sheet of 64 individual high-end editorial dance and fashion photographs. The output is a perfectly regular grid of EXACTLY EIGHT EQUAL COLUMNS AND EIGHT EQUAL ROWS. Every cell is the same size, an exact square. Straight horizontal & vertical seams at exactly every eighth of the frame. Each square is a different frame of a continuous photoshoot. Full bleed edge to edge. ABSOLUTELY NO borders, gutters, dividers, white margins, lettering, logos or numbers. Each square is a clean complete professional photograph. Photos only, no UI.
Each row is a sequence of 8 photographs of one professional adult woman dancer about age 28, fully clothed in a gorgeous, flowing long sleeve full length gown. One figure per cell, different dynamic poses in each, editorial photography, deep atmospheric colors, beautifully lit, decisive moment action shot. Include a wide variety of movement, composition, direction and camera angle. Keep full figures centered with space above and below in most cells.
Row 1 has 8 images: windswept beach at sunrise, crashing teal waves and golden light, dancer in warm orange flowing silk, arms dancing gracefully.
Row 2 has 8 images: ivory dress dancing in bright seaside surf against blue sea and cliffs.
Row 3 has 8 images: teal dress in a forest glade with sunbeams, deep emerald.
Row 4 has 8 images: rust dress in the desert at sunset, wind and sand.
Row 5 has 8 images: deep red flowing gown in a dark burgundy studio with a sunlit red circle on the wall.
Row 6 has 8 images: blue and white costume in a bright blue modern studio, geometric shadows.
Row 7 has 8 images: long butter yellow dress in white stucco architecture with arches and Mediterranean sunlight.
Row 8 has 8 images: atmospheric lavender field at dusk and long purple dress.
Make a meticulous precise 8 × 8 square contact sheet of 64 color photographs. The balance of colors within each row feels natural. Zero lines, zero frames or labels.
```

[九张合成样片](samples.png)由内置 ImageGen 生成，没有使用用户照片。以下是生成提示词。

```text
A precise 3 column x 3 row full bleed PHOTOGRAPHIC contact sheet, a single square file with 9 equal-sized SQUARE cells, perfect aligned 1/3,2/3 seams, zero margins, no borders, no type anywhere. A photographer's selection of stunning color editorial dance photographs for a test gallery. Nine different REALISTIC photographs, consistent exceptional photographic quality, professional full frame camera. Everyone fully dressed, adults age 25-35, realistic hands and anatomy, professional contemporary dancers, all full bodies framed with breathing space around feet and raised hands. Distinct poses, colorful flowing fabric and dramatic light. Each cell is its own frame. NO watermark, lettering, captions, numbers, logo, or text.
TOP THREE SQUARES: Wide seaside ballet photos with turquoise breaking waves at golden hour and luminous sunlight. Top left: one adult East Asian woman full length centered facing camera, waving her left hand gracefully above her left shoulder, her other arm down, in an orange tangerine billowing long sleeve silk dress blowing to the left standing on a wet reflective beach, breathtaking orange against teal, hair blowing, sea spray. Top middle: exactly TWO adult East Asian women dancing side by side on the beach with a clear gap between the two people, one at 29% and one at 71% across their square, one in a cream flowing dress other in an orange dress, outer arms up. Top right: one woman, white flowing fabric, outstretched arms spinning in sea breeze, blue ocean and rocks.
MIDDLE THREE SQUARES: Striking cinematic modern dance studio photography, moody colored shadows on sculptural backgrounds. Middle left: male dancer in cobalt wide leg pants and full navy tunic with one arm out, bright sky blue studio. Middle: woman in a flowing burgundy dress, arms high, sunlight on terracotta wall. Middle right: man in a loose black suit gracefully in motion backlit by a large round amber spotlight, dark red studio.
BOTTOM THREE SQUARES: Outdoor fashion dance in sunny brutalist architecture, strong graphic cast shadows. Bottom left: dancing adult woman wearing a butter yellow dress in front of a white stucco wall. Bottom center: man in cream full length dancewear dancing in front of a concrete geometric arch. Bottom right: one dancer in a flowing dark emerald outfit, leaning under a slanted patch of sunlight on a blush wall. Realistic COLOR photography on all nine cells, exactly three equal squares per row, three rows.
```
