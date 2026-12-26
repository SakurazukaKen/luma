# 三款 SAM 脸型如何做白模表情

[三款二次元脸型的现有网格能支持哪些表情，哪里需要改造或外部资源？](https://github.com/SakurazukaKen/luma/issues/161) · **先在三款原脸上分别制作抬眉、眯眼、单眼闭合和闭口微笑。张嘴要逐款验过唇缝和口腔才开放。** 三款共用动作名，各自标定幅度、顶点和修正形态。这样能保留原作的眼形、鼻唇侧影与下巴比例。

## 哪些部位可以沿用

单图 SAM 在临时副本上替换头脸，再按变形后的曲面计算灰阶明暗。现有格式记录几何和身体绑定，未提供表情形态键。下表依据[造型说明](../../deploy/POSE-MESH.md#sam-网格造型)和[脸型识别与拼接代码](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/deploy/web/pose-model.js#L1674-L1821)。表中动作均为制作建议，尚未试雕。

| 脸型 | 眼睑与眉毛 | 嘴角、口腔与下颌 |
| --- | --- | --- |
| Maid | 发际边和眼缘点数相同，沿用位置判别。上下睑与睫毛一起动，闭眼要遮住第二处高光。独立眉片可分眉头、眉尾。 | 先试单侧提嘴角。下颌下方另接后颈片，开口前查唇缝，转下巴时固定耳根和后颈拼缝。 |
| Lady | 眼缘点数与 Maid 相同，眉片的顶点较少。重新标眼角，眉片先整体升降、倾斜，再试局部弯曲。 | 单独标嘴角与唇缘，查口内是否有背面遮挡。以本款颈环为固定边，侧看下唇到颏尖的弧线。 |
| Girl | 两眼边界点数不同，逐眼沿弧长配对上下睑。瞳孔在虹膜中心，独立圆片是高光。眉片单独贴合额面。 | 先查两嘴角能否独立移动、唇内面能否分开。颈口已做抬升和平滑，在调整后的中性脸上标下颌，防止张嘴拉长整张脸。 |

本次对三款网格做了只读连通性检查。沿用上述 `faceReference` 提取头脸，按共享边追踪开口，另查独立连通片。三款嘴部中央后方均有多个分离部件，无法据此认定为牙齿、舌头或完整口腔。以下判断须在受控环境逐款查看线框、剖面和灰模。

- **眼睑和眉毛**。固定内外眼角，让上下睑沿眼面合拢，半闭时加中间形态。若睑缘翻折或侧视漏光，局部补一圈睑缘和内侧遮挡面。眉片沿额面移动，侧视若悬空先修贴合，弯折成尖角再补边。
- **嘴角和口腔**。闭口笑让上下唇同步牵动颊部，检查唇线是否断裂。若已有独立上下唇缘、唇厚和封底，试做张口形态键。若唇缝焊死、嘴角被长三角面拉扯或能看穿后脑，先局部重排唇环、补内唇和暗灰口腔，再决定是否需要简化牙弓和舌面。
- **下颌**。小幅开口可把下颌绕耳前转动的结果烘成形态键。大幅开口试局部关节，带下唇、下巴和下牙，向脸颊及颈口逐渐减弱，固定上牙和鼻底。两种方式只选一个驱动开合，另加嘴角修正。

## 怎样组合和验收

建议用人物自身的左右侧 `L/R`，每项从 0（中性）到 1（本款通过验收的极值）。分侧做 `blink`、`squint`、`wide`、`browInnerUp`、`browOuterUp`、`browDown`、`smile`、`frown`。口部另设 `lipPart`、`pucker` 和 `jawOpen`，把分唇和下颌运动分开。

- 单侧挑眉笑可用 `browOuterUp.L + smile.L`。笑眯眼用双侧 `smile + squint`。同侧闭眼优先，逐渐压低睁大和眯眼量，避免重复挤压。嘴角上扬和下压先相抵。张嘴笑按 `jawOpen × smile` 加分侧修正，防止嘴角裂开。
- 每次从中性副本开始，在头部局部空间叠加动作，再按当前视线和变形后的眼裂限制可见虹膜与高光，最后重建法线。闭眼仍保留视线值。表情预设不写入原片视线、目光跟随或头姿。沿用[在同一套 SAM 网格上开关目光跟随](https://github.com/SakurazukaKen/luma/issues/146)，定位失效保留原方向。
- [头脸装配](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/deploy/web/pose-model.js#L1937-L2072)有固定顶点容量。补面后重查容量、边界识别、灰阶分区和眼部定位，按脸型和拓扑版本校验绑定。版本不符禁用对应形变，保留原造型，避免改动[共享中性脸或原片网格](../../deploy/web/pose-model.js)。
- 扩展[三脸回归](../../deploy/pose-sam-faces.test.cjs)，逐脸看正面、左右斜侧、纯侧和仰俯视角。测零、半程、满幅及回零，叠加单眼闭合与极端视线、张嘴笑与低头。检查无穿插、漏光、浮眉、颈缝或灰阶闪烁。切脸与反复开关跟随后，同机位回零应恢复中性白模画面，身体、发型和相机不漂移。

### 渲染页先试哪些滑块

建议先让用户试六项。眼睛开合从闭眼到睁大，眉高、眉倾和嘴角都能向两端调，张嘴与圆嘴分别控制开合和收拢。展开后再分左右眼、眉和嘴角，另调眯眼、分唇和下颌。拖动一个参数时保留其他识别结果。例如只想让左眼闭上，右眼和嘴角应维持原来的笑意。没有通过张口检查的脸型应标明限制。

本次在本地工作树以核验过的造型包运行 `node --test deploy/pose-sam-faces.test.cjs deploy/pose-surface.test.cjs`，138 项通过，无跳过。覆盖已有目光跟随、造型和单图预览。本地包含尚未推送的目光跟随改动，公开基线的用例数量会有差异。本次没有制作形态键，也没有测试新表情或真人识别。

## 可借用的规范与样例

- [Blender 相对形态键](https://docs.blender.org/manual/zh-hans/4.4/animation/shape_keys/introduction.html)适合分区雕刻与组合纠正。先定拓扑，再做中性基准和各动作。按 [glTF 2.0 §3.7.2.2](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html#_morph_targets)逐点记录位移，先形变后蒙皮。跨脸型只传动作权重，顶点数相同也要核对点序。
- [VRM 1.0 Expressions](https://github.com/vrm-c/vrm-specification/blob/master/specification/VRMC_vrm-1.0/expressions.md)可借用左右眨眼、自定义动作及眨眼、口型、视线的覆盖规则。情绪预设没有规定具体形变。官方 [Seed-san](https://github.com/vrm-c/vrm-specification/blob/master/samples/README.md)可对照形变与视线如何分工。[作者说明](https://github.com/vrm-c/vrm-specification/blob/master/samples/Seed-san/README.md)列出 VirtualCast 和 [VRM Public License 1.0](https://vrm.dev/en/licenses/1.0/)，还须核对文件内的商用、修改、署名和再分发设置。本次未读取模型授权字段，建议只参考公开说明，三款脸自行制作。
- 要独立验证多个部件同时以半权重变形，可用 Khronos 的 [MorphPrimitivesTest](https://github.com/KhronosGroup/glTF-Sample-Assets/blob/main/Models/MorphPrimitivesTest/README.md)。按 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)分享时保留来源、作者 ft-lab、许可链接并注明修改，使用 Draco 版另保留 Frank Galligan 的压缩署名。它只验证权重计算，闭眼和口腔仍须看实物。
