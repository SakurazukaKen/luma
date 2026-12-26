# NAS 共享分析任务（实验）

首次使用需要管理员逐项批准。管理员先按 [ARCHIVES.md](ARCHIVES.md) 在 luma 库创建由 luma 拥有的
`luma_ai` schema，完成 AI 排除设置并扫描原片。先用小型隔离图库检查质量、速度和空间。
在 deploy 目录执行命令。Gemma、人体姿态与人脸候选分别授权。`jobs.py enqueue` 会纳入该模块下
全库当前获准的画面。首次授权后，可在 [Web 分析管理](#分析管理64) 只选当前照片或当前页入队。

只支持 `semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1` 的 768 维单位向量。启动新版服务或恢复后重新启动时，清除已废弃语义版本的任务、审批、节点报告、向量、索引和同步游标。旧版审批不会授权 Gemma。

**首次启用共享姿态**　已有 Gemma 语义队列且权限有效时，可在 Unraid 的 Luma Compose
项目目录执行以下命令。它只初始化姿态模块，保留语义任务、调度策略和 AI 排除设置。

```sh
docker compose exec -T server python3 -B jobs.py init-pose --experimental
docker compose exec -T server python3 -B jobs.py status --module pose
```

返回 `initialized` 表示已启用，初始化本身不登记副本，随后会自动补齐已有评分的照片。此后可在 Web「任务」派发所选照片，
或在「照片转白模」确认当前照片。返回 `unchanged` 表示姿态模块已启用，原有任务和暂停状态保持不变。
若权限快照失效、旧姿态授权已清除或有遗留姿态记录，命令会拒绝初始化。先核对旧档和权限范围。

**单独启用 Gemma 2 · 560**　已有 `luma_ai` 且授权快照有效时，在 Unraid 项目执行以下命令。初始化只建模块和索引，不登记副本或创建任务。已有姿态模块保持原状。批准后会自动补齐已评分照片的 Gemma 任务。

```sh
docker compose exec -T server python3 -B jobs.py init-gemma --experimental
docker compose exec -T server python3 -B jobs.py status --module gemma
```

Gemma 使用 `semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1`。Web 分析用 `module=gemma`，搜索指定该 profile。Unraid 的 `--gemma` 或通用 Compose 的 `-f gemma.yaml` 提供 Web 文字查询与配对 Mac 的文字编码回退，支持单独启用。详见[部署与同步](luma2/UNRAID.md#分别启用共享结果)。Mac 通过 `semantic.publish` 上传向量、`semantic.sync` 接收向量，按模型独立存游标。通过 `surface.publish` 单独上传已选人物的 SAM 网格。两种上传都要求当前保护版本和已完成的配对设备清单，只登记已核验的完成结果。需要整库排 Gemma 任务时才用 `jobs.py enqueue --module gemma --experimental`。

配对同步先处理删除、AI 排除和 Web 按画面清理的记录。支持 `gemmaManifest` 的服务在 `semantic.sync` 返回每页至多 200 个位置和画面版本。Mac 对本机缺少的画面用 `fetch` 取回 768 维向量。整页校验后一起保存向量和增量游标。重复副本共用一个画面版本，未评分照片同样参与交换。此步骤不需要读取 Mac 原片或启动编码器，不创建计算任务。在仓库根目录可用 `sh deploy/test_gemma_pg.sh` 和 `bash Tests/Luma2/ResultSync/test.sh` 在临时图库验证。

**后续 Gemma 升级**　首次安装当前版本不需要切换。以后发布新版本时，在 `job_results.py` 的 `GEMMA_PREDECESSOR` 固定上一版标识与索引后缀，为新版指定不同的模型标识和 SQL 后缀。不要从请求、环境变量或备份自动选择前一版。保留当前 Web、设备读取服务及对应编码器，自新版本运行 `init-gemma` 并按批准范围派单。新版计算使用独立的任务、输入、镜像和游标。准备期间只由旧版对外检索、同步，不向用户发布半成品。

在新版本执行 `jobs.py promote-gemma --experimental`。命令在同一个授权快照内按路径、清单修订号、画面版本和向量宽度核对两版。返回 `incomplete` 时保留旧版并继续补算。返回 `activated` 时已在同一事务内切换并清除上一版的语义任务和索引，可切换读取服务。重复执行返回 `unchanged`。已淘汰的 SigLIP 不参与此流程。

**全库入队**　仅在确实要处理全库时使用以下命令。省略 `--module` 等同于 `--module gemma`。

```sh
docker compose exec server python /jobs.py enqueue --experimental
docker compose exec server python /jobs.py status
```

只做共享人体姿态分析时，单独执行以下命令。无需语义模型或文本编码服务。

```sh
docker compose exec server python /jobs.py enqueue --experimental --module pose
docker compose exec server python /jobs.py status --module pose
```

为所选计算节点生成配对码。

```sh
docker compose exec server python /devices.py invite worker
```

只将计算节点码交给可信节点。节点无需 Caddy、浏览器会话或数据库密码。
已有只读共享权限的节点可通过 SMB 直读本次领取的文件，未挂载时仍可通过设备 TLS 获取输入。
原片可能含 EXIF。撤销在下一次设备请求生效，不能远程收回已发送的字节，也不会撤销独立的 SMB 权限。
节点不应保存原片、向量、人体观测或文本查询。服务端可验证任务来源、原片版本和提交格式，
无法证明一台恶意节点实际执行了计算或如实报告解码后的像素摘要。

## 人脸候选重聚

在 Unraid 的 Luma Compose 项目目录执行。先完成数据库备份并验证可恢复性。预演只读取当前获准的 LVFace 结果，不解码原片。

```sh
docker compose exec -T server python3 -B face_regroup.py --benchmark
docker compose exec -T server python3 -B face_regroup.py --apply "$PLAN"
```

将预演输出的 `plan` 值设为 `PLAN`。如要重排只有 Mac 导入关联、没有其他人工记录的组，两次命令都加 `--include-imports`。旧组编号跟随其原始种子，合并时更新跳转和设备关联。预演与写入之间数据或计划改变时需重新预演。写入在一个事务内进行，完成后配对设备通过原有通道同步。

- 自动组按单张特征重建。先从近邻密集的样本建立中心，再用组内每张脸验证碎组的去向。相近的独立候选、同框冲突会阻止归并。人工整理组保留成员，可接收自动候选。忽略、待索引、不可访问或带成员修正的组整体跳过。
- 新人脸以固定种子、仍有效的人工合并参照和最多八张分散采样的成员做匹配。额外样本需要交叉支持，提升后的分数上限为 0.55，直接匹配的分数不受此上限约束。不会自动确认模特。
- `--benchmark` 额外运行去掉人工分组的冷启动对照。用仍有效的人工合并记录统计同组照片对、复原照片对和跨组冲突。增量回放从参考集中剔除被测的非种子、单人画面成员，模拟逐张查询。两项都是库内诊断，不能代表全库准确率。
- `daily` 只在方案产生后按拍摄日统计当天各有至少 10 张的组。日期和每日人数不参与匹配。单张组也保留，组数不能直接解释为人数。

### 如何解读回放

`cold_start.pairs` 只在聚类结束后读取合并标签计分。用 `together / same` 衡量历史同组人脸对的找回比例，用 `conflicts` 检查历史上属于不同人工组的人脸对是否混到一起。大组在照片对中权重较高，需同时检查 `sources` 和 `split_into`。不同人工组也可能属于同一人。

`replay.single` 和 `replay.multi` 在本轮输入分组上分别只用单个种子和全部有效合并种子。`new_seeds` 改用重聚后的代表，`incremental` 再加入在线采样。四者的 `correct` 均表示回到原人工组，`other_fixed` 是 `other` 中进入其他保护组的部分。其余自动组可能仍是同人的碎组。留出成员从增量匹配参考集中移除，但既有人工组和重聚中心可能已受这些成员影响。真实跨妆效果仍需[单独盲测](../Benchmarks/Faces/README.md)。

实现参考了[在线多分布人脸聚类](https://arxiv.org/abs/2103.17272)和[稀疏人脸组的近邻分析](https://arxiv.org/abs/2207.11895)。Luma 沿用 LVFace 特征，采用确定性近邻密度排序、归一化中心与多参照打分，无需新增模型权重。

## 已评分照片的自动任务

Web 的「任务」打开 NAS 后台任务。「队列总览」汇总已评分照片的自动任务。「待处理」显示已启用模块的 NAS 失败项和重试入口。「计算节点」按设备列出各模块状态。「照片明细」按当前页已核验照片展示各模块进度。点模块可进入「NAS 分析与派单」。查看这些状态不会创建任务。

Server 按已有授权和 NAS 评分持续补齐三类任务。已批准的模块无需再次启动。未批准的模块不工作。人脸模型升级后需另行批准。在 Unraid 项目目录核对模型用途、AI 排除和当前权限快照后执行以下命令。

```sh
docker compose exec -T server python3 -B jobs.py init-face --experimental
docker compose exec -T server python3 -B jobs.py status --module face
```

- **范围**。处理 NAS 已核验、允许分析且当前有一致 1–5 星的照片，包括之前的评分以及 [Mac 补发的星级](../README.md#mac-与-web-共享评分)。按照片身份计数，按画面版本复用结果。清分或评分冲突后停止发放对应的新自动任务，保留已完成结果和手动派单。手动清理结果后，仍符合条件的照片可能再次排队。
- **模型**。白模用 SAM v4 和 MHR，不回退到 Vision。语义用 Gemma 2 · 560 的 768 维向量。人脸用 [SCRFD-10GF 与 LVFace-B Glint360K](../Benchmarks/Faces/README.md#准备模型)，两套公开权重仅供非商业研究，需另备权重和许可文件。旧人脸特征丢弃，不回退。只提供相似候选，保留原有模特、角色、人工标注和手工样本关联。
- **进度**。Web「任务 → 队列总览」和已配对 Luma 2 的「后台任务 → NAS 分析与派单 → 已评分照片」可看排队、领取节点、完成与失败情况。未检出人脸或人体也计完成。「暂停全部」停止自动及手动领单，当前单张可完成。「继续全部」保留各模块的时段、采样和暂停设置。Web「NAS 分析与派单」可按范围调整或重试。
- **权限**。`invite mac` 用于同步、查询和管理。计算需另用 `invite worker` 配对。节点按需加载模型，读取任务指定的整张原片和元数据，完成后回传结果。计算权限不授予图库管理、人物搜索或评分权限。

### 等待原片同步

配对的 Luma 2 会在本机受管理照片的评分稳定 10 秒后，复用已有备份或把整组原片同步到 NAS，保留 Mac 副本。
三项分析共用同一份原片。Mac 和 Web 的队列显示等待组数及已核验进度。写入后尚未回读的组不能派发。
每组核验入库后独立检查选片等待、暂停、AI 排除和节点能力。新评分优先于历史评分。
清分会撤销单独由评分触发的工作，保留已完成的副本、结果和独立的手动、备份或 Gemma 补齐请求。

### 跨设备选片

同一配对图库的 Mac 和 Web 选片时，NAS 暂停派发自动分析。最后一次操作满两分钟后恢复。任务页显示剩余秒数，查看进度、后台刷新、同步评分或核验原片都不会重置时间。远端节点完成当前张后交还批次余下的租约，本机节点在下一次可中断时让出资源。手动派单仍受显式暂停、原片核验、AI 排除和节点能力限制。

Mac 的「图库 → 提前执行分析」和「后台任务 → 提前执行分析」可按当前照片、勾选照片、模块等待项或全部等待项操作。Web「任务 → 队列总览」在选片倒计时内提供模块和全部等待项操作。指定照片时，即使尚未评分，也会请求上传本机独有的原片。任务仅在画面版本完全匹配且整组核验后才交给计算节点。撤销提前执行会保留仍由评分或补齐请求的工作。模块和全部操作只提升当时已有且可处理的选片等待项。

配对 Mac 调用 `jobs.early`，携带保护令牌 `token`、模块 `module` 和所选画面版本 `frames`，每次最多 100 组。省略 `frames` 表示模块等待项，此时 `module` 也可传 `all`。撤销时附 `cancel=true`。原片依赖由同一配对设备在 `protection.check` 中附 `early=true` 取回。服务端只返回该设备请求且对应模块仍获授权的画面版本。

每个 NAS 图库数据库保存自己的截止时间。Mac 通过 `jobs.selection`、Web 通过 `POST /api/selection` 发送 `{"active":true}`，不发送路径、照片身份、指针位置、搜索内容或客户端时间。Mac 已同步评分后同时携带图库标识 `library`，服务拒绝其他图库的操作。空对象只读取倒计时。设备服务断开时，NAS 只能依据最近收到的操作延迟派单。仅 SMB 断开不影响上报。

### 批量领取和 SMB 直读

更新 NAS 设备服务、Mac 应用内节点和 Windows 托盘后，已评分自动任务、全库补齐、文件夹和指定节点的批量派单都能按模型连续领取。每组只取同一优先级、指派和选片让路规则的任务。手动单张先于普通文件夹派单，提前请求、重算和临时单人网格仍单独处理。旧节点和旧服务沿用原有单张或最多四张的协议。

| 模式 | 一次最多领取 | 读取与回传 |
| --- | ---: | --- |
| 节能 | 1 张 | 保持原有间隔 |
| 均衡 | 4 张 | 小批预读，每批间隔 0.25 秒 |
| 全速 | 16 张 | 余下 8 张时重新询单，同一模型可继续补领，节点同时持有不超过 32 份租约 |

全速最多并行读取三张，单批预读窗口最多八张，单文件超过 32 MiB 时按需读取。可用的 SMB 和设备 TLS 输入均逐张核验。Gemma 2 · 560 每次最多合并四张推理，人脸逐张推理，两者在后台逐张回传。SAM 仍须收到当前张回执并处理网格后才能切换画面，等待期间可以预读后续原片。每份租约单独计数，收到暂停反馈后保留已确认成果，交还未提交的任务。采样按实际发出的租约扣除，交还不返还额度。

RAW 和 JPG 配对时，AI 只用 JPG。节点短时保留核验过的原图字节，最多 64 张、256 MiB，复用期限 90 秒，不落盘。其他模型须独立取得同一副本的授权，文件路径、清单修订、保护版本、画面摘要和大小均一致时才可复用。模型按队列连续执行，缓存淘汰、节点切换、缺少直读授权或任务间隔过长时可能重新读取。

用 `sh deploy/test_gemma_pg.sh pipeline` 在临时数据库验证全库补齐、指定节点、文件夹和单张优先。用装有 Pillow 的 Python 3.11 运行 `python3 -B Benchmarks/Release/worker_pipeline.py`，对比相同 48 张合成 JPG 的每秒完成量和请求数。脚本使用固定的读图、推理和请求延迟，实机验收请使用相同照片、模型和调度模式，按一段时间内实际确认的张数除以墙钟时间。

Mac 遇到本机 AI 排除的直读副本时，单独归还该张，继续处理同批允许的照片。该副本不经 SMB 读取，也不改走设备 TLS 取图。新版 Server 允许本机在后续两分钟内跳过该副本，其他副本和节点仍按原授权调度。跳过的副本不再发新租约，不额外扣采样。

升级版 Server 在设备服务启动时自动调用 `scheduler.upgrade`，给已有任务表增加可空的 `smb_lease` 标记，保留已有结果。若要在设备服务启动前单独升级，在已更新的 Server 容器内、`jobs.py` 所在目录运行以下命令。无需重新入队或重新批准现有模型。

```sh
python3 -B - <<'PY'
from server import database
import scheduler
with database() as db:
    scheduler.upgrade(db)
PY
```

SMB 根目录应对应 Server 内的 `/originals`。共享权限由操作系统单独控制。只给可信节点分配必要的只读权限。若不希望节点账户能直接访问 AI 排除目录或范围外的照片，请把这些目录排除在共享授权之外，或仅使用设备 TLS 传图。设备配对不会建立 SMB 连接，也不会交换 SMB 密码。

## 自动排队

以下设置只控制 Gemma 的全库自动排队，与已评分照片的三类自动任务独立。
默认 `LUMA_GEMMA_AUTO_ENQUEUE=off`。管理员先核对允许分析的范围并按上文初始化 Gemma。通用 Compose 在 `.env`
设置 `LUMA_GEMMA_AUTO_ENQUEUE=experimental` 和[自动入库间隔](README.md#自动检查新备份)。[Unraid 渲染项目](luma2/UNRAID.md#可选的-gemma-2--560-查询)须调整 Server 环境中的固定值。两者都要
用原有 Compose 文件组合重建 Server。每组原片及附属文件在 NAS 回读核验通过后，Server 即可评估这一组，扫描结束后再分批补查遗漏。
刚写完或仍在传输的照片继续跳过。仅在 Mac 的照片不会因此上传、等待或推理。正常备份独立进行。
同一画面优先复用已有向量，缺失时只排一项 Gemma 任务。未评分照片不会因此派发人脸或白模任务。
此设置不会创建 AI 库、启用模型或启动计算节点。

在 Luma 2「后台任务 → NAS 分析与派单」或 Web「任务 → 队列总览」点「暂停全库语义补齐」，可独立停止新增和领取这类任务。
当前照片可完成。全局恢复仍保留此暂停。已有向量交换、明确派单与评分触发的任务按各自设置继续。
配对 Mac 交换已有向量时，全库补算暂缓领取，断线后 30 秒自动解除。选片等待结束后，手动请求、新评分和历史评分优先。

在 Web「任务 → NAS 分析与派单」点「刷新进度」可查看最近一次自动排队结果。暂停、非运行时段、采样用尽或磁盘繁忙时，
新任务等后续扫描再补，元数据入库独立运行。已有租约、失败次数、暂停和清理选择会保留。
全库主动清除、旧版本升级或分析快照不匹配时停止自动排队。请先核对恢复隔离、权限、删除与排除，
按需重新初始化模块。`jobs.py enqueue --experimental` 会手动派发整个已授权范围，仅在明确需要时执行。
改回 `off` 并重建 Server 只停止自动增加任务，已有任务可在面板暂停或清理。

## 计算节点与调度偏好

在已配对共享图库的 Mac 按 ⌘T，打开「后台任务 → 计算节点」。这里只列出该 NAS 单独配对且未撤销的计算节点。模型以已启用模块和节点实际报告为准。离线后保留最后在线时间。当前照片按有效租约显示，批量领取时也包括预取的照片。近 24 小时的完成量和平均耗时取自仍有成果的计算记录，耗时从领取算到提交，包含传输。

白模、Gemma、人脸检测默认自动调度。选择在线兼容节点作为某模块首选，只影响新任务。首选节点已有有效租约、暂停、繁忙、离线或不支持输入格式时，其他兼容节点可以接手。手动指派给特定节点的任务仍保留指派。暂停接单只影响所选节点，已在处理的单张可以完成。恢复不会解除节点本机的暂停、队列暂停或选片等待。运行 `sh deploy/test_gemma_pg.sh nodes` 可在隔离库演练。

## Mac 计算节点

Luma 2 中打开「设置 → 设备 → 空闲计算节点」，用计算节点码「配对并开启空闲接单」。接电且本机空闲 15 秒后恢复询单。NAS 在同一图库停止选片满 2 分钟后才恢复自动派单。恢复选片时让出自动任务，使用电池时让出全部任务。只用当前 Mac 已安装的模型。点「暂停接单」只停止本机接单。独立命令行节点和应用内节点不要同时运行。

以下为独立命令行节点使用方法，适用于手动 Gemma 与早期 Vision 任务。

从可信源码的 deploy 目录编译独立命令行程序。保留源码路径，程序使用这里的
`Semantic/encoder.py` 和 `Semantic/embedding_gemma.py`，不会从任务下载模型或代码。
准备与本机语义搜索相同的 Gemma 2 · 560 可信离线环境，目录含 `.venv/bin/python` 和 `model`。
程序在禁网子进程中核对依赖和 14 份模型文件的哈希，成功编码后才领取任务。

```sh
sh build_worker.sh "$HOME/luma-worker"
"$HOME/luma-worker" pair 192.168.1.10 7443 Mac节点
"$HOME/luma-worker" check
"$HOME/luma-worker" run --experimental "/绝对路径/离线环境"
```

按实际情况修改地址和路径。配对码从标准输入读取，节点凭据单独写入本机钥匙串。
`check` 只检查设备连接、分析版本和调度状态。`check HOST PORT NAME` 使用新配对码做同样检查，
不写钥匙串，测试后应在 Server 撤销该记录。
`run` 在电池供电时暂停领取，队列暂时无可领任务就退出。需要常驻时执行
`"$HOME/luma-worker" serve --experimental "/绝对路径/离线环境"`，电池和前台选片限制照常生效。
要解除配对，先在 Server 用 `devices.py revoke` 撤销，再在节点运行 `luma-worker forget`。
`once --experimental RUNTIME HOST PORT NAME` 用一次新配对执行至多一项任务，不写钥匙串，
适合隔离实测。此模式即使使用电池也会执行。保留的设备授权仍须管理端撤销。

## Mac 共享姿势计算节点（实验）

以下命令仅用于历史 Vision 任务。已评分照片的 SAM v4 请用应用内空闲计算节点。先在 NAS 核对 AI 排除与清单，再单独排队。Mac 按上节编译并配对即可，
无需准备语义索引、Python 推理环境或本机图库。省略 `--module pose` 的旧命令仍只处理语义。

```sh
# NAS
docker compose exec server python /jobs.py enqueue --experimental --module pose
# Mac
"$HOME/luma-worker" check --module pose
"$HOME/luma-worker" run --experimental --module pose
# NAS
docker compose exec server python /jobs.py status --module pose
```

常驻时把 `run` 换成 `serve`，沿用电池、前台选片和断线恢复规则。隔离测试可用
`once --experimental --module pose HOST PORT NAME`，读取一次性计算节点码，不保存凭据。
按上节说明在测试后撤销该配对。排查失败后用 `docker compose exec server python /jobs.py retry --module pose` 重新排队。

版本 `pose/Vision-body1-sRGB2560-v1` 仅由 Mac 领取。只接收 JPEG 和 PNG，RAW 配对时取 JPG。
未配 JPG 的 RAW 保持等待，本版不会改用 RAW 内嵌预览或解码原片。本机独立分析与语义节点的格式范围不变。
节点核验文件摘要和图像类型，再校正方向、转为 sRGB，最长边不超过 2560 像素。只运行 Vision 人体请求修订 1。
提交画幅、校正后 RGBA 像素的 Base64 SHA-256 及逐人二维关节。坐标从左上角起按画幅归一化，左右按人物自身。
只保留鼻尖、髋部中心和双侧肩、肘、腕、髋、膝、踝。置信度低于 0.7 记为未知，未检出的位置省略。
无人检出也可完成，超过 64 人的结果按 `encode` 报错。
不运行人脸请求，不上传照片、路径、模特身份或本机记录。检测顺序不代表人物身份。

运行 `LUMA_TEST_WORKER=1 sh test_jobs.sh` 可用合成图和固定关节核对共享结果及模块隔离。
这项测试未评估真人召回或遮挡误差。

### 自愿为一个已完成的姿态任务增加 v2

先同步升级 Server 和 Web，再用新版 Mac Worker。两端沿用同一数据库和原有姿态审批。
旧 Worker 继续用 `--module pose`，只能领取 v1。新版的 `pose-v2` 预检在旧服务上会报版本不匹配，
不会降级。启用后不要混用旧服务端或旧 Web，它们不认识 v2 的选区清理规则。

管理员确认目标照片当前的数字 revision 后执行以下命令，示例中的 123 需替换。

```sh
# NAS
docker compose exec server python /jobs.py pose-v2 --experimental --revision 123
# Mac
"$HOME/luma-worker" check --module pose-v2
"$HOME/luma-worker" run --experimental --module pose-v2
```

命令只为该 revision 对应的已授权、未搁置且有有效 v1 结果的 frame 排队。
相同 frame 的已授权副本共享结果。`queued` 表示新建或重新开放已耗尽尝试的失败任务。
`unchanged` 表示不满足条件或已有任务，无需全库 enqueue。Worker 的 run 会处理队列中
所有已单独申请的 v2 任务。预检只确认姿态模块可调度。Web 统计以每个画面的主任务为准，追加的 v2 不重复计数。

`pose/Vision-body1-padded-sRGB2560-v2` 使用相同图像预处理和结果格式，额外执行补边重检。
任务按独立 profile 领取和提交，沿用姿态模块时间窗、暂停和样本额度。Web 每次复核 v1 授权、
当前源 frame、画幅与像素摘要，匹配时优先使用 v2，否则保留可读的 v1。选区清理或重建会删除
相应 v2，重建 v1 不会自动申请 v2。只有本次命令可以排入 v2，不会修改审批或安装新表。

## Windows 计算节点

桌面托盘配对后自动按需接单，可在托盘暂停。旧版手动选类型和启动的流程不再适用。见[Windows 桌面版](WINDOWS_DESKTOP.md)。

使用独立 Windows 用户，限制出站网络只允许内网 Server 的设备端口和需要的只读 SMB 共享。
共享权限须单独管理，详见[批量领取和 SMB 直读](#批量领取和-smb-直读)。
不要授予节点库管理员权限。Server 和 Windows 可以直接工作，Mac 和 Caddy 可关闭。

### 分发独立源码套件

在可信的完整 Git 工作树中，从 deploy 目录显式导出。输出目录须已存在，目标文件不能已存在。

```sh
python3 -I -B build_windows_worker.py ../windows-worker.zip
```

命令从本地 HEAD 提取已提交的 Python 源码、[硬件预检入口](precheck.cmd)、[中文说明](WINDOWS_WORKER.md)和
[Gemma](requirements-windows-gemma.txt) 等离线依赖清单，生成逐文件 SHA-256 清单 `manifest.json`。
其中 `Semantic/rtmpose.py`、`Semantic/sam_body.py` 和 `Semantic/sam_surface.py` 供[姿态命令行选项](WINDOWS_WORKER.md#5-可选的姿态任务)使用。默认语义任务无需安装姿态依赖。
不打包工作区修改、Git 历史、服务端、模型、wheel、密钥或照片。相同文件生成相同 ZIP。
将终端输出的 ZIP SHA-256 通过独立可信渠道交给节点用户。按包内 README.md 先校验再解压，
保留子目录即可使用。Windows 无需 Git、项目仓库或 Server 安装包。
只核对硬件时，普通用户可双击本地解压目录下的 precheck.cmd，无需 Python。
它只显示系统位数、显卡摘要、DPAPI 状态和已连接网卡的标称速率。该结果无法证明 SMB 路由、
实际带宽或 CUDA 推理可用。受策略限制时停止操作。

没有 Python 3.11 时可另备[Windows x64 离线运行库](WINDOWS_RUNTIME.md)，解压到本地新目录后检查 DPAPI 和 CUDA。

### 从完整源码运行

先在 Server 启用队列。Windows 用户在本机准备可信源码，以下 PowerShell 示例从仓库根目录运行。
按实际情况替换地址、路径和本地 pywin32 wheel 目录。预检只需 Python 3.11 和 pywin32，不加载模型。
请为每个工作进程单独配对，同一用户多进程需分别用 `--config` 指定私有凭据文件。

```powershell
py -3.11 -m venv C:\Luma\worker-env
$python = "C:\Luma\worker-env\Scripts\python.exe"
& $python -I -m pip install --no-index --find-links C:\Luma\wheels pywin32
Set-Location deploy
& $python -I device_client.py pair 192.168.1.10 RTX4080 --port 7443
& $python -I device_client.py status
& $python -I windows_worker.py --check
```

按提示输入独立 worker 码，凭据由当前用户 DPAPI 保护。配对只新建凭据，文件已存在时不会消耗配对码。
命令行默认凭据路径为 `%LOCALAPPDATA%\Luma2Large\state\worker.dpapi`，与桌面版和试用版分开。
先在 Server [撤销该节点](README.md)，再运行 `& $python -I device_client.py forget` 离线清除本机凭据。
自定义路径需在 pair、status 和 forget 前加同一 `--config 路径`，运行节点也要指定该路径。
配对或写盘中断后检查 Server 的设备列表，撤销未成功保存的记录。
`ready` 表示服务端版本和调度就绪，`paused` 表示调度暂停。两者都不证明 CUDA、图库或模型可用。
可加 `--serve` 持续预检，停止再启动测试 Server，确认显示 offline 后恢复。预检不会领取任务或上报计算能力。

要执行实验任务，另备齐 Windows Python 3.11 对应的可信离线 wheel 及其依赖。目录中只放与驱动匹配的
torch 2.11.0 CUDA 构建。Windows 语义任务只生成向量，无需安装 USearch。按[离线模型和推理预检](WINDOWS_WORKER.md#离线模型和推理预检)
准备并校验 Gemma 2 · 560 的 14 份模型文件。不要将 Mac 的虚拟环境直接复制到 Windows。

```powershell
& $python -I -m pip install --no-index --only-binary=:all: --find-links C:\Luma\wheels -r requirements-windows-gemma.txt
& $python -I -m pip check
& $python -I windows_worker.py --check-runtime
& $python -I windows_worker.py --check-node
& $python -I windows_worker.py --experimental --model C:\Luma\model --serve
```

可在配对前执行 `--check-runtime`，它只核对 Python、计算包版本和 Windows 的 pywin32 导入，
缺少或版本不符时列出所需依赖。显示 `dependencies ready` 不代表模型、驱动或设备连接可用。
单独运行 `--check-node` 可在配对前检查 Windows x64、Python 3.11 和依赖版本，
用内存随机数据验证当前用户的 DPAPI，再查询首个可见 CUDA 设备的计算能力、总显存及 torch CUDA 版本。
它不读取节点凭据、连接 Server 或加载模型。退出码 1 时按 JSON 的 `actions` 修复并重试。
退出码 0 只表示本机预检通过。实际运行还需独立验证模型和授权。
节点在实验模式下校验离线模型、版本和 CUDA 图像推理后才领取任务。
缺少 CUDA 会报错退出，隔离测试可显式追加 `--device cpu`。逐项处理 JPEG、PNG 和 RAW 的配对 JPG，
其他格式等待兼容节点。内存中校验分块与完整摘要，再校正 EXIF 方向、缩到最长边 2560
并按嵌入色彩配置转 sRGB。去掉 `--serve` 后，队列暂时无可领任务即退出，断网需手动重启。

## 常驻与中断

Mac 的 `serve` 和 Windows 的 `--serve` 都是前台命令行进程，按 Ctrl+C 停止。
仅在启动它们的会话内持续运行，不安装系统服务。空闲、暂停、调度未启用或设备连接中断时，
默认每 15 秒重查一次。Windows 可用 `--poll 1` 缩短到 1 秒做隔离测试。凭据被撤销、身份不匹配、
协议不兼容或模型启动失败会停止，修复后需重新启动。缺失或未知状态、租约版本不符、
读满 4 MiB 仍未收到换行均会停止。未达到长度上限时中途断开视为断网。

首次加载模型和预热前先做调度预检。暂停、非运行时段和磁盘繁忙时等待。
Mac 在电池供电或 Luma 位于前台时、Windows 在检测到全屏游戏时也延后预热。
Mac 的一次性测试 once 忽略本机负载。预热成功后才申请租约，领取时重新核对调度和负载。

任务中途连接中断时不保留照片输入。常驻进程重连后先用已知租约报告 interrupted 再申请新任务，
已经成功提交的结果保持不变。Windows 运行中按 Ctrl+C，会尝试立即交还已知租约。
领取响应丢失、关机、撤销或强制退出时，未交还的租约到期后才可接续。
迟到的结果不能覆盖新提交。断线、主动停止和超时均计入采样和尝试上限。

电池供电或全屏游戏触发的调度暂停单独处理。节点在每块输入和编码前检查负载，
需要暂停时交还租约，丢弃本次输入并等待下一轮检查。兼容节点可立即接手。
已发出的租约仍占一次采样。服务端只退回本次尝试，保留此前的失败次数、范围暂停和优先设置。
需同时更新节点与 Server。旧节点未报告暂停原因或旧 Server 忽略原因时，交还仍计一次中断。

## 失败与重试

`status` 按画面显示 waiting 等待数、active 租约数、completed 可用结果数，以及达到上限的 failures。
默认每次租约 300 秒，最多尝试三次。按顺序读到新的连续输入块时，服务端将到期时间延到该次读取后
300 秒，最迟为领取后 20 分钟。重复读、跳读或等待推理不会续约。没有兼容节点时不消耗次数。
timeout 表示租约到期，decode 表示格式或解码问题，digest 表示摘要或分块错误，
size 表示大小超限（两种节点单文件上限 512 MiB），encode 表示编码失败。
mesh 表示 SAM 网格未补齐，仍可查看已保存的姿态和网格。只要评分和授权仍有效，手动重试可再补交一次缺失人物的网格。手动预览补齐后，任务也会显示完成。
检查网络、扫描清单和模型环境后，用 `docker compose exec server python /jobs.py retry`
重新开放所有达到上限的语义失败任务。姿态模块使用 `jobs.py retry --module pose`。
队列、授权副本映射、向量和姿态结果随 AI 档隔离，恢复时须先核对核心权限和删除记录。
权限快照不匹配时禁止使用，按恢复流程隔离旧档，空库可重新排队。

## 设备接口

下表任务接口使用设备 TLS，仅授权 worker。配对的 mac 设备另用 `jobs.rated` 管理队列，用 `faces.read` 和 `faces.groups` 核对与管理 NAS 人物。

配对 Mac 在「后台任务」使用只读的 `jobs.overview`。传 `{"badge":true}` 只读运行数和失败数。确认当前保护记录后，空请求返回任务页，按返回的 `after` 继续读取，直到值为空。各页的 `policy` 必须一致。每行带画面版本、队列和状态，运行中、已完成和失败的任务有执行记录时显示实际节点。未核验入库的本机评分用照片身份表示原片依赖，等待原片的模块通过 `early` 标明本机是否已请求提前执行。打开总览不会创建推理、领取任务或重置选片倒计时。

配对 Mac 通过 `jobs.control` 提交变更。请求携带这次总览的 `policy`，以及 `queue` 和 `action`。服务器核对设备、保护进度、启用的模块和总览版本。若收到 `stale`、`changed` 或网络错误，请刷新后再核对。成功回执的 `changed` 表示实际修改数。可选的 `frames` 限定 1–100 个画面，省略时操作整个队列。

- `pause` 和 `resume` 可用于 `all`、`gemma`、`pose`、`face` 和 `cluster`。全局、队列和画面分别保存，恢复只撤销对应的暂停。已发出的租约在当前画面完成后停下，聚类暂停时保留检测成果。节点已有的暂停、时段和配额限制照常执行。
- `jobs.overview` 首页的 `routing` 提供已启用模块、计算节点和首选项。用 `jobs.control` 提交 `queue=node`、`action=pause` 或 `resume` 与 `node` 设备 ID 控制接单。指定模块时用 `action=prefer` 与 `node` 设备 ID，传 `null` 恢复自动调度。两者都不接受 `frames`。
- `retry` 只重置已失败的任务，`missing` 补齐已核验且允许分析的缺项。`rerun` 在新结果成功提交前保留旧结果，`cancel` 撤销尚未执行的提前处理或重新分析请求，保留评分和其他触发原因。清除历史 `history` 只隐藏已完成记录。
- 高级操作 `clear` 和 `rebuild` 都要求明确指定画面。前者移除成果并停止该项，后者删除旧成果并安排重新计算。两者都不修改原片和评分。

本机暂停按图库保存。全局暂停期间仍可同步评分和人工修改。单独暂停时，`ratings.sync` 的 `stars` 和 `marks` 分别使用独立进度，只交换星级或收藏、标签等整理记录。NAS 未确认时任务页会明确提示仅本机生效。

隔离验收运行 `sh deploy/test_gemma_pg.sh tasks`，使用临时原片和两个配对计算节点检查暂停、恢复、单项重试、补齐与成果保护。

配对 Mac 通过 `protection.check` 确认 `faceExchange=1` 后自动交换允许使用的人脸记录。设备请求均附当前保护令牌和完整清单游标。仅 Mac 端点可读写特征，Web 人物页使用的分组接口不返回特征。

- `faces.publish` 只接收已核验入库的画面。检查画面版本、模型、像素摘要和双向唯一的人脸框。首次升级保留两端名称和封面，无法唯一关联的成员留待核对。
- `faces.sync` 按整幅画面分页下发检测结果、稳定身份、名称、别名、封面和人工纠错。无变化时保留版本，返回空页。
- 支持 `faceManifest=1` 时，Mac 在本地数据库保存每幅画面的特征摘要和归属摘要。版本有变化时，先用 `manifest=true` 取当前授权范围内的摘要清单，再用 `frames` 每批请求最多 64 个有变化的画面。特征摘要与 `cached` 一致时复用本机特征，只更新归属信息。清单分页和后续读取都核对同一版本。每批与摘要一起提交，完整核对后才清理消失的共享记录，并保留本机独有副本。旧客户端、未完成的旧分页和待确认的离线操作仍走完整同步。
- 人脸管理在配对服务核对完目录和权限后即可读取在线分组。离线特征接收期间只开放浏览，编辑仍遵守原同步限制。头像墙按可见区域追加分页，预览使用按画面和人脸框区分的独立裁剪缓存。
- NAS 后台任务按当前分组快照选取「全部人脸」和「已忽略」各组封面，按成员、画面和人脸框复用 `luma_ai.face_portraits` 的 384 × 384 JPEG。换封面、合并或拆分后移除失效项，只补缺少的封面。生成时遵守分析授权和暂停状态，逐张从核验后的原片或配对 JPEG 裁剪。位图解码使用短时独立进程，仅有 RAW 且无配对 JPEG 的画面暂不生成。
- `faces.portraits` 每次接收最多 4 个成员，核对设备权限、清单、有效画面和人脸框后只读缓存。返回 `cacheOnly=true` 时缺少的封面由后台补齐，人物墙停稳后重试当前可见项。列表或详情断线时自动重试读取，写操作不会自动重放。
- 人物管理的「核对人脸」和任务详情可查看待核对照片及当前检测框。「已核对」仅确认本机这次提醒，保留原始归属与人工记录。画面或相关记录版本变化后可再次提示。
- `faces.apply` 按设备和操作 ID 确认离线操作。恢复连接后先核对权限和清单、同步人工标注，再重放分组操作。收到操作回执及更新页后再清理本机待发记录。每条操作保留最近完整同步的 `head` 作为 `base`，携带原操作毫秒时间 `at` 和已知的时钟偏差 `offset`，仅 `sentAt` 随重试更新。服务端套用评分的时钟校正规则，改名与封面独立裁决。无法裁决的操作返回 `review` 并保留双方记录，后续操作可继续同步。
- 人物管理页的「操作历史与待核对」通过 `faces.groups` 或 Web 分组接口查询 `history`，按 `offset` 和首次返回的 `version` 续页。撤销发送 `action=undo`、历史记录 ID `event` 和同一版本。服务端仅回退这次改变的归属与字段，跳过已迁往别组的人脸，保留后续标注。无法确定归属的新成员另成「待核对」组。历史只保存操作、分组和成员身份，不保存头像、特征向量或人工标注副本。

Gemma 2 · 560 的模型标识包含修订、视觉 token 数、预处理版本和协议版本。校验清单见 [embedding_gemma.py](../Semantic/embedding_gemma.py)。
人体姿态的基础版本是 `pose/Vision-body1-sRGB2560-v1`。v1、v2 由 `backend="mac"` 的节点领取，
v3 由 CUDA 节点领取。[v4](RTMPOSE.md)、Gemma 和人脸支持 Mac 与 Windows CUDA 节点。
领取时声明支持的 jpg、jpeg、png。新版 v4、Gemma 和人脸还可声明 tif、tiff，处理单页 TIFF。RAW 配对 JPG 可分析，
单独的 RAW 及其他不兼容输入不会发给该节点，不消耗尝试次数。
任务按 (profile, frame) 去重。frame 是主文件的 Base64 SHA-256，RAW 配对时再追加点和 JPG 完整摘要。
所有响应均含 state。

| 操作 | 请求字段 | 响应与处理 |
| --- | --- | --- |
| jobs.demand | capabilities、可选 pressure | 上报当前可用模型，按待处理任务选择模型，不领取照片 |
| jobs.check | profile | ready、paused、disabled 或 incompatible，仅供预检，不领取任务、不刷新计算心跳 |
| jobs.claim | profile、可选 extensions（可解码的小写扩展名数组，按实际输入匹配） | leased 返回 profile、frame、lease（随机 UUID）、delay（间隔秒数）。waiting 暂无可领任务，paused 暂停，disabled 尚未启用或快照不匹配，incompatible 版本不兼容，stale 表示输入已变化，服务端读取失败时返回 retry 或 failed |
| jobs.input | profile、lease、offset、可选 encoding | 从 0 开始，ok 默认给出 data（Base64，解码后至多 2 MiB）、size（总字节数）、digest、extension。按实际字节数推进，完整核对摘要等于 frame 最后一段后才解码。配对只传 JPG，否则传主文件 |
| jobs.submit（语义） | profile、lease、vector | Gemma 768 维（3072 字节），小端 Float32 单位向量转 Base64。accepted 表示已保存，授权未变时相同提交重放仍返回 accepted，invalid 表示格式不合格 |
| jobs.submit（姿态） | profile、lease、pose | 严格校验下方字段。accepted 可重放，invalid 拒绝非法格式，stale 拒绝失效租约或同一租约改交其他结果 |
| jobs.submit（人脸） | profile、lease、faces | 正向画面宽高及摘要，最多 64 个候选，含归一化框、眼位、置信度和 512 维单位向量。未检出时 detections 为空数组 |
| jobs.mesh | profile、lease、guide、mesh | 仅按本次 v4 提交获准的引导逐人提交。返回 accepted、stale 或 invalid |
| jobs.fail | profile、lease、reason、可选 pressure | 仅接受 decode、encode、size、digest、interrupted。返回 retry、failed、stale 或 invalid |

`jobs.claim` 可附 `batch`（整数 2 至 4，含首张）。支持该选项的服务端在首个 `leased` 响应中附 `batch` 数组，其中有零到三份独立的同模型租约。后续租约无嵌套数组，`delay` 为 0，整批结束时按首项的 `delay` 等待。若响应不含数组，按旧版单张处理。仅协商成功的节点可在每次 `jobs.submit` 附 `batch=true`。若全局或本模块已手动暂停，`accepted` 还会返回 `paused=true`。保留已提交的结果，未开始的租约逐一用 `jobs.fail` 携带 `reason="interrupted"` 和 `pressure="manual"` 交还。

新版节点在 `batch=4` 基础上附 `pipeline=16`。服务端只在均衡或全速模式下回显 `pipeline`，分别为 4 或 16。未回显时保留旧行为。每次补领前重查 `jobs.demand`，遇到不同模型或临时网格请求时停止续领当前队列。具有直读授权的租约还可包含 `copyKey`，由保护版本和清单修订组成。首次走 TLS 时仍要从零读完，不能带直读回执。后续租约命中已验证的完整字节时，可按新租约提交 `direct` 摘要和大小，服务端照常复核该租约与副本。

Mac 对受限副本在上述退单字段外附 `restricted=true`。新版 Server 不暂停模块，返回 `retry` 和本租约的副本编号 `revision`。Mac 仅在当前会话内短时保存最多 512 个编号，随 `jobs.demand` 和直读 `jobs.claim` 附 `skip` 整数数组。Server 只在本次选副本时过滤，不保存排除清单。旧 Server 按原暂停信号处理，不返回编号。

有可用共享的节点可在 `jobs.claim` 独立附 `direct="smb-v1"`。普通租约的可选 `direct` 对象只含以 `/` 分隔的相对路径 `path` 和文件字节数 `size`。节点在本机核对大小和完整文件的 SHA-256，标准 Base64 摘要必须等于 `frame` 最后一段。直读成功时在 `jobs.submit` 顶层附 `direct` 对象，只传 `digest` 和 `size`，不回传路径。服务端再次核对租约、审批、原片版本、排除、大小和摘要。路径不进入日志。缺少 `direct` 或 SMB 不可用时，走原 `jobs.input` 完整读图后提交，不附 `direct`。同一张不能组合两种来源的字节。临时 `surface.claim` 保持独立。

仅当持有有效租约的节点以 `reason="interrupted"` 交还，并且该模块最近上报的 backend 与负载相符时，
本次暂停才不计入失败上限。Mac 电池和选片分别用 `battery`、`editing`，Windows 全屏游戏用
`game`，节点主动暂停用 `manual`。独立命令行的前台限速与选片让出不同。

协商了 `surfaceSession` 的 v4 另可提交 `focal35` 和 `retained`。提交成功且返回 `cache` 引导列表时，节点用本帧已有推理逐人唯一匹配并通过 `jobs.mesh` 补存原生网格。若 `jobs.submit` 同时返回 `paused=true`，Mac 先取消预读，在授权仍有效时提交当前帧网格，再归还其余租约。不能按下标代选或重新取图。网页临时请求仍走 `surface.submit`。`pose` 仅含 width、height、digest、bodies。宽高是 1 至 2560 的整数。
v3、v4 使用 RGB 摘要，关节格式和 v4 的三维引导字段见 [RTMPOSE.md](RTMPOSE.md)。

对于 v1、v2，digest 是校正方向并转为 sRGB 后的 RGBA 像素 SHA-256，使用标准 Base64 编码，
另由节点在解码前校验文件字节与 frame 的最后一段相符。bodies 为 0 至 64 人，空数组表示本次未检出人体。
各人仅含非空 joints 字典，键为 root、nose 和左右 Shoulder、Elbow、Wrist、Hip、Knee、Ankle
（如 leftShoulder）。各点仅含 x、y、confidence、visibility。x、y 在 0 到 1 内，
置信度大于 0 且不超过 1，达到 0.7 时为 visible，低于时为 unknown。拒收面部特征、姓名、路径、
像素和其他附加字段。观测属于当前画面的模型估计，数组下标不能充当跨版本人物身份。

Windows 请求 `encoding="binary-v1"` 时，新 Server 在 ok 的 JSON 行内回传同名编码、offset 和 length，
用换行后紧跟的 length 个原始字节替代 data。每块至少 1 字节，至多 2 MiB，单块单连接。
旧 Server 忽略该字段时仍读取 Base64。Swift 节点沿用默认格式。每块均重新认证并复核租约和排除策略。

每次领取、读取、提交都核验原片卷、当前成员和版本。服务端决定路径，
不接受节点提供的文件名。输入、提交或失败回报返回 stale 时立即丢弃本次任务内容。
服务端管理查询在同一事务内先调用 `jobs.enabled(db)` 取得权限锁并核对快照，
返回真时才可用 `jobs.VISIBLE` 作为 SQL 子查询。按 `profile=jobs.PROFILE` 限定兼容结果，
每个允许且清单版本仍匹配的副本返回 location、revision、frame、profile 和 vector（bytea）。
先应用本次查询的范围与条件，再按照片身份去重。避免直接读取历史任务行。

共享姿态保存在 `luma_ai` 的独立结果列中。服务端经身份验证后，在同一事务调用
`jobs.pose_for_revision(db, revision)`，传入当前副本的整数版本。它核查权限快照、模块授权、
清单、删除与排除、卷和原片状态。获准时返回 profile、frame、pose，否则返回 None。
分析管理面板只汇总占用和任务状态。新增、重建或提交姿态结果不会发布语义镜像增量。

## 隔离测试

在 deploy 目录以普通用户运行 `sh test_jobs.sh`。依赖与 test_database.sh 相同。
仅用临时 PostgreSQL、回环 TLS 和合成图像。用固定向量代替模型，验证 Python 节点常驻循环
在调度暂停及本机高负载时延迟预热，协议不符时停止，分块中断及提交回包丢失后先交还租约。
另验证连续读取续约、重复分块到期接力、传输中途排除、二进制截断与旧端回退，以及领取后启动游戏或按 Ctrl+C。
Mac 上运行 `LUMA_TEST_WORKER=1 sh test_jobs.sh` 可编译 Swift 节点，用一次新配对检查调度，
并对 Swift 常驻循环运行相同场景。运行 `sh test_web.sh schedule` 可验证 Python 节点持续预检、
停止与重启 Server、撤销后退出、超时接续与 Web 状态，使用回环设备 TLS 和临时 Caddy。
Mac 可额外运行
`LUMA_TEST_RUNTIME="/绝对路径/离线环境" sh test_jobs.sh`，编译临时 Swift 节点并实测分块输入及推理。
同一环境可运行 `LUMA_TEST_PORTABLE="/绝对路径/离线环境" sh test_jobs.sh`，
用显式 CPU 模式跑 Windows 节点的配对、分块、模型推理、损坏输入重试和离线结果检查。
两项环境变量可同时指定。

有 Git 时可运行 `python3 -m unittest -v test_windows_kit` 检查源码套件、覆盖保护和离线诊断。
Windows 系统、DPAPI、CUDA 正反例用替代 SDK 运行。另备可在 Python 隔离模式导入的 Pillow，
执行 `LUMA_TEST_WINDOWS_KIT=1 sh test_jobs.sh`。测试会导出并解开一个临时提交的 ZIP，
从独立目录配对回环设备接口，接手另一节点中断的多块 PNG，核对权限拒绝、解码和提交。
仅以固定向量替代编码，退出并撤销后验证迟到结果无效、原片未变和已有向量仍可同步。

## Web 画面搜索（实验）

需要 NAS 编码文字时，按 [Unraid 说明](luma2/UNRAID.md) 在 `MODELS/gemma-560` 准备已授权的 14 份模型文件，并确保编码器有独占套接字目录。
```sh
docker compose -f compose.yaml -f web.yaml -f gemma.yaml up -d --build
```

构建时需访问依赖源。运行时 CPU 编码器禁网，不能读取原片、数据库或设备凭据。
Web 和设备服务通过私有 Unix 套接字传递查询词，用相同版本的 NAS 结果在 CPU 上做精确相似度排序。
可先选择相册或智能相册。勾选「整句作为画面描述」时，
输入文字不再拆成标签，仍应用现有筛选条件。
覆盖数与「未分析」只统计所选模型。已有向量以图搜图、查看缺口不需要 CPU 编码服务。
点击「未分析」单列缺口，
点击「清除」回到当前范围。查询词仅经已登录的同源 POST 发送，不进 URL、智能相册或 PWA 离线页。
没有计算节点时，已有结果可查，新任务等待。CPU 编码服务失效时普通浏览、评分和原生同步独立运行。

Web 可在内存中复用同一登录会话、同一 PostgreSQL 可见快照和语义版本的候选向量。
每次仍核验授权、严格条件和参考副本，重新计算相似度。登录失效或共享清除后不能继续查询旧结果。
索引不落盘，闲置约 60 秒释放。写入、重新登录或改用另一会话都可能触发重读。

在 `.env` 设置 `LUMA_WEB_VECTOR_CACHE_MIB` 后重建 Web 容器。默认上限 2,048 MiB，
还受物理内存的 1/16 和容器内存硬上限的一半约束。设置为 0 可禁用。
容量不足时每次从数据库分批读取，仍按照片身份去重并精确排序。预算只限制索引，
需额外为结果、预览、数据库和其他进程留出空间。[基准和复测步骤](../Benchmarks/Release/web-semantic.md)。

### 可编辑条件与参考图

输入「2024年2月、四星以上、35至85mm、设备 Sony、排除路径 花絮、逆光」后点搜索，
可编辑解析出的包含、排除与上下限。核对余下描述后再点搜索。包含项默认同时满足，
「文件名 A 或 文件名 B」切换为任一。排除始终生效，字段未知无法满足严格条件。
只查元数据无需启用模型。智能相册沿用已应用的严格条件，按可见范围动态重算。

点「以当前照片搜相似」使用该版本的已授权索引。临时截图只在 Mac 本机编码，Web 不接收截图。

配对 Mac 通过 `semantic.search` 提交带版本的模型标识、维度、归一化查询向量，以及已通过严格条件的清单版本。设备服务核对授权后返回照片身份、画面版本、相似度和覆盖情况。Mac 在本机合并未同步结果。只有本机无法编码文字且 `semantic.encoder` 确认版本兼容后，Mac 才以 `semantic.encode` 提交当前文字并取回向量。临时截图无法编码时直接提示。

## Mac 离线索引（实验）

Luma 2 配对后自动交换获准的 Gemma 向量。参见[本机模型管理](../docs/models.md)。模型权重由用户在本机准备。

## 双端隔离验证

在 macOS 使用 `LUMA_TEST_RUNTIME="/绝对路径/可信环境" sh test_web.sh semantic`。
依赖 test_web.sh 的本地工具和已备妥的 Gemma 环境。测试确认设备接口拒绝下载模型文件。
使用临时 PostgreSQL、回环设备服务、Caddy、CPU 节点和合成纯色图。
节点退出后核对 Web 中文排序、分页与严格条件，关闭 Caddy 后同步，关闭设备服务后让
Swift 进程从无原片的目录冷启动，核对同一排序、严格元数据条件、图库参考、临时截图、缺口和离线计数。
这是功能验证，未测 Linux 容器、目标 NAS 性能或真实图库精度。Web 每次精确检索均须扫描候选向量。

### 只停 Caddy（#66）

在 macOS 上按 [Web 隔离测试](README.md#web-开发与隔离验收) 准备 Python 3.12 和命令行工具。
仅在测试虚拟环境加装 `impacket==0.13.0`。在 deploy 目录运行 `sh test_web.sh outage-core`。
脚本使用临时主目录、独立数据库、回环端口和合成照片。无需模型，不安装根证书，不挂载共享。

1. 确认 macOS 默认不信任临时 Web 证书链。每次用无窗口的全新 WebKit 会话，只对本次回环站点用测试 CA 校验证书。
   提交登录表单，确认网格显示红图。Swift 客户端直连设备接口同步一张照片。
2. 只停止临时 Caddy。新 WebKit 会话无法连接。用已登录的 HTTP 客户端确认图库 API、缩略图、预览、全尺寸图和图库 WebSocket 都拒绝连接。
   带有效 Web 会话的请求也无法经设备接口打开页面或上述入口。
3. 计算节点交还红图任务，Swift Worker 接手。重复交还、用旧租约读取或迟到提交均被拒绝。
   Swift 写入蓝图和 XMP，Python 通过回环 SMB2 独占上传并回读。待核验时扫描两次，蓝图仍不入队。
   Swift 核验整组后再发布已核验记录，校对两份文件的 SHA-256 与本机源文件。
   Windows 节点程序领取蓝图任务。两端都通过设备 TLS 获取输入、核对摘要、解码并提交，编码器用两组不同的固定单位向量代替。
   重新排队不重复派发。Mac 沿用原进度增量同步，离线按文件名搜到蓝图。
4. 再次确认 Web 不可达，按原配置重启 Caddy。新 WebKit 会话登录后显示两张图。
   原会话恢复预览，给红图评四星后收到与图库版本一致的 WebSocket 通知。
   分析管理显示两个节点各完成一项。分别用两张图作参考，覆盖均为两张，参考图自身排第一。

如需独立验证真实编码器，可运行 `LUMA_TEST_RUNTIME="/绝对路径/可信环境" sh test_web.sh outage`。
可信环境须含已核验的 `.venv` 和 `model`。此模式在蓝图核验后一起排队，两个节点各处理一张，
Mac 同步语义索引并在本地搜“红色画面”，应先命中红图再命中蓝图。

#### macOS 已挂载的 SMB 测试目录

另有显式选项让 Swift 的 `StagedGroup` 直接在已挂载的 SMB 上独占创建、回读并核验蓝图和 XMP。
临时 Server 只扫描新建的 `outage-core` 子目录。Python 预先写入合成红图，核对两张图和记录，
不转送 Swift 的文件。此模式不需要 impacket。服务、CA、预览、Mac 原片及数据库仍在本机隔离目录。

SMB 上新建的红图可能在最初两次扫描后仍未出现在图库。打开 WebKit 前先读取已登录的图库 API。
若图库在线但为空，间隔 200 毫秒再扫，最多 20 轮。只等待初始红图，传输后的核验和恢复不重试。

在 deploy 目录执行。下例的父目录须已获准存放测试文件。按实际挂载填写主机和共享名，不含用户名或口令。

```sh
python3 -m unittest -v test_smb_scratch
share='test.local/media'
python3 smb_scratch.py prepare /Volumes/media/test "$share"
```

`prepare` 检查挂载类型、主机与共享、挂载用户及路径，独占创建随机隐藏目录和 `.luma-owner`。
依次输出测试目录和随机标记。先到 NAS 核对同一路径的标记内容，再将两行分别填入下方变量。
不传 `--mounted-smb` 时始终使用回环 SMB2。已用过的目录、符号链接或标记不符都会中止测试。

```sh
scratch='/Volumes/media/test/.luma-smb-替换成实际目录名后缀'
nonce='替换成第二行'
sh test_web.sh outage-core --mounted-smb "$scratch" "$share" "$nonce"
```

成功后核对 NAS 上 `outage-core/` 内四个文件的 SHA-256 和测试输出。确认后用末行
`cleanup-outage` 后的摘要清理本次测试。清理先核验归属、文件名、文件身份和内容，逐个移除已知文件及空目录。
发现额外条目或内容变化时保留现场。中断后请先核查现场，另建测试目录重试。

```sh
digest='替换成清理摘要'
python3 smb_scratch.py cleanup-outage "$scratch" "$share" "$nonce" "$digest"
```

**实测范围**。在 Mac 上用临时 PostgreSQL、设备接口、Caddy 和 WKWebView 分别跑通回环 SMB2
与挂载的 Unraid SMB 共享。挂载测试中红图多等一轮扫描才就绪。停机期间 Swift 直接传输并回读，
恢复后两张合成图都可检索。Unraid 侧独立比对两张 JPG、XMP 和已核验记录，四项 SHA-256 全部一致。
清理后在 Mac 和 Unraid 两侧都确认测试目录已消失。

这轮停启测试的两端节点程序都在 Mac 上运行，均提交固定向量。另一次 Windows 直连 Unraid 的历史
实测未启动 Caddy，Windows 向设备端口发出的页面、登录 API、预览和 WebSocket 升级请求均未收到 HTTP 响应，
随后仍能使用已配对的设备接口。

#### Caddy 停启与 Windows 联合实测

2026-12-20 UTC，在 `ab2107f` 上完成一次联合演练。Mac 运行临时 Server、PostgreSQL 16.2 和 Caddy，
未安装测试根证书。Swift 直接使用 Unraid 的 SMB 共享。Windows 11 x64 在普通 PowerShell 中运行
Python 3.10.7，两端均已核对三文件测试包 `live66.zip`。第一次未取得票据便超时，第二次因远程输入中断而退出，
两次均未完成配对。第三次通过 1 项测试，全程 66.225 秒。

- 16:18:09 只停止临时 Caddy。新建的无缓存 WebKit 会话、图库 API、三种预览和 WebSocket 均被拒绝。
  Swift 接手并提交红图任务，直接写入、回读和核验蓝图与 XMP。待核验时蓝图未入队。
- Windows 直连 Mac 的临时设备入口，重放邀请被拒，HTTP 请求未收到响应。节点核验 653 字节蓝图、提交固定向量，
  确认无后续任务并模拟游戏暂停，Mac 主动关闭临时入口。Swift 沿用原进度增量同步，本机离线搜索命中蓝图。
- 16:19:08 重启 Caddy。图库 API 和新 WebKit 会话都显示 `red.jpg` 和 `blue.jpg`。原会话能读取红图的三种预览，
  将红图评为四星后，WebSocket 通知与更新后的图库版本一致。管理面板显示 Mac、Windows 各完成一项。
  分别用两张图作参考，查询覆盖均为两张，参考图自身均排第一。

Mac 与 Unraid 核对两张 JPG、XMP 和传输记录，四项 SHA-256 一致。三轮测试目录均已逐轮清理。
WebKit 通过 Mac 回环地址访问，局域网连接覆盖 Windows 设备协议和 SMB。本轮只用合成样本和固定向量，
未运行模型，也未测查询延迟或其他设备的浏览器。合入新版 Windows 节点后，在 `06eba99` 上复测了回环场景和调度逻辑。

#### 在同一次停机期间接入一台 Windows 测试机

`sh test_web.sh outage-core --windows-loopback` 用独立 Python 进程在回环地址预演。
默认的 `outage-core` 不开启额外设备端口。两种模式都可配合 `--mounted-smb` 使用。
在 deploy 目录运行 `python3 -m unittest -v test_outage_peer` 可单独检查选项、来源限制和超时关闭。

实机模式需要同一私有 IPv4 /24 中的两台测试机和私密终端。测试仅使用本次新生成的合成照片。
把同一提交的 `device_client.py`、`windows_worker.py`、`outage_windows.py` 放入 Windows 上新的空目录，
核对三份文件的 SHA-256。Python 3.10 即可，无需安装依赖或导入模型。
在 Mac 的 deploy 目录填入两端实际 IPv4 地址，再执行下面的命令。
使用已挂载的 SMB 时按上节准备**全新**目录并核对标记。使用回环 SMB2 时省略整组 `--mounted-smb` 参数。

```sh
sh test_web.sh outage-core --mounted-smb "$scratch" "$share" "$nonce" --windows "$mac" "$windows"
```

只停止临时 Caddy。Web 和无缓存的 WKWebView 仍使用 Mac 回环地址，不会开放局域网 Web 服务。
Swift 完成回读且蓝图入队后，Mac 会显示临时高端口，等待回车。
先在 Windows 的三文件目录中用 PowerShell 运行以下命令，其中 `$mac` 和 `$port` 分别为 Mac 的私网地址和提示的端口。

```powershell
python -I -S -B .\outage_windows.py --mac $mac $port
```

Windows 出现输入提示后，在 Mac 按回车。Mac 只在本机终端显示一次 136 位十六进制票据，
包含设备证书指纹、一次性计算节点邀请和输入校验码。直接在 Windows 隐藏输入提示中输入。
不要把票据写入命令、文件或日志，不要录制终端。配对凭证仅保存在进程内。
设备入口只绑定指定的 Mac 地址，在 TLS 握手前筛选指定来源，复用临时设备身份、数据库及设备协议处理程序。
本次窗口最多开放 5 分钟，最多接受 32 次连接，完成即关闭。无需修改防火墙、根证书或系统服务。

Windows 确认重放邀请被拒绝，设备端口不返回网页、图库 API、预览或 WebSocket。
它只接收已知蓝图的任务，核验 653 字节 JPEG 的 SHA-256，提交固定向量，确认无后续任务，再模拟游戏暂停。
应看到 `PASS replay=unauthorized http=refused blue=653 accepted waiting paused`。
Mac 核对 Windows 节点已完成一项且已报告暂停，关闭临时入口，再检查增量同步、本地搜索、Web 停机和重启。
用真实共享时还需按上节比对摘要并清理。这个场景只验证任务、传输及服务隔离，不衡量模型精度或 GPU 性能。

## 分析管理（#64）

重新构建 server、web、archives 并更新计算节点。首次启用前先核对 AI 排除和模型使用权。
在 NAS 上按本文开头的命令显式启用所需模块。
请等待新版计算节点报告能力后再指定节点。对同一 Gemma 版本重复入队会保留已完成结果、暂停状态和调度设置。

Web「任务 → NAS 分析与派单 → 分析模块」提供 Gemma、人体姿态和人脸识别。切换模块只核对进度和能力，
不会触发排队。每个模块独立设置暂停、采样、时段、优先范围和节点。同一节点可分别报告多种能力，
其中一个模块的心跳不会维持另一个模块的在线状态。姿态任务未检出人体也计为已完成。
本机独立任务、Mac 人物候选和人工纠正不受这里的清理、节点选择或时段控制。
本机四个模块的依赖、范围、覆盖与重试见 [Mac 模块管理](../README.md#本机模块与范围)。

### 优先分析新照片

1. 登录 Web，打开「任务 → NAS 分析与派单」，选定模块和范围。勾选照片后打开任务，默认范围为「所选照片」。
   「筛选」中的「查看当前照片索引」和「查看本页分析」沿用当前语义模型。也可先点「未分析」查看该模型的缺口。
   打开面板和刷新进度都只读取状态。
2. 逐张核对照片、状态、领取节点和原片传输进度。列表按所选副本显示，相同画面版本可共用计算结果。
   AI 排除的副本标为「未获准分析」。全部队列和文件夹仅显示已入队项的完成进度。
3. 在「本次派给」保留自动，或指定一个在线且兼容的计算节点。点「派发」，核对模块、数量和整张原片的发送范围。
   只有未排队和等待领取的获准照片会提交，等待项的原指定随本次选择更新。领取中的任务和已有结果保持不变。
   节点离线时可在 Server 自动排队。指定任务会等待该节点恢复，也可在领取前重新派发为自动。
   浏览器或 NAS 离线时无法提交，重连后请先刷新进度。面板仅在所选范围有任务等待或处理时自动刷新。

全库 Gemma 自动排队默认关闭。已评分照片的自动任务只需对应模块的有效批准。共享清理后应重新核对权限。
若恢复的分析快照与主库权限不匹配，先按 [归档与恢复](ARCHIVES.md) 隔离旧档。

### 在「照片转白模」中分析单张照片

已有网格直接读取。需要新分析时，保留自动或指定支持 SAM 的 Mac、[Windows 节点](WINDOWS_DESKTOP.md)，
点「分析当前照片」，确认发送整图。仅当本次新排队、仅有一个可选人物、目标与授权未变化且页面仍可见时，
才会按本次确认自动请求新网格。自动模式优先回到原设备。切人或重新打开时，若无已存网格，需另行确认整图发送。

先同步升级 Server 和 Web。`GET /api/people/{revision}?pose=1` 的 `poseProfile` 标记实际用于生成人物列表的结果版本。
旧服务若缺少该字段，面板会提示更新服务端。只有 v4 的有效人物列表能进入网格预览。历史投影不能替代 SAM 网格。
单张状态返回 `canStart3d: true` 时，可用 `action=start3d` 在同一事务中登记副本并请求三维分析。
已有授权副本用 `action=enqueue3d` 追加或重试。两者都须带 `module=pose`、原报告的 `profile`、`policy` 与仅含当前版本的 `revisions`。
仅本次新增或重排 v4 的提交响应会在顶层返回 `queued3d: true`。自动预览还要求同一响应的 `pose3d.state` 为 `waiting` 或 `active`。查询进度或复用任务均不能授权再次传图。已存的当前人物网格仍可直接读取。
首次直接请求保留一条供授权复核的 v1 记录，`reason=windows-only` 且尝试次数为零。服务端不把它发给 Mac，
统计、暂停、重试、清理和重建均以实际的 v4 为主任务。旧服务端无法识别该标记，禁止与新版 Web 混用。

### 调度与队列管理

- 在启动计算节点前，可先选择「仅采样 20 次」。按模块累计新发出的租约，交还、失败和超时也占一次，达到上限暂停。
  查看成功样本和输入格式后，点「应用并取消采样上限」继续。暂停、非运行时段或负载过高均不发新租约。
  时段用 UTC 整点、左闭右开，可跨午夜，相同表示全天。已发出的任务允许完成。
- 点击「刷新进度」查看节点快照。「模块偏好」只影响自动分配。最近 45 秒内报告能力、尝试领取或成功读取任务输入视为在线。
  查授权、配对、预检不算心跳。进程刚退出时可能仍显示在线，长时间推理中也可能暂时显示离线，租约独立计时。
  只能指定在线且兼容的节点，指定只保留它能处理的格式，例如只读 JPEG 和 PNG 的节点会让出 RAW。
  节点离线、报告不兼容、报告游戏或电池暂停、被撤销后，其余兼容节点可接手。原节点恢复可用时恢复指定，
  单独修改模式、时段或采样会保留原指定。可在面板选择「自动选择兼容节点」并保存，取消原指定。
  配置请求省略 node 时保留当前指定，传 null 取消，传节点 ID 时重新核对在线状态和兼容性。
- 计算节点每批或每次单张领取的间隔为节能 2 秒、均衡 0.25 秒（默认）、全速 0 秒。Mac 的 run 和 serve 遇到电池供电暂停，
  独立命令行已预热时若 Luma 在前台，领取的任务间隔延长至 3 秒。Windows 检测到全屏 Direct3D 游戏时暂停，
  不能涵盖所有无边框窗口。两端已进入编码的任务可完成。
  NAS 的 Linux PSI 显示最近 10 秒有任务等待 I/O 的占比达到 20% 时暂停，未提供 PSI 时显示未知。
  只传负载类别，不传进程列表。暂停的常驻节点每 15 秒重查，隔离测试用 once 除外。
- 先完成 NAS 清单、元数据和指纹核验，再处理手动优先的当前页、当前照片或文件夹。显式排队或自动增加任务时，
  自动分析按新评分、历史评分、全库语义补齐的顺序处理。提前执行仍须满足原片、授权、暂停与节点条件。
  同级先处理较早入队的任务。「优先已入队项」追加优先范围。「取消范围优先」只取消本范围的优先，
  要清空所有可见优先项可先选「全部已排队画面」。
- 范围操作按已排队的画面版本去重，同一画面在其他目录的获准副本也会受影响。
  暂停范围阻止继续领取。重试恢复达到次数上限的失败项，或再尝试一次失败的 SAM 网格补交。重建移除所选模块结果并重新开放任务。
  清理移除所选模块结果并暂停该批，需显式恢复范围。重建和清理均使相关租约失效。
  清理还更新共享权限快照以隔离旧档。各模块在途任务都需重新领取，保留其他模块的已完成结果和队列。
  语义镜像需按新权限重新同步。Mac 镜像重连同步后生效，
  离线副本和独立生成的本机向量无法远程擦除。需要禁止访问时使用 AI 排除文件夹。

### 逐项复核失败画面（#78）

在 Web「任务」选择任务范围，可按文件夹、所选照片、当前页或当前照片缩小范围。每次最多列出 100 个失败画面及原因。点「查看照片」按当前版本打开 NAS 浏览预览，损坏或已变化的照片可能无法预览。排查原因后点「仅重试此画面」，仅向 Server 提交这个版本，随后重新核对所选范围。重试只重新排队，成功与否请等节点处理后刷新进度。过期版本不会扩展为整目录重试。Mac 的人物和角色工作台使用本机证据，Web 不接收这些样本。

### 待确认工作台与评测接口（#78、#90）

仅允许登录管理员经 Caddy 同源 POST JSON 到 `/api/analysis`。设备令牌不能使用管理接口。
计算节点仍只用设备 TLS，领取时可带 backend（mac、cpu、cuda）和 pressure（battery、foreground、game 或空串）。
返回 paused 表示暂不领取，leased 随附 delay（本项结束后休眠的秒数）。旧节点需更新才能响应节流。

- `{"action":"status"}` 默认查询语义索引。用 `{"action":"status","module":"pose"}` 查询人体姿态。
  修改请求必须带上次返回的 profile。若同时给出 module，二者必须匹配。
  返回 state、profile、schedule、nodes、total、waiting、active、completed、
  held、failures（按原因计数）和 failed（最多 100 个失败画面，各含 revision 字符串、location、frame、reason）。
  仅可见符合当前批准快照、当前清单和画面版本的已排队项。可传 folder（相对目录，含子目录）或
  revisions（1 至 100 个 Web 照片 revision 字符串）缩小范围。state 为 disabled 时禁止推断覆盖。
  独立的 ingest 字段始终报告全库入库状态，含 state、interval（秒）、上次自动排队结果 enqueue、
  nextCheck、lastSuccess（Unix 秒）、checked 及最近一轮成功的 ready、settling、transferring 组数。
- 以 revisions 核对范围时，另返回 eligible（获准画面数）、missing（尚未入队的画面数）。
  total 始终为已入队数，覆盖分母用 eligible。确认后提交
  `{"action":"enqueue","profile":"上次返回的版本","policy":"上次返回的权限版本","revisions":["123"]}`。
  仅接受 1 至 100 项，禁止同时给 folder。权限版本 policy 为字符串，其他修改也可带上它进行核对。
  NAS 卷离线返回 offline，任一版本已失效或权限版本不符返回 stale，均不执行这次操作。
  AI 排除的副本即使仍可正常浏览，也不会加入任一分析队列。
- 重试用 `{"action":"retry","profile":"上次返回的版本","revisions":["123"]}`。
  按返回状态刷新，不得把失效的 revision 扩大到整个目录。其他范围操作为 focus、unfocus、hold、resume、rebuild、clear，
  均要求 profile 和显式范围，folder 为点号表示整个模块。configure 修改全模块设置，使用 mode
  （paused、eco、balanced、full）、start 和 end（0 至 23）、node（节点 id 或 null）及可选 sample（1 至 1000）。
  管理操作不写评分、原片和人工绑定。Luma 2 的共享任务失败原因可在「后台任务 → 待处理」核对。
  「重试未分析项」重新核对本机队列、跳过已有向量，不提供逐条 NAS 任务权限。
- 所选范围及各节点返回成功耗时样本数 samples、平均秒数 secondsPerFrame 和有效结果字节 resultBytes。
  语义模块保留等值的 vectorBytes，姿态模块统计紧凑 JSON 字节，不计 PostgreSQL 开销。
  只对仍有效且记录了耗时的成功任务计算平均值，从发租约到接收结果，含输入传输。
  姿态模块返回等待项中在该范围缺少兼容格式的画面数 unsupported。
  等待数扣除不支持的格式后乘以均值，只估计串行处理时间，未计模型启动、失败、节流、暂停和并行度，不能替代实测 P95。
- 各节点的 transferred 和 inputBytes 是所选范围内有效租约的连续已读字节与总输入字节，
  面板刷新时可查看。重复块只计一次。服务端读完不代表节点已收到或已成功编码，任务退出活动状态后移出本项统计。
- `{"action":"storage"}` 按需统计 NAS 全站预览缓存 thumb、preview，以及最近备份统计 checked
  （Unix 秒）、core、ai、backupBytes。备份服务仅发布占用汇总，Web 无备份挂载。缺少记录时为 null。
  都是文件字节数，未计文件系统分配开销、数据库、模型或各设备离线缓存。

运行 `sh test_web.sh schedule` 在隔离库验证 Caddy、设备 TLS、采样、限流、权限失效、清理和占用。
另运行 `sh test_web.sh scope` 验证新照片覆盖、入队与优先、同画面副本排除、离线和清理后重新授权。
有本地 Playwright 与配套 WebKit 时，可用 `LUMA_TEST_SCOPE_WEBKIT=1 sh test_web.sh scope`，
额外在手机和平板触控视口通过临时 Caddy 登录、取消、确认并刷新。测试使用临时数据库和合成图片，
仅此浏览器上下文忽略回环站点证书错误并阻止访问其他来源，计算节点用固定向量验证任务流程。
负载信号用任务字段与临时 PSI 样本注入。Mac 上运行 `LUMA_TEST_WORKER_LOOP=1 sh test_web.sh schedule`
还会编译 Swift 节点循环，用固定向量和空姿态结果验证两种模块在读取前、分块间和编码前切换电池，
恢复供电后继续覆盖。另用 `node --test gallery.test.cjs offline.test.cjs` 验证面板交互。

[Windows 11 节点实测](https://github.com/SakurazukaKen/luma/issues/64#issuecomment-7890057951)使用新版测试包运行两次。
系统查询返回 `fullScreenGame=false`。分别在已读取 0、2,097,152 和 3,147,060 字节时注入游戏信号，
节点三次交还租约。忙时不预热、不领取任务，恢复后成功提交一项。
这组测试验证了软件的暂停和恢复机制，未运行真实游戏、切换 Mac 电源或对 NAS 施加磁盘负载。

运行 `sh test_web.sh modules` 验证两个模块独立授权、混合节点和租约、结果校验、无人体、文件格式、
领取后撤销、排除、恢复、清理以及语义镜像隔离。可选 `LUMA_TEST_MODULE_BROWSER=webkit` 或
`LUMA_TEST_MODULE_BROWSER=chromium`，用本地 Playwright 验证手机和平板切换模块、优先分析和采样。
`sh test_archives.sh` 验证两种队列恢复后均处于隔离状态。以上均使用合成数据，未评测姿态准确率。
