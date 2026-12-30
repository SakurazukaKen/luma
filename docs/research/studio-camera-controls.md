# 白模影棚的镜头角度与地面校正

[三维摄影工具怎样区分绕拍、原地转向、画面横滚与地平校正？](https://github.com/SakurazukaKen/luma/issues/324)

**看手是否还挡住脸，比看角度读数更容易分辨操作。** 同样转 10°，绕拍能移开视线上的遮挡，原地转向会让手和脸一起移向画框另一侧。评审「镜头」页的水平、俯仰、横滚三条滑杆时，可先比较相机位置、参照点在画面中的位置和遮挡关系。

## 创作工具怎样区分操作

| 问题 | 官方资料能确认的行为 |
| --- | --- |
| 绕着谁转？ | 在 SketchUp Viewer 中拖动，选 Orbit 会让相机绕模型移动，选 Look Around 会固定机位、改变注视点。[导航工具](https://help.sketchup.com/en/sketchup-viewer/viewing-your-models) CLIP STUDIO PAINT 分列相机位置、注视点位置和横滚。调整注视点或横滚时都保持机位，横滚单独调整画面倾斜。[相机参数第 9–11 项](https://help.clip-studio.com/en-us/manual_en/810_subtools/C.htm) |
| 哪个视角出图？ | After Effects 的 Orbit 可绕兴趣点移动相机，也能调整自定义工作视图。后者不改图层属性，最终输出采用活动相机。[相机与工作视图](https://helpx.adobe.com/after-effects/desktop/work-with-layers/camera-layer/cameras-lights-points-interest.html) |
| 0° 相对什么？ | Cinemachine 的水平和俯仰可参照世界、父对象或目标的坐标轴，自动回中的值另设。横滚 Dutch 绕相机 Z 轴，以度计。[Pan Tilt](https://docs.unity3d.com/Packages/com.unity.cinemachine@3.1/manual/CinemachinePanTilt.html)、[Dutch](https://docs.unity3d.com/Packages/com.unity.cinemachine@3.1/manual/CinemachineCamera.html) Google Earth 的 KML 相机以北为航向零点，俯视正下方为倾角 0°，平视为 90°。[KML 相机示例](https://developers.google.com/kml/documentation/cameras) |
| 手势和读数怎样联动？ | Google Earth Studio 可按住 ⌥ 拖动绕视窗中心旋转。属性值随视图更新，输入数值回车会更新画面并写入关键帧。[视窗操作](https://earth.google.com/studio/docs/the-basics/interface/)、[数值输入](https://earth.google.com/studio/docs/making-animations/keyframes/) 启用相机目标并将影响设为 100% 会使目标居中。[相机目标](https://earth.google.com/studio/docs/advanced-features/camera-target/) |

以上资料未说明这些工具在偏心构图下是否能绕任意参照点保持其原有像素位置，也无法确认各自手势与滑杆的撤销粒度。KML 的零点只适用于该格式。

## Luma 现有行为

以下依据本机 Mac 白模影棚源码，文件名均相对 `deploy/luma2/studio/`。

- **双画布。** 左侧拖空白只绕看，拖相机标记会平移拍摄相机。右侧普通拖动以 `ref` 为中心绕拍。双指旋转在左侧沿校正后的地面绕看，在右侧只改拍摄相机的 `roll`。白模和深度共用右侧拍摄快照。见 `scene.js`、`gestures.js`、`output.js`。
- **零点。** `camera.js` 的 `source` 将原片机位的三个角初始化为零。方向预设另按双肩朝向和校正地面计算。人物斜站或原片倾斜时，原片零点、人物正面、地面水平可能各不相同。见 `composition.js` 的 `shoulders` 与 `camera.js` 的 `direction`。
- **地面。** 调地面俯仰或横滚会按当前体表重新定高，更新地网、机高估计和左侧观察水平，保留右侧人物投影。实拍「保存校正」包含地面，机位和镜头另随场景记录。见 `ground-controls.js`、`ground.js`、`observer.js` 及根目录 `README.md` 的「Mac 版白模影棚」。

## 偏心构图复核

用 Node 直接调用本机 `camera.js` 的 `projection(camera,1200,800).project(point)`。初始相机位于原点，三个角度均为零，50 mm，画幅 3:2。远点 `ref = [-0.36,0,-3]` 和近点 `[-0.24,0,-2]`（米）模拟脸与挡在前面的手，起初都在左侧三分线 (400, 400)。每行独立从初态开始，角度换算为弧度，像素从左上角起算并取整。

| 操作 | 光心 | 远点 | 近点 |
| --- | --- | --- | --- |
| 水平绕拍 +10°，调用 `orbit` | 移动 | (400, 400) | (253, 400) |
| 俯仰绕拍 +10°，调用 `orbit` | 移动 | (400, 400) | (402, 544) |
| 原地转向，仅改 `yaw` +10° | 不动 | (692, 400) | (692, 400) |
| 按右侧手势的逻辑仅改 `roll` +30° | 不动 | (427, 300) | (427, 300) |
| 对照组，给 `orbit` 传入横滚 +30° | 移动 | (400, 400) | (387, 450) |

**评审情境。** 让手挡住偏左的脸，先拖右侧画布，再用水平或俯仰滑杆微调。使用者想看清被挡住的脸，还是想保留遮挡、只换留白位置？两种意图对应上表不同操作。再交替用手势和滑杆调横滚，观察读数能否接续、机位是否移动。最后调「地面」横滚，比较右侧人物轮廓与地网，再锁定机位绕看左侧并核对白模、深度出图。上述数值只验证投影模型，滑杆的零点、正方向和操作方式仍待评审。
