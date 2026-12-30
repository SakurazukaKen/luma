# 白模影棚里，手能原地翻掌，也能贴着下巴翻掌吗？

工单 [三维摆姿工具怎样区分末梢移动、局部扭转和固定接触？](https://github.com/SakurazukaKen/luma/issues/323) 覆盖 Mac 双画布和简单模式。以托腮为例，拖手决定腕部去哪里，翻掌决定掌心朝哪里，贴住下巴则要求手和脸上的两处表面继续相接。**只要掌面接触点偏离旋转轴，原地翻掌就会让这个点移位。** 评审时要先说清哪些点允许动。

## 其他工具如何表达这几件事

| 操作 | 官方示例和适用边界 |
| --- | --- |
| 拖动与扭转 | Clip Studio Paint 的绘画人偶可直接拖动，其他部位可能跟随。点选部位后，局部红环调扭转，绿蓝环调弯曲，并标出可动范围。另一个姿势控制器用圆点、箭头和环区分移动与转动，但会忽略关节锁定。[绘画人偶摆姿手册](https://help.clip-studio.com/en-us/manual_en/660_3d/Posing_3D_drawing_figures.htm) |
| 轴与数值 | Maya 的外环绕当前视线轴转，换机位会换轴。物体局部轴随物体朝向变化，拖单环可能改变多个旋转分量。精调可输入各轴数值，并区分绝对值和相对增量。[旋转环](https://help.autodesk.com/cloudhelp/2022/ENU/Maya-Basics/files/GUID-169906C5-CBC4-45CD-8DFB-F716D51D6168.htm)、[轴向设置](https://help.autodesk.com/cloudhelp/2024/ENU/Maya-Basics/files/GUID-C2D0F80C-812B-465D-A634-DB6ECFABFCB3.htm)、[精确输入](https://help.autodesk.com/view/MAYAUL/2027/ENU/?guid=GUID-EB585085-9C14-444F-8ACD-ECB087286FDF) |
| 固定与旋转中心 | Maya HumanIK 可单独锁位置或朝向，示例中腕部可移动但不扭转，双脚默认两项都锁。[HumanIK 固定](https://help.autodesk.com/cloudhelp/2022/ENU/Maya-CharacterAnimation/files/GUID-6EB8580A-0344-42F1-A722-4FDFD5BFA70C.htm) MotionBuilder 则演示了同一只脚分别绕脚踝、脚跟或趾根转动。[辅助旋转中心](https://help.autodesk.com/cloudhelp/2017/ENU/MotionBuilder/files/GUID-BAF2821C-D131-4A2A-902D-C56480C1C288.htm) |
| 固定与接触 | Cascadeur 将固定的控制点标红，仍允许直接挪动它们，拉伸异常时边线变色。另一套支点标记用于地面等接触，自动判定会看离地距离和帧间移动。[固定工具](https://cascadeur.com/help/tools/animation_tools/fixing_tools)、[支点判定](https://cascadeur.com/help/tools/physics_tools/autophysics/fulcrum_points) 这套时序判据不能直接用于一张托腮照片。 |

## Luma 现状与风险

以下核对本机 Mac 版白模影棚构建 119 的说明和源码。除特别注明外，脚本路径相对 `deploy/luma2/studio/`。

- **小圆环的旋转轴取决于视角。** 两边都能拖手脚，⌥ 拖动调深度，⌥ 点按轮选重叠部位。简单模式选中后已有小圆环，按下时取该画布的视线轴。直接拖头以颈为支点，拖头部小环则转头关节。见 `README.md` 的「锁定机位后调整托腮动作」、`motion-input.js` 的 `studioMotionInput` 和 `motion-rig.js` 的 `drag`。
- **局部旋转已有基础。** 专业模式从同一姿势向两边投影三轴环，另有步长 0.1° 的局部角度输入。手部局部 Y 轴按中指根到腕部的方向构造，弯腕时可能偏离前臂长轴。因此「翻掌」还需明确是绕手掌还是前臂转。见 `joint-overlay.js` 的 `rings`、`professional.js` 的 `studioProfessional` 与 `local-axes.js` 的 `studioLocal`。
- **固定与托腮保存的内容不同。** 固定同时保存模型内的位置和朝向。手吸附下巴时记录腕部目标相对头部的偏移。旋转未固定的手会解除其接触，松开旋转环也不会重新吸附。见 `support.js` 的 `pin`、`attach`、`solve` 和 `support-controls.js` 的 `motion.reconcile`、`motion.adjust`、`motion.release`。这里讨论的是手调后的接触保持，体型映射后的接触修正仍依据原片网格，见 `docs/adr/0012-photo-skeleton-and-surface.md`。

## 双画布评审情境

以下是假设，尚未做上手测试。可在简单模式比较「拖中心移动，拖带动作名的弧线转向」与「选中后在部位旁横拖带名称的角度值」。前者可以指明旋转中心，后者可避开侧看时几乎压成线的弧。两种都保留左侧绕看和右侧锁定机位。

1. **交叠时翻掌。** 正面双手重叠，侧面能分清。用 ⌥ 轮选或人体图选人物左手，先移腕再翻掌。分别从两边对同一起点做相同角度的翻掌，检查两边选中同一只手、腕点是否滑动、掌向是否一致。再用弯腕姿势比较绕前臂和绕掌长轴的结果。
2. **托腮时转头。** 先翻掌再让人物向自己的左侧转头。比较「腕部跟随，尽量保持贴合」和「腕部原地转，提示接触解除」。侧面检查间隙或穿插，观察能否区分头部朝向与目光跟随。撤销一次时核对姿势和接触状态。
3. **固定脚时改脚尖朝向。** 先固定双脚移动骨盆，再尝试向外转一只脚。比较「先解锁再转」和「仅允许绕脚跟转」。观察操作前能否预测哪个点不动，转后检查脚跟、另一只脚和地网。若只绕脚踝转，另记脚跟是否滑动。

官方手册能说明控件的行为，无法证明初次使用者会发现哪种手柄，也无法判断哪个旋转中心最符合摄影师预期。评审可记录第一次误拖的部位、能否自行恢复接触，以及是否需要切换专业模式。
