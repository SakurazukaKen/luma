# Mac 本机模型管理（实验）

在「图库 → 离线语义搜索」管理语义模型。其他模块从各自入口单独启用。以下是随应用核对的实现。未知版本、缺失依赖、许可未核准、模型摘要不匹配或试运行失败的实现均不可启用。没有自定义代码、远程推理或自动更新入口。所有模块都需要 Apple 芯片 Mac 和 macOS 14 或更新系统。

| 模块 | 输入、预处理和输出 | 权重、许可和依赖 |
| --- | --- | --- |
| 语义搜索、相似内容和角色候选 | 校正方向的 sRGB 画面（最长 2560 像素）或参考区域。每张最多 560 个视觉 token。有效 token 均值池化，输出 768 维单位向量 | [Google EmbeddingGemma 2 / f9972ac2](https://huggingface.co/google/embeddinggemma-2/tree/f9972ac22e696a105c482202646979e33e4b5a1e)，Apache-2.0。Python 3.11 和[独立依赖](../Semantic/requirements-gemma560.txt)，优先 MPS，也可用 CPU |
| 语义搜索、相似内容和角色候选 | 方向校正的 sRGB 画面（最长 2560 像素）或参考区域，缩放至 256 × 256。描述截到 64 token。输出 1024 维单位向量 | [Google SigLIP 2 Large patch16 256 / 787800c8](https://huggingface.co/google/siglip2-large-patch16-256/tree/787800c8990e6f058423089178e718139608408c)，Apache-2.0。Python 3.11 和[固定依赖](#手动准备模型)，MPS 可用时用 MPS，否则用 CPU |
| 人脸候选 | 正向 sRGB 画面长边最多 2560 像素。在 960 × 960 画布检测，按五点对齐至 112 × 112，输出框、双眼估计、检测分和 512 维单位向量 | [SCRFD-10GF 与 LVFace-B Glint360K](../Benchmarks/Faces/README.md#准备模型)。两款公开权重只限非商业研究，须另行准备并保留两份使用说明。Mac 使用 ONNX Runtime CPU |
| 主体姿势、构图和光影 | 校正画面和人物区域，估计二维关节、头部方向和光影分布，按人物区域匹配 | [Apple Vision 系统模型和本机测光算法](subject-pose.md)，人体修订版 1、人脸关键点修订版 3，系统许可随 macOS，无外部权重或 Python 依赖 |

## 本机人脸候选

本机目录为 `~/Library/Application Support/LumaModels/face-v2/mac/`，其下有 `.venv/bin/python` 和 `model/`。使用 Python 3.11、NumPy 1.26.4、OpenCV headless 4.11.0.86、ONNX Runtime 1.22.1 和 Pillow 13.0.0。[四份文件及来源](../Benchmarks/Faces/README.md#准备模型)须与[校验清单](../Benchmarks/Faces/detector.py)一致。模型不随软件分发。请先确认用途、照片授权与 AI 排除范围。缺件、摘要不符或任一模型试算失败时，人脸分析不可用。

共享标识为 `face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2`。旧版人脸特征直接作废，须按当前权限重新提取，保留人工标注、确认的模特和角色以及人工样本关联。每张最多产生 64 个候选。检测分和余弦相似度均不能确认身份，候选阈值尚未在新版盲测集校准。无候选的结果可以是空列表。

## 本机 EmbeddingGemma 2 · 560

这是独立的 Mac 环境。文字搜索、图库参考图、临时截图、逐人角色参考和本机补算都用当前选定的模型。无需准备 SigLIP、NAS 或 Windows。未启用时只检查固定目录结构。用户确认后在禁联网沙盒内校验 14 份文件的 SHA-256、运行依赖和图文试编码。权重只从本机 safetensors 读取，关闭音频和远程模型代码。找不到 Metal 时使用 CPU。

1. 已有完整环境可直接使用。自动发现位置为 `~/Library/Application Support/LumaModels/embeddinggemma-2/f9972ac22e696a105c482202646979e33e4b5a1e`。其他本机目录可手动选择。根目录同时包含 `.venv/bin/python` 及 `model/`。把该修订版[校验清单](../Semantic/embedding_gemma.py)中列出的 14 份文件按原相对路径放入 `model/`，包括两个子目录。合计 1,525,809,326 字节。不要放缓存或符号链接。
2. 若需新建环境，在仓库根目录运行下方命令。已有环境请保留。应用不会自行安装依赖或下载 Gemma。
3. 在「图库 → 离线语义搜索」核对环境与 AI 排除范围。首次点「信任并启用 EmbeddingGemma 2 · 560」，已有其他模型时在「其他本机模型」点「信任并切换到 EmbeddingGemma 2 · 560」。不要求先运行对比。切换保留已建索引、暂停和电源设置。可点「优先分析当前范围」，用「只看未分析」确认缺口。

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

**检索方式**。对看起来像单一属性的 1 至 4 字汉语短词加 `task: search result | query: ` 前缀。多项短词用顿号或空格隔开可明确保留原文。自动判别是启发式的，未涵盖所有表达。勾选「整句作为画面描述」时，顶栏不会把「背景」「发色」等词拆成人工标签，下方已有条件仍生效。对每个合规画面用完整的归一化向量做点积，保留全部排名，按套图检索时先聚合再分页。没有固定相似度门槛。角色参考仅按相关性排列，由用户核对，保留主动否决。

**存储与回退**。索引标识为 `EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1`，每张 3072 字节。与旧版共用本机数据库文件，单独使用 `image_eg2_560` 和 `frame_eg2_560` 两张表。不要根据旧版文件名删除数据库。Luma 2.5.0（40）可在「图库 → [同步本机 AI 结果…](../README.md#同步本机-ai-结果)」单独启用这一型号的双向同步。共享标识为 `semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1`，Gemma 镜像和游标保存在 `mirror_eg2_560` 与 `mirror_checkpoint_eg2_560`。旧镜像授权不沿用，其他版本的向量不会混入。未完成的照片暂不参与排序。手动回退需要上一版环境仍可用，校验失败保留当前配置。

## 本机 Large 256

Mac 选用 Large 256 时与 NAS 镜像、Web 查询和计算节点共用 `semantic/Siglip2-787800c8-sRGB2560-v1`。每个画面版本的向量为 1024 个小端 float32，共 4096 字节，数据库、镜像和依赖另占空间。实验中使用 JPEG 缩略解码的向量应留在评测目录，不能导入应用索引。

先核对「AI 排除文件夹」和模型使用权。选择本机磁盘上的可信环境根目录。若 `~/Library/Application Support/LumaModels/multilingual-v1/l16-mac` 已备齐，面板可直接推荐该目录。发现环境和配对均不会启动推理。

- **已备齐模型**。核对 `.venv/bin/python` 和 `model/` 后点「信任并启用 Large 256」。本机校验通过即可离线使用。需要镜像时，手动勾选「随共享图库同步 NAS 语义索引」。下次共享图库同步时会下载已获准的向量，无需重建已有的本机 Large 索引。
- **从配对 NAS 补齐**。管理员先启用[模型分发](../deploy/JOBS.md)。首次启用时，选择已备好 `.venv/bin/python` 且没有 `model/` 的新目录，点「从 NAS 下载并启用 Large 256」。这会下载约 3.56 GB 并启用镜像同步。取消或中断后重新下载，不覆盖已有目录。

两种方式都会按[随应用固定的文件清单](../Semantic/encoder.py)验证六个文件的 SHA-256 和依赖版本，用合成图和文字试编码。校验失败时保留当前配置。

## 离线比较和回退

旧版 Mac 保留本机授权、暂停状态和活动模型。原来的 [Base 224 / 75de2d55](https://huggingface.co/google/siglip2-base-patch16-224/tree/75de2d55ec2d0b4efc50b3e9ad70dba96a7b2fa2) 和 [Base 256 / 3f9f96cb](https://huggingface.co/google/siglip2-base-patch16-256/tree/3f9f96cb90da5dbc758b01813f2f6f1aee24c1ab) 均为 Apache-2.0，使用各自的 768 维本机索引。升级后首次打开索引会清除 Base 的 NAS 镜像及游标，保留各版本的本机向量。旧版镜像开关不授予 Large 镜像同步权限。

1. 为每个版本保留独立环境和对应权重。已启用 Base 的用户可在「其他本机模型」选择本机 Large 256 环境。继续分析并筛选可在线核验的照片，输入画面描述，确认使用权和环境可信后点「比较 Large 256」。
2. 面板显示同批最多 24 张照片的前五名，悬停可查看完整排序。单次热查询耗时包含文字编码和样本排序。比较期间可照常搜索，取消、验证失败或授权变化时保留原设置。
3. 确认后点「切换到 Large 256」。切换时会保存上一版环境和模型标识，后台只补齐新版本的未分析画面。没有本机索引或可用镜像的离线照片须等上线后补算。点「回退到」对应版本可恢复旧版检索。切换和回退仅启用本机索引，要恢复同步，须在 Large 256 面板重新勾选。
4. 各版本使用同一套排除、删除和清理规则。清除分析后回退也不会找回已清除的向量。切换保留人物框、人工标注、确认与否决、评分和智能相册。画面发生变化时请重新标注，无法唯一匹配的人脸在「人脸候选」中逐人复核。

套图按筛选后最靠前的成员排序。展开后各张照片保留自己的排名。确认的人物、场次、造型、服装和场景信息用于区分不同套图。人脸建议只使用同一目录和拍摄时段的本机已核验清晰单人脸，不写入人物标注。证据不足时分开显示。

## 手动准备模型

可使用可信的现有环境，也可在装有 uv 的准备机上执行下方命令。新建目录需至少预留模型六文件的 3,560,616,130 字节，另备 Python 环境和依赖所需空间。已有环境请勿重复创建。

```sh
set -eu
umask 077
work="$HOME/Library/Application Support/LumaModels/multilingual-v1/l16-mac"
mkdir -p "$(dirname "$work")"
mkdir "$work"
uv venv --python 3.11 "$work/.venv"
uv pip install --python "$work/.venv/bin/python" --only-binary :all: \
  torch==2.11.0 transformers==4.57.6 tokenizers==0.22.2 safetensors==0.8.0 \
  numpy==2.3.5 pillow==13.0.0 usearch==2.26.6 sentencepiece==0.2.3
```

如准备从配对 NAS 下载，到此即可返回应用。自行下载时，继续在同一终端执行以下命令。

```sh
mkdir "$work/model"
base=https://huggingface.co/google/siglip2-large-patch16-256/resolve/787800c8990e6f058423089178e718139608408c
for name in config.json preprocessor_config.json special_tokens_map.json tokenizer_config.json tokenizer.json model.safetensors
do
  curl --proto '=https' -fsSL --retry 3 "$base/$name" -o "$work/model/$name"
done
```

## 验证

在仓库根目录运行。脚本只在临时主目录创建合成图库，使用指定的本机模型，不下载文件。

```sh
Semantic/test.sh --profiles
Semantic/test.sh --gemma560 "/本机Gemma环境"
Semantic/test.sh "/本机Large256环境"
Semantic/test.sh --large16 "/本机Base224环境" "/本机Large256环境"
Semantic/test.sh "/本机Base224环境" "/本机Base256环境"
```

第一条无需模型，验证设置、镜像隔离和排序。第二条只带 Gemma 脚本，验证后台建库、复用、中文和图片检索、角色参考及排除后清理。其余命令分别验证 Large 中文检索和后台处理、切换至 Large 并回退、两个旧版本的兼容性。合成图库无法衡量实拍照片的检索质量和全库性能。
