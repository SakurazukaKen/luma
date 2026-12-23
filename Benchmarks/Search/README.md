# M0 中文与临时参考图检索（#28）

在 macOS 14+ 安装 Xcode 命令行工具和 Python 3.9+。默认基线只用本机系统框架与标准库，无模型下载、联网检索或图库写入。可选的 [SigLIP 2 实测](#本机图文向量实测) 需要单独准备模型和依赖。在仓库根目录执行以下命令。root 指向 [#27 授权副本](../README.md)所在的可信、稳定目录。输出需使用新目录，含私人路径、分类及候选，请留在获准的设备上，不提交到 Git。

```sh
cd Benchmarks/Search
python3 -m unittest -v
root="$HOME/Library/Application Support/LumaAcceptance"
python3 search.py run "$root/manifest.json" "$root/search-tune" --split tune
run="$root/search-blind"
python3 search.py run "$root/manifest.json" "$run"
```

## 冻结与检索

- 清单必须通过 #27 跨集隔离验证，仅当前分集的 owner-local-only 或 synthetic-v1 JPEG 副本会被读取。先核对路径和 SHA-256，再由 ImageIO 校正方向、缩到最长边 512 像素。摘要不符、解码与推理错误逐项报告。清单应已排除禁止分析的目录，程序无法替用户核实授权或人工复查场次。
- 提取特征前写入 queries.json。中文词表 chinese.json 预先规定 30 条常规和 30 条复杂描述及其 Vision 分类词。另按分集 SHA-256 排序，最多拿出 30 张作为临时内容参考，连同同摘要、同连拍、同近重复组的照片一起留出，留出量不超过分集 20%。参考向量只用于本次查询，两个持久索引都不收录。这里用实拍代替外部立绘或截图，未验证跨画风效果。
- 系统 Vision 图像分类第 2 版取前 32 项，置信度乘一百万取整并丢弃零。中文查询给对应类别等权，参考图用同种分类向量。按整数内积降序取正分前十，平分按清单路径升序。复杂描述的部分匹配也会返回，须人工核对全部要求。这是有限词表的弱基线，未验证开放中文、持物关系、中文 CLIP 或通用向量检索。只调用系统安装的框架，未验证独立分发权重或迁移模型的许可。
- 两种方法共享同一分集、查询和图像向量摘要。exact.json 由 Python 在内存中全量扫描。candidate.sqlite 用 SQLite 词项倒排表聚合分数。另有 4 个控制查询核对指定场次、场次内排序、原始四星以上和空范围。两端均先过滤后截断，忽略 trialRating。未评分无法满足星级门槛。控制查询不计入中文相关率。

## 盲评

只向评审者提供 review.json 与授权副本。每条查询的候选合并去重并随机打乱，隐藏算法与名次。对照 text 或 reference 查看 path 指向的图片，要求满足全部描述，或与参考图的主要画面内容相似。将 relevant 填为 JSON 的 true、false 或 null（未判定）。文件中的路径相对于清单目录。保留原查询和路径，另存一份后评分。

```sh
python3 search.py report "$run" "$run/review-filled.json" > "$run/graded.json"
```

- trial.json 含各端原始前十、场次数、成功提取数、失败原因、版本及资源。report.json 为未填写投票时的报告。empty、short 分别列出零项和 1 至 9 项。violations 列出范围外路径，目标为零。disagreements 对照本机精确前十，sameSet 可区分纯名次变化。overlapAt10 以非控制查询的精确结果数为分母，统计另一方法返回的相同路径数，不考虑顺序。报告生成成功只代表输入可处理。
- 常规与复杂分别以 85% 和 75% 为门槛。每条固定十个位置，空缺计未命中，避免只在容易的结果上算分。relevant 表示已判相关数与总位置数，coverage 为实际返回数与总位置数，unknown 为未判定数与实际返回数。存在未判定的返回项时 precision 留空。即使全部判为相关也达不到目标时，upperBound 可提前判为失败。参考图无预设通过线。failures 保留结果不足或出现不相关候选的查询。
- 建库分别计共享的提取时间（decode 包含读取和摘要）、两种索引写入与准备时间、持久文件字节数。Swift 提取进程与 Python 基准进程的峰值 RSS 单列，显存未测。各方法先预热一轮，默认再串行执行 12 轮，按最近秩取热查询 P95。只含已编码查询的过滤、打分与排序，不含参考图解码、模型推理、窗口或传输。Mac 300 ms 对照仅供检索阶段参考。

## 同快照 Web 对照

候选索引在 Mac 本机运行。Web 端未接入时对应结果留空。实际局域网端点可用后，在获准环境回放同一快照和查询。由测量方核对快照并导出 JSON，snapshot 为 trial.json 中的摘要，hotP95Ms 为实测端到端毫秒数，hits 是所有查询 ID 到有序清单相对路径数组的映射，每条最多十个不同路径，零命中填空数组。测量方应独立保留端点、硬件及建库记录。导入工具仅检查声明的摘要和结果格式，无法验证测量来源。

```sh
python3 search.py pool "$run" --web "$run/web.json" > "$run/pooled.json"
# 对合并后的 pooled.json 重新盲评，另存为 pooled-filled.json
python3 search.py report "$run" "$run/pooled-filled.json" --web "$run/web.json" > "$run/comparison.json"
```

报告另列 Web 800 ms 门槛、严格越界与排序差异。发现任一越界、快照错误或缺失人工复核时，不能据此放行。

## 本机图文向量实测

在独立的 Python 3.11 环境准备 [Google 官方 SigLIP 2 Base 224](https://huggingface.co/google/siglip2-base-patch16-224/tree/75de2d55ec2d0b4efc50b3e9ad70dba96a7b2fa2) 和 [USearch](https://github.com/unum-cloud/usearch)。两者均标注 Apache-2.0。只下载模型卡、配置、分词器和单文件 safetensors 权重。权重与 tokenizer.json 的 SHA-256 取自发布方 LFS 元数据，配置按同一版本的 Git blob 核对后固定 SHA-256，见 [semantic.py](semantic.py)。不在仓库中分发模型。

在 Benchmarks/Search 目录运行。第一段只准备公开依赖，不接收清单或照片输入。使用新目录，权重本身约 1.5 GB，另需依赖和索引空间。

```sh
umask 077
root="$HOME/Library/Application Support/LumaAcceptance"
work="$root/semantic-28"
mkdir -p "$work/model"
export UV_CACHE_DIR="$work/uv-cache" HF_HOME="$work/hf"
uv venv --python 3.11 "$work/.venv"
uv pip install --python "$work/.venv/bin/python" --only-binary :all: \
  torch==2.11.0 transformers==4.57.6 tokenizers==0.22.2 safetensors==0.8.0 \
  numpy==2.3.5 pillow==13.0.0 usearch==2.26.6 sentencepiece==0.2.3
base=https://huggingface.co/google/siglip2-base-patch16-224/resolve/75de2d55ec2d0b4efc50b3e9ad70dba96a7b2fa2
for name in README.md config.json preprocessor_config.json special_tokens_map.json \
            tokenizer_config.json tokenizer.json model.safetensors; do
  curl --proto '=https' -fsSL --retry 3 "$base/$name" -o "$work/model/$name" || break
done
```

第二段为禁网测试与实测。程序加载前验证目录清单和六个推理文件的摘要，使用本地指定类与 safetensors。模型目录与照片副本在运行期间须保持稳定。已有输出不会被覆盖。

```sh
export HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 LUMA_TEST_MODEL="$work/model"
offline_python() {
  sandbox-exec -p '(version 1)(allow default)(deny network*)' "$work/.venv/bin/python" "$@"
}
offline_python -m unittest -v
for split in tune blind; do
  offline_python search.py run "$root/manifest.json" "$work/$split" \
    --model "$work/model" --split "$split" || break
done
```

- 复用相同查询、参考图留出和盲评流程。普通和复杂查询直接编码中文原文，忽略 Vision 分类词。文本补齐到 64 个 token。JPEG 校验后以 Pillow draft 448 解码，按 EXIF 方向校正，转 RGB、双线性缩至 224×224 并按官方配置归一化。图像每批最多 16 张，优先用 PyTorch MPS，缺少 MPS 时使用 CPU。图文向量均为 768 维、L2 归一化的 float32。
- exact.npy 按图库相对路径排序保存矩阵，精确扫描按内积取前十。candidate.usearch 使用单线程 HNSW，连接数 16、构建扩展 128、检索扩展 64。两端同分时按路径升序，近似索引限于已返回的候选。未设语义分数阈值，返回十项不代表十项相关。场次和星级控制查询共用先过滤再精确排序的分支，因此不能据此证明近似索引原生过滤正确。临时参考图向量不写入这两个文件。
- trial.json 中 loadSeconds 含验证摘要、导入依赖与加载模型，extraction 计全部分集图像的解码和推理。两种索引共享向量，精确建库含矩阵拼接和写盘，候选建库含从矩阵建图和写盘。bytes 分别为向量文件和图索引文件大小，未含映射与元数据。峰值 RSS 为同一进程的观测值，未测独立显存。
- 每种方法预热一轮后串行计时。hotP95Ms 含所有查询的编码、过滤和检索，textHotP95Ms 与 referenceHotP95Ms 分列中文和参考图，后者含每次重新读图、校验与解码。retrievalHotP95Ms 只计编码后的检索。均不含界面或网络。以上仅对照本机数据，NAS、pgvector、局域网 Web 和人工相关率须单独验收。

## PostgreSQL 本机回环对照

[postgres.py](postgres.py) 只回放上述 SigLIP 2 的完整分集。先在独立环境准备依赖。这里的 pgserver 仅提供测试用的 PostgreSQL 和 pgvector 二进制，不用于部署。实测版本为 [PostgreSQL 16.2](https://www.postgresql.org/about/licence/) 和 [pgvector 0.6.2](https://github.com/pgvector/pgvector/blob/v0.6.2/LICENSE)，两者均采用 PostgreSQL License。pgserver 0.1.4 包标注 Apache-2.0，psycopg 3.2.10 包标注 LGPLv3。

```sh
# 沿用上文的 root、work 和 Python 3.11 模型环境
umask 077
uv pip install --python "$work/.venv/bin/python" --target "$work/pg-deps" \
  --only-binary :all: 'psycopg[binary]==3.2.10' pgserver==0.1.4
export PATH="$work/pg-deps/pgserver/pginstall/bin:$PATH"
export PYTHONPATH="$work/pg-deps"
export HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 TOKENIZERS_PARALLELISM=false
export OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1
python_pg="$work/.venv/bin/python"
LUMA_TEST_PGVECTOR=1 "$python_pg" -m unittest -v test_postgres
for split in tune blind; do
  nice -n 15 "$python_pg" postgres.py "$root/manifest.json" "$work/model" \
    "$work/$split" "$work/pg-$split" || break
done
```

- 数据库只在新建的私有目录中启动，禁用 TCP，使用临时 Unix 套接字，不接受已有连接配置。HTTP 只绑定 127.0.0.1 随机端口，每次运行独立口令。客户端在本机重新编码，每次新建 HTTP 连接，提交查询向量与场次、最低星级等条件，接收照片序号。需要允许本机回环，不能沿用上文的全禁网命令。退出时关闭临时服务并清理数据库。含路径的 paired.json 请留在本机。
- 比对清单分集、冻结查询、参考图留出、图库路径及评分场次，按摘要校验模型和重读的参考图。只读原 exact.npy，核对矩阵规格及单位长度。旧试验没有保留全部留出向量，无法重新计算原摘要。sourceSnapshot 引用原报告，pairedSnapshot 单独记录本次图库向量、范围、冻结查询和预热查询向量的合并摘要。要求所有查询逐轮顺序稳定且精确结果完整复现原试验，否则不出报告。
- 无条件检索对比 NumPy 精确内积和 PostgreSQL HNSW 负内积，构图参数与 USearch 相同。会话关闭顺序扫描偏好并核对执行计划，避免小样本测试绕过 HNSW。匹配后在前十内同分按路径升序。严格条件在 PostgreSQL 中先物化合格集合，再精确排序，未带向量时按路径取前十。两端独立过滤。
- 默认预热一轮、串行测量 12 轮。每次共用一次编码，分别加上实测检索时间。loopback 检索含 JSON、HTTP 回环、SQL 与结果映射。samples 保存逐次毫秒数，latencyMs 按最近秩统计 P50、P95、P99，按查询类别单列。build 计导入、建图及分析耗时、表与图占用，未计日志。peakRSSBytes 为 Mac 上 Python 进程峰值，未计数据库进程或独立显存。comparison 以精确结果为准统计越界、空结果、短结果与排序差异。未判定的相关率保留空值。Web 和局域网 800 ms 达标状态留空，不将回环结果传给 `--web`。

### 一次本机实测

Apple M5 Max、MPS。两组均为 30 条普通中文、30 条复杂描述、30 张参考图及 4 条严格控制。每种方法每组计时 1,128 次。两组均完整复现原有 94 条精确结果与顺序。

| 分集与图库量 | 精确 P95 ms | 回环 P95 ms | 仅检索 P95 ms（精确 / 回环） | PG 导入 / 建图 ms | 表 / 图字节 |
|---|---:|---:|---:|---:|---:|
| tune 561 | 116.77 | 117.73 | 0.166 / 1.172 | 112 / 49 | 2,457,600 / 2,310,144 |
| blind 355 | 115.40 | 116.41 | 0.115 / 1.144 | 77 / 26 | 1,572,864 / 1,466,368 |

- 两组中普通、复杂、参考图的前十重合数分别为 291/300、299/300、300/300。tune 有 8 条查询不同，其中 1 条仅顺序不同。blind 有 6 条查询不同，均为结果集合变化。例如普通查询 regular5 的前十集合改变。相关与否待人工盲评。重新建图可能改变近似结果。
- 严格条件越界为零，四条控制查询均与精确排序一致。两组星级均未知，四星以上与不存在的场次都返回空。blind 指定场次与该场次人物各返回 1 项，其余非空查询均返回 10 项。另有合成测试覆盖已知评分与场次组合。
- 两组本机精确热查询 P95 均低于 300 ms。样本量、设备、HTTP 传输路径与目标部署不同，仍需独立测量 NAS、局域网 Web 和全库规模。
