# [Google GNM Head 与轻量方案能从单张照片提取哪些可迁移的表情信号？](https://github.com/SakurazukaKen/luma/issues/160)

**建议先测 MediaPipe Face Landmarker，用 GNM v4.0 做同图对照。** 两条路线都可逐人估计闭眼、眉部动作、嘴角和下颌。MediaPipe 自带检测器，模型包约 3.76 MB。GNM 可进一步拟合三维头部，但仅回归模型就约 1.87 GB。选型看同一白模上可见动作的还原效果。以下为发布物与源码核对，未下载权重或跑推理。

## 已发布的能力

- **MediaPipe** 的 [Face Landmarker](https://developers.google.com/edge/mediapipe/solutions/vision/face_landmarker) 支持 `IMAGE` 单图。用正向 RGB 画面，设定人数上限（默认 1）并开启 `output_face_blendshapes`。每张脸返回 478 个归一化三维点，可选 52 个 0–1 系数和 4×4 变换矩阵。[模型包 float16/1](https://huggingface.co/litert-community/MediaPipe-FaceLandmarker) 含短距人脸检测、Face Mesh V2 和 Blendshape V2 等资源，3,758,596 字节，Apache-2.0。表情模型从中取 146 个二维点。[模型卡第 1–2 页](https://storage.googleapis.com/mediapipe-assets/Model%20Card%20Blendshape%20V2.pdf)说明它面向手机自拍，脸转离镜头超过 80°、可见不足半张脸或远处小脸不适用，弱光、模糊和脸部重叠也会影响结果。这些条件不能直接当作 Luma 的验收阈值。
- **GNM Head v4.0** 的 [Shape](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/shape/README_HEAD.md) 用参数生成网格，语义采样器按标签生成表情。识图由 [Prediction](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/prediction/README.md) 完成。给定单人脸框即可走下表前两步。没有可靠脸框时要另做定位，官方滑窗搜索较慢。表中各模型卡及 [Shape 权重许可](https://huggingface.co/google/gnm-v4)均列 Apache-2.0。

| GNM v4.0 发布物 | 单图输入与输出 | 权重大小 |
| --- | --- | --- |
| [GMR ViT-L](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/prediction/models/cards/gmr_head_v4_0.md) | 252×252 RGB 单脸，可加裁切坐标系内参。输出 253 维脸型、383 维表情主成分、颈头及双眼的四个旋转矩阵（封装转为轴角）和三维平移 | 约 1.87 GB |
| [OpenXR Mapper](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/shape/conversion/models/cards/v4/openxr_expression_mapper.md) | 接受 GMR 或拟合后的完整 383 维表情，输出 68 个 0–1 系数，含 63 个面部通道和 5 个舌部通道 | 2.58 MiB |
| 可选 [GLR](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/prediction/models/cards/glr_head_v4_0.md) 与单图拟合 | 448×448 RGB 单脸，输出 729 个二维点及逐点不确定性。可用来降低不可靠点的权重，结合 GMR、Head 与 JAX 迭代拟合。仅用 GLR 不能接 Mapper | 小版约 33 MB，大版约 1.59 GB，另计 [Head 53.8 MB](https://huggingface.co/google/gnm-v4/tree/main/v4_0) |

**眼睛有两条路径。** Mapper 本身把 8 个 `eyes_look_*` 固定为 0，不能据此判为平视。[转换器源码](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/shape/conversion/openxr/openxr_conversion.py)允许同时传入双眼关节轴角和配套元数据，由额外转换步骤填入视向并调整 `eyes_closed_*`。单传一眼会报错。[EyeWinkPostprocessor](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/gnm/shape/conversion/openxr/pca_to_openxr/postprocessing/animation_signal_postprocessor.py)可按单帧闭眼和眼睑收紧值强化闭合，无法提供被挡眼睛的额外观测。

## 建议怎样迁移

按[人物自身左右](https://developers.google.com/edge/mediapipe/solutions/vision/face_landmarker)和动作名适配，镜像输入须还原方向。下表左侧动作各自保留右侧对应项。按模型分别校准中性值和幅度，两种分值不直接互换。忽略 MediaPipe 的 `_neutral`，两边的视向均与白模表情分存。

| 白模动作 | [MediaPipe 通道](https://github.com/google-ai-edge/mediapipe/blob/master/mediapipe/tasks/cc/vision/face_landmarker/face_blendshapes_graph.cc) | [Android XR 对应语义](https://developer.android.com/reference/androidx/xr/arcore/FaceBlendShapeType) |
| --- | --- | --- |
| 左闭眼、左眯眼 | `eyeBlinkLeft`、`eyeSquintLeft` | `EYES_CLOSED_LEFT`、`LID_TIGHTENER_LEFT` |
| 左压眉、左眉梢上提 | `browDownLeft`、`browOuterUpLeft` | `BROW_LOWERER_LEFT`、`OUTER_BROW_RAISER_LEFT` |
| 左嘴角上拉、下压 | `mouthSmileLeft`、`mouthFrownLeft` | `LIP_CORNER_PULLER_LEFT`、`LIP_CORNER_DEPRESSOR_LEFT` |
| 下颌张开 | `jawOpen` | `JAW_DROP` |

- 动作强度和观测可靠性分开。双眼都可见、闭合程度明显不对称且眼睑间距支持时才推导单眼闭合。单帧无法区分有意眨眼与抓拍瞬间。嘴唇开合另查内唇间距，不能只凭下颌推断露齿。侧脸远眼、道具遮挡、模糊或证据冲突时按部位留未知，保留可见侧。避免把未知写成 0、镜像补齐或推断情绪。
- 沿用[现有选人和缓存范围](../architecture.md)。从获准的分析输入（RAW 配对用 JPG）取校正后的画面，按所选拍摄主体的头部区域留边裁切，回投脸框核对唯一匹配。多人重叠不能唯一归属时放弃迁移。按文件副本、画面版本、人物和模型及映射版本缓存动作与有效性，保留白模脸型，不传脸型系数或脸部裁图。

## 部署与选择试验

**工程推断。** Mac 本机可先用独立 Python 环境验证，Web／iPad 由 NAS 返回已有结果或交获准的 Mac／Windows 计算节点生成。新增表情能力需单独声明，现有 SAM 网格不包含上述结果。按本地工作树的 ADR 0006（此调研分支基线尚未收录），跨模型仅短时复用获准且核验的同一副本字节，各自解码、领取租约、提交结果。按[本机模型规则](../models.md)提前校验许可、版本、摘要和试算，离线从本地文件加载，禁用首次调用自动下载。节点仍需连接 NAS。

- [MediaPipe 1.5.0](https://pypi.org/project/mediapipe/1.5.0/#files) 有 macOS arm64 与 Windows x64 的 Python 包。GNM [源码包 3.0.0](https://github.com/google/GNM/blob/69a73d4e70c0daacdb2af9e71cc8e52260868781/pyproject.toml)要求 Python 3.12+，含 TensorFlow，`predict` 还引入 LiteRT、JAX 等。可另测仅用 [LiteRT](https://pypi.org/project/ai-edge-litert/2.5.0/#files) 跑 GMR 和 Mapper，须对齐官方裁切与输出解码。模型文件大小不含运行环境、内存或加载成本。目标机兼容性及加速效果均待实测。
- 同批授权照片按人物分开校准集和盲测集，覆盖不同脸宽、正侧脸、眼镜、刘海、左右单眼闭合、眯眼、双闭、微笑、张口及多人交叠。两人独立标注可见性、侧别与动作强弱。固定选人、白模和视角，盲比 MediaPipe、GMR＋Mapper、再加 GLR 与拟合三组。分别开关双眼旋转修正与闭眼强化，检查是否误把眯眼变成闭眼。
- 分组报告错人率、左右颠倒率、未知率、可见动作误差、遮挡误报、单眼闭合精确率与召回率、白模盲选偏好。两类节点分别测冷启动、每多一人的增量、峰值内存、端到端 P50／P95 与原片重读量。GMR 模型卡测重建误差，Mapper 测参数转换误差，均不能代替上述盲测。仅当同等覆盖率下关键动作和盲评有稳定改善，且延迟和内存可接受时，再考虑引入较重路线。
