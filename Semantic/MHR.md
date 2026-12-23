# SAM 3D Body 单人网格

每次只为一位选中的 v4 人物解码网格。普通 v4 不加载 MHR 资产，结果和识别版本保持不变。网格是单张照片的模型估计，背面、遮挡和画面外的体态均无观测保证。它不增加任何可见关节或置信度。

## 本地文件与依赖

在现有 v4 模型目录下增加 `mhr/`，放入 MHR v1.2.2 的以下三个原始文件。加载前校验文件大小、SHA-256 和文件类型，拒绝符号链接和目录联接。此入口不下载资源。

| 文件 | 字节数 | SHA-256 |
| --- | ---: | --- |
| LICENSE.txt | 11358 | `cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30` |
| rig.npz | 4517218 | `58edb549bda280c0f42a991b5d7f623cf5193c95afc524b252bf0c546de276b7` |
| lod1.npz | 692136722 | `c49cbd7cb05938c9c650b8f52a267769b23eb3a901c4eba272a66336eedebef4` |

沿用 v4 的 `rtmpose.py`、`sam_body.py` 和 Mac 的 `pose_metal.py`，增加 `sam_surface.py`。解码使用 NumPy 和 `onnx==1.18.0`，Mac v4 已有 ONNX，Windows GPU 环境需额外安装 ONNX 并保留原有 onnxruntime-gpu。ONNX 所需依赖为 numpy>=1.22、protobuf>=4.25.1 和 typing_extensions>=4.7.1。无需 PyTorch。推理仍在已有后端执行，网格形变与蒙皮使用 CPU。

## 调用

### Mac 单图

Luma 2.5.0（39）手动「照片转白模」首次执行 `python -IB Semantic/rtmpose.py --model DIR --metal --sam3d --photo-session`。识别和本次选人共用进程，按以下顺序读写管道。

1. 写入 4 字节大端无符号长度和对应长度的单帧 PNG，至多 32 MiB，长边至多 2560 像素。输入须是核验过的正向分析帧。
2. 读取一行 v4 识别结果。没有可用引导时进程退出。否则从识别结束起，最多用 90 秒等待选择，切人不延长时限。等待期间只在内存保留匹配与解码所需的小量数据。单人直接使用其引导，多人先由用户选择。每次都优先读取所选人物的有效缓存。
3. 单人或最后一位未生成的人物仍发送一行 UTF-8 `{"guide": ...}`，随后关闭输入。进程只为唯一匹配的人物加载 MHR 并解码，返回一行网格 JSON 后退出。
4. 若同一窗口还有其他可选人物尚未生成网格，发送 `{"guide": ..., "more": "一次性大写 UUID"}` 并保留输入管道。进程返回一行 `{"more": "同一 UUID", "surface": ...}`。核对响应标识后，仍按单人网格格式校验。再次选人复用本图的推理结果。每人解码后释放其张量，保留原有引导参与后续唯一匹配。标识和中间张量不写入缓存。

每条选择消息含末尾 LF 在内至多 8192 字节。引导不匹配、重复解码、重用标识或结果校验失败时终止会话。关闭、停止或撤权也会释放进程。

若首次进程已结束且所选人物无有效网格，使用独立的 `--surface` 代替 `--photo-session`。此时先写入上述引导行，紧跟同一正向分析帧的 PNG，无长度前缀。标准输出为一行网格 JSON，失败返回 `null`。

从已核验的当前画面读取 EXIF 的 35 mm 等效焦距。有效时，两种调用都用 `--focal35 MM`。仅传有限数值（1 到 65535 mm），不传原始 EXIF。配对照片只用实际分析的那一份。分析 RAW 内嵌预览时，优先照相机写入 RAW 的等效值，缺失时检查刚解码的内嵌 JPEG。缺失、无效或为零时省略参数，保留旧投影。实际镜头焦距不能直接当作等效值。

