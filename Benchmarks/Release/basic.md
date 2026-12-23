# Mac 单批基础建库与重开查询（#90）

[独立入口](basic.py)对同一批 JPEG 串行建库，直到[原生查询](Basic.swift)可以逐张读回照片信息、语义向量、人脸和二维关节。千张计时目标为 900 秒。只验证查得到哪些结果，不判断人脸或姿势是否正确。实测机型与指定设备不符时，仍需在目标机复测。

## 先用合成图核对入口

使用 Apple 芯片 Mac、macOS 14+、APFS、系统 `sandbox-exec`、Swift 命令行工具和可信的 Python 3.11+ 环境。用于启动脚本的环境需安装 Pillow，允许在同一 APFS 卷的用户临时目录内创建克隆。保留至少 16 GiB 可用空间。命令均在 `Benchmarks/Release` 下执行，使用 `-I` 隔离解释器、`-B` 禁写字节码。

```sh
python3 -IB basic.py --check-synthetic
python3 -B -m unittest -v test_cache test_basic basic_scenario
python3 -IB basic.py --synthetic
```

第一条只验证合成文件与克隆，不编译或推理。第二条含一次合成集成测试。第三条单独复跑并打印一行 JSON。合成测试使用 20 张灰阶渐变 JPEG，画面相同，机型字段不同。无需外部权重。仅合成模式在临时目录用四个占位文件满足人脸入口的就绪检查，不会启动真实人脸模型。语义和人脸用[合成进程](basic_fixture.py)按生产协议返回单位向量和空人脸列表，姿势与摄影分析实际调用 Vision。即使所有画面都没有人脸和人体，重开时也应有 20 份检测记录。

## 使用已核准的离线环境

