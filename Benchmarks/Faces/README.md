# SCRFD-10GF 与 LVFace-B 跨妆真人盲测（#29）

在 Mac 上独立运行。仅处理 [#27 隔离清单](../README.md)中已获准本地 AI 分析且未被排除的 JPEG 副本。运行期间清单、副本和模型须来自可信来源、保持不变。输出目录包含私人路径、面部特征和标注，仅限授权设备，禁止提交或上传。

## 准备模型

[InsightFace 模型说明](https://github.com/deepinsight/insightface/blob/c183a873e3c9e049d384ecb4c819da0da9b3084b/model_zoo/README.md)和 [LVFace 模型许可](https://github.com/bytedance/LVFace/blob/80bd20c8bb78e56eb708941180d800a27c396a6b/README.md#license)均将公开权重限于非商业研究。其他用途须另行取得授权。LVFace 代码的 MIT 许可不改变权重限制。照片授权与模型授权需分别核对。权重不随任何安装包分发，脚本不会下载或上传模型。

在本机可信环境的 `model/` 目录放置下列四份普通文件，保留原始字节。[共享检测器](detector.py)会逐项核对 SHA-256，拒绝缺件、替换或符号链接。

| 本地文件名 | 来源 |
| --- | --- |
| `det_10g.onnx` | [InsightFace v0.7 的 buffalo_l.zip](https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_l.zip) 中的 SCRFD-10GF。压缩包 SHA-256 为 `80ffe37d8a5940d59a7384c201a2a38d4741f2f3c51eef46ebb28218a7b0ca2f`，仅使用其中的检测器 |
| `LVFace-B_Glint360K.onnx` | [ByteDance Research LVFace 固定版本 b12702ab](https://huggingface.co/bytedance-research/LVFace/resolve/b12702ab1f5c721748e054a66dc90e1edd1f0724/LVFace-B_Glint360K/LVFace-B_Glint360K.onnx) |
| `SCRFD-README.md` | [InsightFace Model Zoo 原文](https://raw.githubusercontent.com/deepinsight/insightface/c183a873e3c9e049d384ecb4c819da0da9b3084b/model_zoo/README.md) |
| `LVFace-README.md` | [LVFace 原文](https://raw.githubusercontent.com/bytedance/LVFace/80bd20c8bb78e56eb708941180d800a27c396a6b/README.md) |

Mac 默认根目录为 `~/Library/Application Support/LumaModels/face-v2/mac`，使用 `.venv/bin/python`。Python 3.11、NumPy 1.26.4、OpenCV headless 4.11.0.86、ONNX Runtime 1.22.1、Pillow 13.0.0。仅当需要新建 Mac 环境时，在可信准备机运行以下命令。已有环境请保留。

```sh
umask 077
work="$HOME/Library/Application Support/LumaModels/face-v2/mac"
test ! -e "$work/.venv" && mkdir -p "$work/model" &&
  uv venv --python 3.11 "$work/.venv" &&
  uv pip install --python "$work/.venv/bin/python" --only-binary :all: \
    numpy==1.26.4 opencv-python-headless==4.11.0.86 onnxruntime==1.22.1 pillow==13.0.0
```

Windows 节点在 `D:\Luma2Node\face-v2\model` 使用同四份文件，可复用 `pose-mhr25\.venv\Scripts\python.exe`。目标环境为 Python 3.10.7、NumPy 1.26.4、OpenCV headless 4.11.0.86、ONNX Runtime GPU 1.22.0 及其 CUDA/cuDNN 依赖、Pillow 12.2.0。运行时保留 `Semantic/rtmpose.py` 的 CUDA 初始化。无需额外安装 InsightFace、PyTorch 或 scikit-image。

## 离线提取和盲评

在仓库根目录运行。下方 `root` 指向已授权的隔离清单和副本。每次使用新的输出目录。可只运行第一条 `offline_faces` 单元测试以验证运行环境，测试仅使用合成图。

```sh
umask 077
work="$HOME/Library/Application Support/LumaModels/face-v2/mac"
root="$HOME/Library/Application Support/LumaAcceptance"
export OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1 LUMA_FACE_MODELS="$work/model"
offline_faces() {
  nice -n 16 sandbox-exec -p '(version 1)(allow default)(deny network*)' "$work/.venv/bin/python" -IB "$@"
}
offline_faces -m unittest discover -s Benchmarks/Faces -v
run="$root/faces-v2-run"
offline_faces Benchmarks/Faces/faces.py prepare "$root/manifest.json" "$LUMA_FACE_MODELS" "$run"
```

- 只接收 `owner-local-only` 和 `synthetic-v1`，拒绝符号链接。检查调参集与盲测集的场次、连拍、近重复及文件摘要隔离。读取后先核对 SHA-256。按共享任务的 Pillow 流程校正 EXIF 方向，长边最多 2560 像素，按 ICC 转为 sRGB。
- 使用 ONNX Runtime CPU，两个模型各自试算。OpenCV 单线程、关闭 OpenCL。trial.json 记录后端、依赖、耗时、场次、无框和多框组数、特征文件大小、进程峰值 RSS 和逐组失败原因。无框不等于漏检。
- 只向评审提供授权副本及 review.json。文件隐藏特征、候选、相似度和分集。用相对路径找到照片，按方向校正后的图像左上角归一化 x、y、宽、高核对 box。保留每个框及顺序，逐个填写 label。人工逐个补入 missed 数组，格式与 label 相同，包含未检测到的遮挡、背身等拍摄主体。无框照片也需复查。人工确认后把该组 reviewed 设为 true。另存为 filled.json。
- 拍摄主体示例为 `{"kind":"subject","person":"P01","makeup":"M2","costume":"C1","clear":true}`。person 是跨场次匿名真人 ID，makeup 区分该真人不同妆造，costume 为跨真人可比较的服装版本。clear 仅在清晰正脸时填 true。按实际情况附加 occluded、cropped、back 布尔值，缺省为 false。其他框按 `{"kind":"poster"}` 标记，另支持 bystander（路人）、mirror（镜像）和 false（误检）。无法判定保留 null，不能猜测或视作负例。
- 由样本负责人另行核对整场、连拍和近重复分集，确认后设顶层 splitVerified 为 true。人工标注不写回图库。评分前核对清单、协议和特征文件摘要，评分后核对评审文件摘要和内存中的逐组标注。manualOverwrites 只统计本次评分对评审记录的改动，未测生产客户端。

```sh
offline_faces Benchmarks/Faces/faces.py report "$run" "$run/filled.json" > "$run/graded.json"
```

## 冻结与判定

protocol.json 在提取前冻结。候选余弦至少 0.55，领先另一人至少 0.08。同框重复指向同一模特时全部拒答。这两项仅为实验预设，`calibrated` 为 `false`，没有在新版上校准。

每个真人按调参清单顺序只选首个有清晰正脸的妆造作参考，取该妆造多张参考图中的最高余弦。盲测查询不使用其人工标签，评分时再对照。按候选 ID 聚类，不做传递合并或回填。

| 指标 | 分子 | 分母 | 目标 |
| --- | --- | --- | --- |
| precision | 指向正确模特 | 清晰正脸拍摄主体的高置信候选 | ≥99% |
| crossMakeupRecall | 指向正确模特 | 参考库已有此人且妆造不同的盲测拍摄主体，含漏检和拒答 | ≥80% |
| clusterError | 指错模特或误收路人、镜像、海报、误检 | 所有高置信候选成员 | ≤1% |

各项按出镜位置计数。counts、coverage、unknown 为分子与分母，rate 为指标比值。sessions 统计相应切片场次，effectiveSessions 仅统计进入指标分母的场次。missed 为人工补标的漏检，refused 为检出后无候选，unknown 包含两者。slices 单列难例，其中 sameCostumeOtherPerson 要求参考库有异人同服，group 要求至少两个拍摄主体。failures 用路径和从零开始的序号定位，漏检序号接在框列表后。

通过退出码为 0。未填完、未复核分集、提取失败、分母为零、缺少必要切片、任一门槛不达标、覆盖人工记录、合成或不足 1 万组均不放行，报告 passed 为 false 并退出 1。清单或快照无效时直接报错。可用未填的 review.json 测试阻断。未填完时 metrics 为空。首轮 1,000 组只验证可运行性。

## 版本边界与使用方式

当前共享标识为 `face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2`。旧特征和既往试跑数据不再用于本版本。请重新提取，独立盲评。尚无本版本的真实跨妆准确率、召回率或错聚率。候选仅供人工核对，不作身份确认。

1. `verify(models)` 可单独核对四份文件。`load(models, backend='cpu')` 内置相同核验和两次独立试算。Mac 的 `'mac'` 与 `'cpu'` 使用 ORT CPU，Windows 的 `'cuda'` 要求两个会话均以 CUDA 为首选执行提供器，禁止运行时回退。
2. `detect_normalized(image, detector, encoder)` 接收正向 sRGB 的连续 BGR24 像素。等比例缩放到 960 × 960 画布左上，右侧或下部补黑。SCRFD 输入 RGB，按 `(x - 127.5) / 128` 归一化。步长 8、16、32，每处两个锚点。检测分门槛 0.50，跨层非极大值抑制 IoU 门槛 0.40。每张最多 64 个候选。
3. 根据双眼、鼻尖和两侧嘴角拟合五点相似变换，从正向原画面采样 112 × 112。LVFace-B 输入是 RGB CHW float32，按 `(x / 255 - 0.5) / 0.5` 归一化。输出为 512 维 L2 单位向量。
4. 应用返回归一化的左右上下角坐标 `[x0,y0,x1,y1]`，双眼、检测分和向量。任一眼落在画面外则两点一起省略。未检出返回空列表。评测工具的 `detect` 保留 `[x,y,width,height]` 框格式。