Mac 应用在生成成功并复核授权后，将识别结果和所选人物的网格写入独立的[本机白模缓存](../deploy/RTMPOSE.md#本机白模缓存)。重开仍读取原片。副本、原片内容、画面版本、等效焦距、模型及网格版本均匹配且人物引导唯一时，可直接读取已核验的网格，无需启动模型进程。像素摘要相同也要单独核对焦距。焦距随对照传给渲染器，不写入共享任务、网格或已有 v4 结果。手调透视不改变识别值。

### Windows 节点

Windows 节点在同一 GPU 会话内调用以下入口。传入 Path 类型的模型目录及与首次识别相同的正向 RGB PIL 图像。

```python
infer = rtmpose.load(directory, cuda=True, sam=True, surface=True)
pose = infer(image)
# 由上层完成本次选择与授权，传递原样的 13 条射线。
surface = infer(image, guide=selected_guide)
```

省略 guide 时仅返回普通 v4。显式传入空值、过期或不唯一的选择时返回 None。调用方负责验证授权、帧摘要、来源版本和当前选择，返回时再核对一次。切图、切人、关闭、撤销或失败都应丢弃请求与结果，禁止持久化、日志记录或导出。常驻模型只复用静态参数和拓扑，不缓存上次网格。不要开启推理跟踪。

选择依据是当前检测与投影的双向唯一配对，且 13 条射线的 39 个值均须在绝对误差 1e-5 内吻合。检测顺序不代表身份。索引与人物错配、歧义和不一致都会拒绝。仅为匹配的一个人解码。跨后端或不同图像解码造成射线变化时也可能拒绝。

## 投影与验证

沿用固定摘要的 SAM 权重，取末次细化的体型、骨骼状态、姿态修正与 468 个稀疏采样点。只在内存声明额外的图输出。用 MHR 逆绑定、骨骼缩放和蒙皮重建 LOD1，随后核对稀疏点与投影的一致性。这些检查衡量解码一致性，不能代替人工真值。

返回对象仅含 `format`、`width`、`height`、`vertices`、`faces`。格式为 `mhr-lod1-v1`，两边各为 1 到 2560 的整数。两个数组均以带标准填充的 Base64 表示。

- 18439 个 XYZ 顶点为小端 Float32，X 向右、Y 向下、Z 向远。三个分量同除以正深度中位数。Z 在 (0, 16]，X、Y 绝对值不超过 16。
- 36874 个三角面为小端 UInt16 三元组，从 0 编号。原始字节 SHA-256 为 `f2ac1f031a34dc4fd475b5d735904a65c2cd1b76a37c77ff2c44cb77597a5c36`。
- 默认 `f = hypot(width, height)`。Mac 单图带等效值时取 `f = hypot(width, height) * focal35 / hypot(36, 24)`。使用完整正向分析帧尺寸，人物框和屏幕裁切均不改变镜头。像素坐标为 `(width/2 + f*X/Z, height/2 + f*Y/Z)`。

在工程根目录运行 `python -IB Tests/PoseVision/test_surface.py`。设置 `LUMA_MHR_TEST_MODEL` 指向含上述文件的隔离 v4 模型目录，额外验证资产、ONNX 图与数值一致性。这些测试无需照片或网络。

焦距回归可分别运行 `bash Tests/PoseVision/check_focal35.sh`、`python -IB Tests/PoseVision/test_focal35.py` 和 `bash Tests/Luma2/PhotoPose/test.sh`。三项使用合成的空白帧或测试张量，分别检查元数据、模型内参和 Mac 单图识别到网格的传递。

Mac 单图进程和管道分别由 `python -IB Tests/PoseVision/test_photo_session.py` 和 `bash Tests/PoseVision/check_photo_session.sh` 验证。运行 `bash Tests/Luma2/SAMPhotoCache/test.sh` 验证本机缓存的逐人复用、失效和清理。
