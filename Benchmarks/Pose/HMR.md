# CameraHMR、SAM 3D Body 与 Luma 白模实拍验证

## 选型结论

选用 **RTMPose-m 保留二维观测，SAM 3D Body ViT-H 补充相机相对深度**，通过独立 v4 入口试用。建议保持主动启用。现有 v1/v2、历史摘要、原始素体与默认行为保持原状。版本、依赖、权重校验和启停方法见[接入说明](../../deploy/RTMPOSE.md)。

[CameraHMR](https://camerahmr.is.tue.mpg.de/) 的 HumanFoV 和透视相机拟合有助于处理焦距变化。其[公开许可](https://camerahmr.is.tue.mpg.de/license.html)限定个人、不可转让的非商业科研、教育或艺术用途，对复制和分发有额外限制。本次没有取得额外许可，没有下载或运行 CameraHMR，以下两者的直接对照来自公开论文。

[SAM 3D Body 论文](https://arxiv.org/html/2602.15989v1)表 2 的 MPJPE 以毫米计，越低越好。训练数据、人体模型与评测对齐方式存在差异。

| 论文模型 | 3DPW | EMDB | RICH |
| --- | ---: | ---: | ---: |
| CameraHMR | 56.0 | 70.3 | 55.7 |
| SAM 3D Body ViT-H | 54.8 | 62.9 | 55.0 |
| SAM 3D Body DINOv3 | 54.8 | 61.7 | 53.7 |

同文表 5 中，3DB 的身体 aPCK 在下身被截断、多人重叠、背面或侧面三项为 61.95、70.82、76.27，CameraHMR 为 39.27、53.11、59.69。该表汇报的是作者的 3DB，不能据此承诺本项目 ONNX 转换版、特定服装或持物手指的表现。

选择 ViT-H 的工程原因是可以在两端使用同一份可核验的[公开 ONNX 转换](https://huggingface.co/gok11/sam-3d-body-onnx/tree/d7a99c031fb335b86c0b29e1a44906ccc233c225)。这是第三方身体解码器。未实测 DINOv3 分支。原始检查点受[官方访问流程](https://github.com/facebookresearch/sam-3d-body/blob/main/INSTALL.md)约束，SAM 材料适用 [SAM License](https://github.com/facebookresearch/sam-3d-body/blob/main/LICENSE)。上线或分发前须核对用途及第三方材料条款。

## 实拍设计

推理与绑定版本为 `2ac2a3aa8b44cde96eec5f0a879932584a47ddbd`。7 张开发样本，4 张预留样本。预留样本在推理、绑定和阈值固定后运行。仅使用公开 JPEG 和公开标注，不读取私人图库，未向模型服务提交照片。项目测试用的坐标边界用例不计入实拍成绩。

- 二维定位使用 [MMPose v1.3.2 的测试数据](https://github.com/open-mmlab/mmpose/tree/v1.3.2/tests/data)，含 COCO、CrowdPose、OCHuman。开发 5 张，预留 2 张。统计有可见四肢标注的人，忽略 crowd 区域。沿用项目的双向唯一匹配，用观测范围和标注框计算 IoU，要求至少 0.5。不唯一时不继承身份。
- 只比较左右肩、肘、腕、髋、膝、踝中可见标签为 2 的点。误差不超过该人物标注框高度的 5% 算命中。未选中或漏掉的关节计入分母。原始点须达到 0.3。所有方法都用同一份投影选择、实际固定骨长、画幅相机与裁切代码。投影命中包括推测补全，不能当作可信点召回率。
- 相对深度使用 [Caltech RelativePose](https://www.vision.caltech.edu/~mronchi/projects/RelativePose/) 的 LSP 测试划分及[对应公开实拍](https://huggingface.co/datasets/LiuRunky/Leeds_Sports_Pose/tree/12cb14b6efd01374de7335654870697268997976/images)。开发和预留各 2 张。保留标注双方都能映射到四肢的 17 对，按[评测代码](https://github.com/matteorr/rel_3d_pose/blob/master/src/lsp/test_lsp.py)约定，标签 1 表示第一点更远。SAM 相机 Z 增大时更远，白模视图的 Z 增大时更近。
- 实拍由正式 Swift Worker、Mac 的 Core ML 和 MLX、Windows 的 ONNX Runtime CUDA 分别处理。实拍评分用仅本机核验的原始成人素体 `lady`，沿用原绑定和脸部。不改变网格或身体比例。离屏渲染还检查原幅投影、聚焦裁切、有限坐标与透明背景上的非空像素。此处没有网格表面真值、逐指真值、瞳孔注视标注或双人独立主观盲评。

## 二维定位与白模

| 分组 | 方法 | 唯一匹配人数 | 原始点命中 | 投影命中 | 匹配后投影误差中位数 / P90，占人物高度 |
| --- | --- | ---: | ---: | ---: | ---: |
| 开发 | Vision v1 | 5/8 | 40/69 | 33/69 | 2.82% / 17.23% |
| 开发 | Vision v2 | 6/8 | 44/69 | 37/69 | 3.21% / 16.26% |
| 开发 | v4 二维点沿用旧绑定 | 7/8 | 54/69 | 45/69 | 2.83% / 9.21% |
| 开发 | v4 完整绑定 | 7/8 | 54/69 | **51/69** | 2.44% / 5.59% |
| 预留 | Vision v1 | 5/7 | 34/66 | 32/66 | 3.53% / 7.43% |
| 预留 | Vision v2 | 5/7 | 34/66 | 32/66 | 3.55% / 9.10% |
| 预留 | v4 二维点沿用旧绑定 | 4/7 | 40/66 | 33/66 | 2.42% / 10.89% |
| 预留 | v4 完整绑定 | 4/7 | 40/66 | **40/66** | 1.72% / 3.49% |

v4 在预留组少匹配 1 人。匹配后的分位数只取可计算误差的点，不能替代全分母命中。单独比较 SAM 投影引导，开发命中 52/69，预留命中 40/66。开发时直接沿用三维骨段方向只命中 34/69。为各体型求取相机尺度和平移，再在原有骨长与旋转范围内对齐二维点，同时约束深度偏移，得到表中的完整绑定。所有深度保持推测。

在 v4 匹配到的二维标注中，开发 59 个可见点有 58 个保留了原始定位，预留 41 个均保留。高分点分别为 37 和 34 个，这一小组都落在阈值内。未命中时额外排查是否更接近对侧或他人同名关节。原始点和最终绑定在匹配样本中均未出现落入该阈值的明显串位，开发组的 SAM 投影有 2 个点落到对侧附近。没有被匹配的重叠人物不能据此认定左右正确。

11 张实拍共 22 个 v4 候选，21 个能选择和离屏渲染，包含背景人员。原始二维观测 262 个，161 个达到 0.7。21 个白模的 315 个绑定位置中，133 个有完整的二维链支持，182 个由推测补全。4 个白模所有绑定位置均为推测，保留原图校正提示。1 个候选能同时用二维与三维证据判断转头。不能从这组数据估计视线准确率。

## 相对深度与多人的影响

| 口径 | 分组 | Vision v1 | Vision v2 | v4 二维点沿用旧绑定 | v4 完整绑定 |
| --- | --- | ---: | ---: | ---: | ---: |
| 仅一个可选候选 | 开发 | 3/8 | 2/8 | 5/8 | 5/8 |
| 仅一个可选候选 | 预留 | 6/9 | 5/9 | 3/9 | 4/9 |
| 另给人物框 | 开发 | 5/8 | 4/8 | 5/8 | 5/8 |
| 另给人物框 | 预留 | 6/9 | 5/9 | 6/9 | 7/9 |

首个口径中多候选整张跳过，仍计入分母。两版 Vision 在开发组各跳过 4 对，v4 在预留组跳过 5 对。补充口径在看到多候选问题后增加，用 LSP 人工二维点生成外接框，经产品原有双向唯一匹配指定人物，未用深度答案改动绑定。此时预留组 v4 命中 7/9。两种口径分开报告。17 对不足以证明普遍的深度改善。

预留组的严重重叠照片未通过选人。事后在同一张照片上另试 [RTMPose-X 384×288](https://github.com/open-mmlab/mmpose/tree/main/projects/rtmpose)，默认裁切得到更多弱点，最强峰值仍低于 0.7。同一预测内，有 3 点靠近一人的标注，6 点靠近另一人。没有把它切换成默认，也没有用这一诊断修改预留得分。

## 设备实测

| 设备 | 分组 | 模型载入 | 第一张 | 余下照片中位数 |
| --- | --- | ---: | ---: | ---: |
| Mac M5 Max | 开发 | 3.609 s | 371 ms | 516.5 ms |
| Mac M5 Max | 预留 | 3.381 s | 1113 ms | 258 ms |
| Windows 4080 SUPER | 开发 | 9.907 s | 2469 ms | 797 ms |
| Windows 4080 SUPER | 预留 | 10.641 s | 3609 ms | 375 ms |

每组一个新进程，打开算子追踪，图片里的候选人数不同。按内存分块、解码、推理、提交编码计时，未计入网络传输和 Web 渲染。两端追踪成本不同，数值不作设备性能排名。预留组有一张未通过 SAM 的前置条件，未执行该阶段。

- Core ML 的计算计划分配了 484 个 GPU 操作、57 个 CPU 操作，ONNX Runtime 追踪确认两个二维模型均执行了 Core ML 子图。MLX 选中 GPU 0，峰值分配约 3.56 GiB，不含全部进程。SAM 输入与解码由 CPU 完成。
- Windows 追踪确认三个模型都执行了 CUDA 算子，开发组分别为 1806、2775、148470 次，预留组分别为 1032、1665、74235 次。也存在 CPU 算子。首次运行曾因 cuDNN 延迟加载失败，已在 Worker 内登记进程级 DLL 搜索路径并复测。
- 使用同一 JPEG 解码代码时，11 个 RGB 摘要一致，22 个候选的点集与 262 个点的可见性一致。两端原始点最大差小于 0.0001 px，SAM 投影最大差小于 0.01 px，相对深度最大差小于 0.000042。该比较不涵盖 ImageIO 和 Pillow 的解码差异。
- 独立的 LUMA2 Swift 单图流程先校验原片，再调用沙箱内推理和本地面部辅助，生成可选投影。3 张公开照片返回 5 个可渲染候选，没有写入持久语义索引或人员记录。首次运行约 18.35 s，最终版复核为 3.42、3.62 和 3.74 s。单次 `time -l` 报告的最大驻留集约 7.77 GiB。内存较小机器未验证。
- 单人和双人各一张公开照片的真实 Windows 输出经 SHA 核验后在临时 PostgreSQL 16.2 重放。实测版本隔离、批准范围、暂停、配额、过期、二进制输入、幂等提交、旧版本回退、清理及排除。Web 在本机 Unix socket 运行正式授权中间件、人物菜单、multipart 对照和心跳，验证选中图片与原始白模渲染。双人属于不同投影，只有一人返回转头估计，两人的骨架均如实标为推测。Windows 使用内存传输适配器。没有做跨机生产配对、生产库写入或 NAS 部署。

## 离线复现

从源码根目录执行。照片、运行环境、日志、逐图结果和私有网格放在仓库外的隔离目录。推理程序只处理 [real_hmr.py](real_hmr.py) 中 `DEV` 或 `HOLD` 清单里的文件，逐个校验 SHA-256。它不会寻找其他图片。两组分别运行，输出目录必须尚不存在。

### 准备公开测试文件

先核实数据许可与使用资格。仅准备清单中的 11 张 JPEG 和下列公开标注，不要分发副本。

1. 从 [MMPose tests/data](https://github.com/open-mmlab/mmpose/tree/v1.3.2/tests/data) 取 `coco`、`crowdpose` 和 `ochuman` 子目录内对应 JPEG、`test_coco.json`、`test_crowdpose.json` 和 `test_ochuman.json`。在文件名前加子目录名及连字符，平铺到 `SAMPLES`。例如 `coco/000000000785.jpg` 保存为 `coco-000000000785.jpg`，对应标注为 `coco-test_coco.json`。
2. 从 [LSP 图像目录](https://huggingface.co/datasets/LiuRunky/Leeds_Sports_Pose/tree/12cb14b6efd01374de7335654870697268997976/images) 取 `im1006.jpg`、`im1007.jpg`、`im1008.jpg`、`im1010.jpg`，保留原文件名。把 [Caltech 对应相对深度标注压缩包](https://www.vision.caltech.edu/archive/ronchi_matteo/projects/RelativePose/Dataset/relative_depth_lsp_v1.json.zip) 原样保存为 `depth.zip`。计分器会核验标注摘要。

### 推理和设备确认

`MODEL` 是含四份已核验文件的绝对路径。`SAMPLES` 为上一节的绝对目录，`OUT` 为新建且仅当前用户可读写的测试根目录。以下用本机独立推理环境的 Python。Windows 在 PowerShell 用本机路径和 `--device cuda`，按组分别执行相同命令。保留每次标准输出中的模型载入、每张耗时和执行提供程序统计。Mac 开启追踪时 Core ML 还会在标准错误打印计算计划。

```sh
python -I -B Benchmarks/Pose/real_hmr.py --model "$MODEL" --samples "$SAMPLES" \
  --device metal --set dev --out "$OUT/dev-mac"
python -I -B Benchmarks/Pose/real_hmr.py --model "$MODEL" --samples "$SAMPLES" \
  --device metal --set hold --out "$OUT/hold-mac"
```

### 原有 Worker 与实际白模

计分时另用含 [Web 依赖](../../deploy/Dockerfile.web) 和 NumPy 的 Python 3.12 环境、Node.js 和 Swift。PostgreSQL 验证还要在 PATH 中提供 `initdb`、`pg_ctl` 和 `psql`。下列命令在 macOS 中执行。临时目录必须由测试者独占。

```sh
umask 077
export HOME="$OUT/home" CFFIXED_USER_HOME="$OUT/home" TMPDIR="$OUT/tmp/"
export CLANG_MODULE_CACHE_PATH="$OUT/modules" SWIFT_MODULECACHE_PATH="$OUT/modules"
mkdir -p "$HOME" "$TMPDIR" "$OUT/modules"
sh Tests/build-isolated.sh "$OUT/ref" -j2 -swift-version 5 -D LUMA2 \
  -whole-module-optimization -Onone $(find Sources -name '*.swift' ! -name main.swift) \
  deploy/PoseWorker.swift Benchmarks/Pose/vision_hmr.swift
for split in dev hold
do
  python3 -I -B Benchmarks/Pose/grade_hmr.py --samples "$SAMPLES" --set "$split" \
    --reference "$OUT/ref" --results "$OUT/$split-vision"
done
```

将另一台机器上**仅限上述公开样本**的结果 JSON 分组放到 `$OUT/dev-win` 与 `$OUT/hold-win`。实际原素体验证须在持有已授权网格的本机设置 `LUMA_EVAL_RIG`，值为原始 `standard.lumamesh` 的绝对路径。程序检查固定摘要后只在当前进程载入。缺少该变量会使用仓库白模，身体比例和上述结果可能不同。不要将私有网格复制到节点。

```sh
for split in dev hold
do
  for profile in v1 v2
  do
    python3 -I -B Benchmarks/Pose/grade_hmr.py --samples "$SAMPLES" --set "$split" \
      --profile "$profile" --results "$OUT/$split-vision/$profile"
  done
  python3 -I -B Benchmarks/Pose/grade_hmr.py --samples "$SAMPLES" --set "$split" \
    --results "$OUT/$split-mac" --peer "$OUT/$split-win"
  python3 -I -B Benchmarks/Pose/grade_hmr.py --samples "$SAMPLES" --set "$split" \
    --results "$OUT/$split-win"
done
sh deploy/test_pose_pg.sh --real-hmr "$SAMPLES" "$OUT/dev-vision" "$OUT/dev-win"
sh deploy/test_pose_pg.sh --real-hmr "$SAMPLES" "$OUT/dev-vision" "$OUT/dev-win" --pair
```

`raw` 是二维命中数，`legacy` 用同一组检测点移除引导后拟合，`hybrid` 为完整入口。`hybridDepth` 使用单候选规则，`boxed_hybridDepth` 使用标注框额外选人。`parity` 给出两端最大差。只在已有合法原图、原始检测和对应输出的情况下比较，禁止拿估计坐标补进原始检测。不要使用 `python -O` 跳过验证断言。

### 隔离的 Mac 单图检查

[RTMPoseProbe.swift](../../Tests/PoseVision/RTMPoseProbe.swift) 调用 LUMA2 实际的临时单图路径，允许三张指定公开实拍。用上面的 Swift 编译命令将输出改为 `$OUT/native/check`，最后两个文件改为这一个探针文件，预先创建 `$OUT/native/Semantic` 并放入本次三个推理脚本。`LUMA_SAM3D_HOME` 使用[接入说明](../../deploy/RTMPOSE.md)中的运行根目录。新建测试原图目录的父路径要用 macOS 返回的临时目录原始拼写，避免触发原片路径复核。

```sh
shots=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)luma-public-pose.XXXXXX")
"$OUT/native/check" "$SAMPLES/coco-000000000785.jpg" "$shots/single"
printf '[%s]\n' "$(cat "$shots/single/projection-0.json")" | node Benchmarks/Pose/bind_hmr.cjs > "$OUT/single-result.json"
```

仅保存匿名计分汇总。上述检查不会启动已安装应用、修改用户偏好、写入生产任务或把样本封装到安装包。
