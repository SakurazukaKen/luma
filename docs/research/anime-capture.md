# [VTuber 与二次元游戏如何处理半闭眼、唇形和夸张表情的组合变形？](https://github.com/SakurazukaKen/luma/issues/171)

建议保留 A 版布局和 15 个输入，优先做好两个中间状态。**半闭时睫毛沿眼球滑动，微张时上下唇仍能沿同一条曲线合拢**。先用固定输入检验造型和遮挡，再校准面捕。这样能区分半闭眼本身画得不对，还是输入从未到达闭眼值。

## 一手资料能确认什么

- **面捕与造型分开调。** VRoid Studio 可为同一表情分别设计眉、眼、口，角色的中性脸也可能带有非零设置。Warudo 按模型选择映射，再逐通道调整阈值、输入和输出范围，双眼联动可选。[VRoid 表情编辑](https://vroid.pixiv.help/hc/en-us/articles/4408150140825-How-to-use-the-Expression-Editor) · [Warudo 面捕设置](https://docs.warudo.app/docs/mocap/face-tracking)
- **同一动作可能被计算两次。** UniVRM 列出笑脸加发音导致嘴张过大、悲伤加眨眼使眼睑穿入脸颊、眨眼加转眼使眼球穿模。VRM 1.0 可分别保留、抑制或阻断程序生成的眨眼、视线和口型。[UniVRM 表情设置](https://vrm.dev/univrm1/vrm1_tutorial/expression/)
- **眼睑和唇缘可以共用引导面。** Blender Studio 用带状网格引导眼睑骨骼，另取一条可在上下睑间调整的闭合目标。嘴角在大幅拉动时另做校正形态。Live2D 的二维教程则让虹膜受眼白范围裁剪、闭眼时眼白藏入睫毛，并要求闭嘴时上下唇线对齐，以免插值时变形。[眼睑引导](https://studio.blender.org/training/facial-rigging/eyelids-ribbon-mesh/) · [闭合目标](https://studio.blender.org/training/facial-rigging/auto-blink/) · [嘴角校正](https://studio.blender.org/training/facial-rigging/chapter/mouthcorner-shape-keys/) · [Live2D 眼口教程](https://docs.live2d.com/4.2/cubism-editor-tutorials/expression/)
- **游戏团队分别处理体积和明暗。** Cygames 的面部动画团队在闭嘴建模时就为牙齿和舌头预留空间，并描述脸颊等部位如何联动。Arc System Works 在《Guilty Gear Xrd》中手调面部顶点法线，避免分段着色放大细小的法线差异。[Cygames 团队访谈](https://magazine.cygames.co.jp/ja/archives/1294729290) · [GDC 2015 演讲，第 18–21 页](https://media.gdcvault.com/gdc2015/presentations/Motomura_Junya_GuiltyGearXrd.pdf#page=21)

## Luma 预览建议

以下是针对模拟输入的设计与验收建议，尚未在实拍面捕上验证。左右均按[拍摄主体自身方向](../subject-pose.md)标记。

### 眼睛

1. 每眼分别制作全开、半闭、自然闭合三个形态。半闭时单独调整上睑向前绕过眼球的深度，保留内外眼角和眼线厚度。按开度在相邻形态间插值。可参考 [Maya 中间目标](https://help.autodesk.com/cloudhelp/2025/ENU/Maya-CharacterAnimation/files/GUID-FF40A342-2F43-42C5-A8C9-8C5E3D91B565.htm)。
2. 开度决定眼缝，眯眼主要抬下睑并带起脸颊，笑眼把闭合线中段抬高。全闭时上下睑落到同一条三维曲线上。眉头和眉尾独立控制，单眼动作保留另一侧的输入。
3. 睫毛根部沿上睑取样，末端跟随局部切线转动。让眼睑通过深度测试遮挡眼球。若虹膜或高光单独绘制，用同一眼缝投影裁剪眼白、虹膜和高光，全闭时停止绘制眼内层。半闭时保留虹膜原有比例。

### 嘴与下颌

1. 先沿面部弧面做闭唇线。每侧取上扬减下压，分别影响嘴角及邻近脸颊。嘴宽控制两端间距，圆唇使两端内收、唇中部前突。闭合时两条内唇缘始终贴合，包括单侧笑和噘嘴。
2. 张口时以下颌旋转带动下巴和下唇，口缝从中部展开，到两端收为零。上牙随上颌，下牙随下颌，舌面位于下牙后方。沿内唇缘向后延伸出暗色口腔，由唇缘遮挡牙舌。没有舌部输入时只表现静息舌位。
3. 优先修正「张口 × 单侧笑」的嘴角折痕和「张口 × 圆唇」的侧面厚度。把组合姿势雕好后只保存它与基础混合结果的顶点差。以两个归一化权重之积驱动这份差值，任一输入为零就不会改变单项造型。参考 [Maya 组合目标](https://help.autodesk.com/view/MAYAUL/2026/ENU/?guid=GUID-7B04F045-71F2-491D-8C2A-18B3DB1AA1F4)。

### 验收顺序

| 操作 | 通过条件 |
| --- | --- |
| 固定一眼，另一眼在全开、半开、微开、全闭之间往返，分别叠加眯眼与笑眼 | 眼缝连续收窄，睫毛贴合，闭眼无眼白、虹膜或亮点，另一眼不动 |
| 闭嘴单侧笑，逐步张大，再从宽口过渡到圆唇并合拢 | 嘴角不翻折，口腔不漏到脸外，合拢时牙舌完全不可见 |
| 固定上述中间形，连续从正面转向左右 45° 和近侧面，分别查看无光照与卡通着色 | 远侧眼、嘴角能自然被遮挡，侧面唇有厚度。仅着色版出现跳动黑斑时，检查变形后的法线与明暗阈值 |
| 最后恢复 GNM 模拟输入，逐通道对照中性和极值 | 若直接驱动能闭合而映射后留缝，修正该通道范围。若直接驱动已穿模，先修几何或遮挡 |
