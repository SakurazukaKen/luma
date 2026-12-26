# 单张照片中的视线怎样随白模保留

[单张照片怎样估计人物原本的视线，并在转动白模后保留方向？](https://github.com/SakurazukaKen/luma/issues/164) 的建议是**在原片头部坐标里逐眼记录方向**。例如人物向画面左转头、向右回看，关掉「目光跟随」后，绕到侧面仍应看见这次回看。单图只能估计眼球朝向，光轴与视轴有个体差异，无法据此确认注视对象。[Lindén 等，ICCVW 2019](https://openaccess.thecvf.com/content_ICCVW_2019/papers/GAZE/Linden_Learning_to_Personalize_in_Appearance-Based_Gaze_Tracking_ICCVW_2019_paper.pdf)

## 哪些信号可用

- **优先对比 GMR 单图直出和单图拟合**。GMR v4 以单人脸裁片输入，原始输出含四个关节的旋转矩阵，Python 解码为 `[B,4,3]` 轴角。按 `joint_names` 找 `left_eye`、`right_eye`，与颈、头分开。单图拟合用 GLR 二维点等约束继续优化旋转，关闭时序项。分别读取初值和最终值，不能把两者当成独立观测。GLR 的不确定度针对点位，GMR 公布的网格误差也不能换算成视线角精度。[GMR 模型卡](https://huggingface.co/google/gmr-v4) · [GLR 模型卡](https://huggingface.co/google/glr-v4) · [拟合流程](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/prediction/README.md#L233-L269) · [单图参数](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/prediction/fitter/scenarios/presets.py#L34-L54)
- **OpenXR 表情不能单独还原眼神**。只输入表情时 LiteRT 映射器把 `eyes_look_*` 置零，零值不能证明正视。同时传入两眼轴角（弧度）才会补方向权重。转换器按眼睛闭合程度衰减、限幅，下看时还会改写 `eyes_closed_*`。建议直接用眼关节驱动方向，另存未经该转换的闭眼和表情量，避免二次驱动。[转换接口](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/shape/conversion/openxr/openxr_conversion.py#L173-L218) · [转换公式](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/shape/conversion/openxr/pca_to_openxr/eye_look_converter.py#L162-L231)
- **本地对照**。Intel [gaze-estimation-adas-0002](https://github.com/openvinotoolkit/open_model_zoo/blob/master/models/intel/gaze-estimation-adas-0002/README.md) 输入双眼裁片和头部三角度，输出一条未归一化方向，正 Z 从双眼中点指向镜头。适合比较共同方向，无法验证左右眼差异。[MediaPipe Iris](https://chuoling.github.io/mediapipe/solutions/iris.html) 提供虹膜等点位。[Luma 的 Vision 逻辑](../../Sources/SubjectPose.swift#L330-L382) 只在近正脸、睁眼且双瞳偏移一致时给出水平分档，[单图测试](../../Tests/Luma2/PhotoPose/Surface.swift#L331-L333) 明确不追加这项推断。二者仅适合核对投影。

**部署边界**。[GMR、GLR](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/prediction/README.md#L66-L74) 可从本地目录加载，GMR 约 1.9 GB。仅在已有授权的照片分析阶段评测，切换跟随不触发下载或推理。上述 Google 模型卡及 [GNM v4](https://huggingface.co/google/gnm-v4)、[Intel 权重清单](https://github.com/openvinotoolkit/open_model_zoo/blob/master/models/intel/gaze-estimation-adas-0002/model.yml#L53)和[维护者答复](https://github.com/openvinotoolkit/open_model_zoo/issues/4060)均指向 Apache 2.0。可商用和再分发，随附许可、标明改动、保留适用声明及 NOTICE 归属，另核对依赖和 [Intel 使用条件](https://github.com/openvinotoolkit/open_model_zoo#readme)。[许可第 2、4 条](https://www.apache.org/licenses/LICENSE-2.0)

## 怎样避免方向翻转或转头两次

1. 用同一画面版本的正向帧，唯一匹配所选人物。按人物自身标左右，未镜像正脸的人物左眼在画面右侧。裁片旋转和镜像只还原一次，带内参时换算至裁片。仅镜像显示就只翻最终画面。若镜像动作本身，则左右眼互换并反转头部局部横向分量，连同单眼表情一起交换。[画面和左右约定](../subject-pose.md) · [GMR 裁片内参](https://huggingface.co/google/gmr-v4#quickstart)
2. [SAM 网格](../../Semantic/MHR.md#投影与验证)是右、下、远。[渲染器](../../deploy/web/pose-model.js#L1590-L1632)已变换为 `(X,-Y,-Z)`，以耳线、头顶和鼻向构造原始头部正交基 `H₀`，列向量分别为横、上、前。对 GNM，按[关节层级及旋转坐标约定](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/shape/gnm_xnp.py#L970-L1038)求眼球相对头的旋转，作用于中性眼前向，再对齐两套头部局部轴。已有局部方向就不再扣头姿，也不把 GNM 颈头旋转叠到 SAM 上。
3. 对相机相关的输出，先按模型定义把方向换到原片渲染坐标，离轴人物要用实际眼到镜头的轴。记单位方向为 `g`，保存 `d = H₀ᵀ g`。用原片重投影检查正负号和头姿一致性。关闭时按当前头部基 `H d` 绘制，观察相机只参与投影。未知时保持中性前向，保留未知标记。
4. 开启时从原始姿势重新计算，只覆盖头和视线。转头后按每眼到虚拟相机的方向求剩余眼转角，正交时用朝向观察者的平行方向。保留眨眼、嘴形等表情，表情预设排除视线。关闭立即恢复原始头姿和各眼基准，不累计上帧偏移。[在同一套 SAM 网格上开关目光跟随](https://github.com/SakurazukaKen/luma/issues/146)

## 单图验证方案

- **可见性**。逐眼检查原图有效像素、眼睑开度、虹膜可见性和重投影。闭眼保留闭合，遮挡、反光或过小时该眼未知，另一眼可独立保留，禁止复制或强行平均。头偏斜时用完整头部基消除倾斜，头姿冲突或人物歧义时两眼均未知。用[已有合成例](../../Tests/PoseVision/Direction.swift)扩展单眼差异与不可用情况测试。
- **大眼造型**。依 [Maid、Lady、Girl 的眼部结构](../../deploy/web/pose-model.js#L1677-L1679)分别标定中性虹膜中心和内外、上下行程。将头部局部角度平滑映射为眼裂宽高的比例，沿眼面移动虹膜与高光，让眼睑自然遮盖。逐款从正面、斜侧检查不穿帮、不越界，闭眼不能被跟随撑开。
- **分开验收估计与渲染**。用有授权、头姿和目标方向已知的独立单张照片，交叉拍摄头不动眼动、头转眼回看、单眼闭合、镜像、反光、侧脸和降采样。按人物隔离调参与测试，分别报告各方案的方向角误差、左右反向率、覆盖率及不可见时误报率。另用合成不对称双眼检查左右互换、镜像两次复原、关闭时绕拍局部方向不变、开关往返同机位画面复原及切人不串用。本文只核对资料与源码，未实测模型。