以下命令需要本机已准备且可信的 [#28 语义环境](../Search/README.md#本机图文向量实测)和 [#29 人脸环境](../Faces/README.md#准备模型)。仅在模型、许可及依赖已核准的设备运行，不下载、不切换版本、不访问 NAS。

- 当前账户的 `~/Library/Application Support/` 下，语义沿用 `LumaAcceptance/semantic-28/model` 的六份 [SigLIP 2 Base 224](../Search/semantic.py) 文件，固定为 768 维。人脸从 `LumaModels/face-v2/mac/model` 读取 [SCRFD-10GF 与 LVFace-B Glint360K](../Faces/detector.py) 两份权重和两份许可说明。按各自 SHA-256 清单核对。两套人脸权重只供非商业研究，另行取得，不随程序分发。
- 每个 `model/` 的同级目录各有独立的 `.venv`。只允许 `.venv/bin/python` 指向本次已审核的 `~/.local/share/uv/python/cpython-3.11.13-macos-aarch64-none/bin/python3.11`，可经同级的 `cpython-3.11-macos-aarch64-none` 别名。人脸环境使用 Python 3.11、NumPy 1.26.4、OpenCV headless 4.11.0.86、ONNX Runtime 1.22.1 和 Pillow 13.0.0。启动时按正式脚本核对依赖。此约束只适用于本次复测环境。
- 先执行预检，再用同一批 20 张合成图实跑完整依赖。两个命令的核验和分析进程均无权打开实拍清单与照片。

```sh
python3 -IB basic.py --check-runtime
python3 -IB basic.py --synthetic-runtime
```

`--check-runtime` 核对解释器路径、固定权重与许可文件，完成合成样本克隆和前后复核。它跳过 Swift 编译、模型加载、推理和建库，不计时。预检成功应返回 `preflight=true`、`verifiedBeforeAndAfter=20`。需使用第二条命令确认实际 Python 依赖、模型运行和查询。两种预检都不会接收实拍参数。

千张实测仅限已核实授权和 AI 排除范围的 [#27 本机独立验收副本](../README.md#本地授权副本回放)。人工确认 `manifest.json`、`verification.json` 和 `mac/` 下 1,000 份 JPEG 均来自同一次冻结样本。每个照片组一份文件，授权字段均为 `owner-local-only`。禁止使用工作图库或生产原片。核验通过后单独执行下列命令，期间保持样本、模型和代码不变。

```sh
python3 -IB basic.py --owner-local-only
```

### 固定复测版本

在仓库根目录导出含构建 41 改动的已审核提交，记录该提交号及实际机型、系统、Python 和 Swift 版本。示例使用当前已提交的源码，不需要安装应用或整个部署目录。

```sh
set -eu
umask 077
revision=$(git rev-parse --verify HEAD)
p=$(mktemp -d /private/tmp/luma90-archive.XXXXXXXX)
mkdir "$p/src" "$p/home" "$p/tmp"
git archive "$revision" -- Sources Semantic/encoder.py Semantic/faces.py \
    Benchmarks/Search/semantic.py Benchmarks/Search/vectors.py Benchmarks/Faces/detector.py \
    Benchmarks/Release/Basic.swift Benchmarks/Release/basic.py Benchmarks/Release/basic_fixture.py \
    Benchmarks/Release/cache.py Benchmarks/Release/cache_sample.py > "$p/source.tar"
tar xf "$p/source.tar" -C "$p/src"
python_exe=$(command -v python3)
cd "$p/src/Benchmarks/Release"
/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$p/home" CFFIXED_USER_HOME="$p/home" \
    TMPDIR="$p/tmp/" LANG=en_US.UTF-8 "$python_exe" -IB basic.py --check-synthetic
```

这份最小归档包含 `Sources/Edition.swift`，供独立入口解析临时 HOME。其余复测命令只需替换最后一个选项。运行测试套件另需归档 `test_basic.py`、`test_cache.py` 和 `basic_scenario.py`。核验时从当前账户信息取得固定验收目录，更改临时 HOME 不能指定其他样本。外层归档目录由调用方保管，内层的样本克隆和测量数据库由脚本清理。

### 隔离与清理

- 不接受输入路径。复用[样本核验](cache_sample.py)，检查清单数量、唯一键、路径、照片组、SHA-256 和文件身份。逐层打开目录，拒绝照片或权重的符号链接、硬链接及跨卷克隆。仅从已核验的描述符创建新 inode。读取可能更新访问时间，故按文件身份、权限、链接数、大小及纳秒级修改与状态变化时间复核，读后再核对目录项。每份 JPEG ≤128 MiB、≤8,000 万像素。临时照片统一使用数字命名，文件内仍保留原有图像及拍摄信息。
- 编译、核验和测量进程分别使用禁网沙箱，写入限于各自的临时目录和空设备。实际分析进程只从克隆读取照片与权重，无权打开源清单或原照片目录。写入使用本轮独立的 HOME、CFFIXED_USER_HOME、TMPDIR。关闭 core dump，低优先级、磁盘节流、单任务串行，BLAS 限 1 线程。PyTorch 保留产品实现的 2 个 CPU 线程，MPS 可用时按产品逻辑启用。OpenCV 单线程。
- 编译排除 `Sources/main.swift`。系统拒绝嵌套不同的沙箱配置，因此仅在临时编译副本中将 `OfflineEncoder` 的禁网配置替换为与外层相同的更严格配置。临时启动脚本为子进程补齐三个隔离目录和线程限制。固定调用仓库内编码脚本。没有启动应用、后台分析队列、Lightroom、共享服务或钥匙串流程。
- 结束时复查清单、源副本、匿名克隆和权重。复核失败、任一分析失败、重开不完整或报告含未知字段都拒绝输出成绩。失败时只输出固定类别。编译限 10 分钟，测量限 40 分钟，结束复核限 5 分钟。正常结束、常规错误或中断后删除本轮临时目录。若发生断电、强杀或文件系统故障，请先核实遗留目录归属。不要批量清理其他进程的目录。

## 统计口径

`elapsedSeconds` 从扫描前建立空 SQLite 开始，计到关闭并重新打开数据库、完成全批查询和逐项校验。包括一次模型进程冷启动、生产脚本的再次校验和预热、重复解码、写入与编码进程退出。编译、制作合成图、准备克隆和外围输入复核在计时外。系统文件缓存未清空。仅千张授权模式回填 `basicSeconds`，两个合成模式均为 null。所有模式均保留 `target=false`。

| 阶段 | 内容 |
|---|---|
| `metadata` | `LocalIndex.read(catalog:nil)` 扫描，`Shot.identified` 逐项核对摘要、提取拍摄信息，`Ratings.index` 写入并执行生命周期核对 |
| `semantic` | `LocalAnalysis.run` 生成归一化 768 维向量，按相同分析画面复用 |
| `face` | 同一入口执行 SCRFD-10GF 检测和 LVFace-B 512 维特征提取，重开时核验检测框和向量，不做身份聚类 |
| `pose` | 同一入口执行 Vision 二维人体、脸部关键点和摄影测量，未做三维拟合 |
| `query` | 重开两库，对照每组落盘证据，在同一范围以首张照片为参考执行全量排序，检查所有向量范数、人脸与姿势的画面版本、摄影结果和关节坐标 |

分析输入是经摘要核验、方向校正、长边最多 2,560 像素的 sRGB 画面。用 `coverage` 核对四类结果均覆盖本次照片组。`withCapture` 统计至少有一项拍摄字段的照片组，`withFaces`、`withBodies`、`withJoints` 统计至少有一项对应检出的照片组。`faces`、`bodies`、`joints` 为检出总数。未检出保留空记录。未测人工质量、端到端界面 P95、网络、GPU 峰值或授权之外的其他规模。

`seconds` 是各阶段墙钟秒数，`cpuSeconds` 与 `childCPUSeconds` 分计 Swift 和已退出子进程的 CPU 秒。`peakRSSBytes` 和 `childPeakRSSBytes` 是截至各阶段末的主进程及已退出子进程累计峰值，两列不能相加。阶段 `indexBytes` 计写入已合并后的分析 SQLite 主文件，阶段差值表示文件净增长，不能再将逐人特征全量叠加到索引总长。`databaseBytes` 另计照片信息和评分 SQLite 主文件，`modelBytes` 只计所核验的模型文件及随附人脸许可。`inputBytes` 为 JPEG 文件总长。全部为逻辑字节，不计 APFS 共享块、Python 环境、系统模型、缓存、备份和临时峰值。

[返回首期压力与发布检查](README.md#目标设备验收)
