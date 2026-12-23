# Mac 本机模型管理（实验）

在「图库 → 离线语义搜索」管理语义模型。其他模块从各自入口单独启用。以下是随应用核对的实现。未知版本、缺失依赖、许可未核准、模型摘要不匹配或试运行失败的实现均不可启用。本机模型无自定义代码或自动更新入口。所有模块都需要 Apple 芯片 Mac 和 macOS 14 或更新系统。

| 模块 | 输入、预处理和输出 | 权重、许可和依赖 |
| --- | --- | --- |
| 语义搜索、相似内容和角色候选 | 校正方向的 sRGB 画面（最长 2560 像素）或参考区域。每张最多 560 个视觉 token。有效 token 均值池化，输出 768 维单位向量 | [Google EmbeddingGemma 2 / f9972ac2](https://huggingface.co/google/embeddinggemma-2/tree/f9972ac22e696a105c482202646979e33e4b5a1e)，Apache-2.0。Python 3.11 和[独立依赖](../Semantic/requirements-gemma560.txt)，优先 MPS，也可用 CPU |
| 人脸候选 | 正向 sRGB 画面长边最多 2560 像素。在 960 × 960 画布检测，按五点对齐至 112 × 112，输出框、双眼估计、检测分和 512 维单位向量 | [SCRFD-10GF 与 LVFace-B Glint360K](../Benchmarks/Faces/README.md#准备模型)。两款公开权重只限非商业研究，须另行准备并保留两份使用说明。Mac 使用 ONNX Runtime CPU |
| 主体姿势、构图和光影 | 校正画面和人物区域，估计二维关节、头部方向和光影分布，按人物区域匹配 | [Apple Vision 系统模型和本机测光算法](subject-pose.md)，人体修订版 1、人脸关键点修订版 3，系统许可随 macOS，无外部权重或 Python 依赖 |

## 本机人脸候选

本机目录为 `~/Library/Application Support/LumaModels/face-v2/mac/`，其下有 `.venv/bin/python` 和 `model/`。使用 Python 3.11、NumPy 1.26.4、OpenCV headless 4.11.0.86、ONNX Runtime 1.22.1 和 Pillow 13.0.0。[四份文件及来源](../Benchmarks/Faces/README.md#准备模型)须与[校验清单](../Benchmarks/Faces/detector.py)一致。模型不随软件分发。请先确认用途、照片授权与 AI 排除范围。缺件、摘要不符或任一模型试算失败时，人脸分析不可用。

共享标识为 `face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2`。旧版人脸特征直接作废，须按当前权限重新提取，保留人工标注、确认的模特和角色以及人工样本关联。每张最多产生 64 个候选。检测分和余弦相似度均不能确认身份，候选阈值尚未在新版盲测集校准。无候选的结果可以是空列表。

## 本机 EmbeddingGemma 2 · 560

这是独立的 Mac 环境。本机文字搜索、临时截图、角色参考和手动分析都用 Gemma。Luma 2 可直接用图库中已同步的向量搜相似，无需本机模型。未启用时只检查固定目录结构。用户确认后在禁联网沙盒内校验 14 份文件的 SHA-256、运行依赖和图文试编码。权重只从本机 safetensors 读取，关闭音频和远程模型代码。找不到 Metal 时使用 CPU。

1. 已有完整环境可直接使用。自动发现位置为 `~/Library/Application Support/LumaModels/embeddinggemma-2/f9972ac22e696a105c482202646979e33e4b5a1e`。其他本机目录可手动选择。根目录同时包含 `.venv/bin/python` 及 `model/`。把该修订版[校验清单](../Semantic/embedding_gemma.py)中列出的 14 份文件按原相对路径放入 `model/`，包括两个子目录。合计 1,525,809,326 字节。不要放缓存或符号链接。
2. 若需新建环境，在仓库根目录运行下方命令。已有环境请保留。应用不会自行安装依赖或下载 Gemma。
3. 在「图库 → 离线语义搜索」核对环境与 AI 排除范围，信任并启用 EmbeddingGemma 2 · 560。在 **⌘F** 中用「只看未分析」核对缺口。Luma 2 启用本机编码不会自动扫描本机全库。需要本机分析时，打开「模块与范围」并选择当前列表。

```sh
set -eu
umask 077
work="$HOME/Library/Application Support/LumaModels/embeddinggemma-2/f9972ac22e696a105c482202646979e33e4b5a1e"
test ! -e "$work/.venv"
mkdir -p "$work"
uv venv --python 3.11 "$work/.venv"
uv pip install --python "$work/.venv/bin/python" --only-binary :all: -r Semantic/requirements-gemma560.txt
uv pip check --python "$work/.venv/bin/python"
```

**查询去向**。Luma 2 提交搜索后优先在本机编码，发送查询向量和必要条件给配对 NAS。仅文字无法在本机编码且 NAS 编码器兼容时，才发送本次描述并提示「由 NAS 编码」。临时截图只在本机编码。配对后自动交换已有向量，[全库语义补齐](../deploy/JOBS.md#自动排队)另由管理员启用，只处理 NAS 已核验入库的照片组。

**检索方式**。对看起来像单一属性的 1 至 4 字汉语短词加 `task: search result | query: ` 前缀。多项短词用顿号或空格隔开可明确保留原文。自动判别是启发式的，未涵盖所有表达。勾选「整句作为画面描述」时，搜索不会把「背景」「发色」等词拆成人工标签，下方已有条件仍生效。对每个合规画面用完整的归一化向量做点积，保留全部排名，按套图检索时先聚合再分页。没有固定相似度门槛。角色参考仅按相关性排列，由用户核对，保留主动否决。

**索引升级**　每个向量占 3072 字节。Luma 只读取 `EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1` 的本机索引和镜像。升级或恢复旧备份后，打开索引时清除旧语义向量、镜像及其游标。曾经仅有旧向量的画面会列为未分析。原片、评分、人工修订、人脸和姿态保留。用户自行管理的运行环境和权重不在清理范围内。

## 验证

在仓库根目录运行。脚本只在临时主目录创建合成图库，使用指定的本机模型，不下载文件。

```sh
Semantic/test.sh --profiles
Semantic/test.sh --gemma560 "/本机Gemma环境"
```

第一条无需模型，验证设置、索引升级、镜像隔离和排序。第二条用 Gemma 验证建库、复用、中文和图片检索、角色参考及排除后清理。
