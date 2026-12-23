# M0 本地 Cos 盲测（#30）

在 Mac 上用 [#27 的独立授权副本](../README.md)与 [#28 的 SigLIP 2 环境](../Search/README.md#本机图文向量实测)试验按人物框匹配参考图。只处理稳定、可信、已获准本地 AI 分析且未被排除的隔离目录。工具不访问生产图库、不启动 Luma、不下载任何内容。输出含私人路径、人物标签和候选，仅留在获准的设备上，禁止入库或上传。

## 离线准备

复用 #28 的 Python 3.11 环境、依赖和固定的 Google SigLIP 2 Base 224（Apache-2.0）。加载前由 [semantic.py](../Search/semantic.py) 校验权重与配置文件清单及 SHA-256。仓库不分发模型、照片或立绘。以下命令在仓库根目录的 zsh 中执行。

```sh
cd Benchmarks/Cos
umask 077
root="$HOME/Library/Application Support/LumaAcceptance"
work="$root/semantic-28"
export OMP_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1 OPENBLAS_NUM_THREADS=1 LUMA_TEST_MODEL="$work/model"
offline_cos() {
  nice -n 18 sandbox-exec -p '(version 1)(allow default)(deny network*)' "$work/.venv/bin/python" "$@"
}
offline_cos -m unittest -v
run="$root/cos-new"
offline_cos cos.py prepare "$root/manifest.json" "$run" --probe "$work/model"
```

- 每次使用新目录。prepare 检查场次、连拍、近重复隔离，校验所有输入摘要，拒绝重复文件、链接、越界路径和未经授权的样本。照片授权限 owner-local-only 与 synthetic-v1。可选的 --probe 按清单顺序每场取首张做整图编码，随后丢弃特征。trial.json 记录模型版本、预设阈值、清单摘要、分集组数和场次，探针另记耗时、资源和失败。
- 如有获准的独立立绘目录，在 prepare 时追加 `--art "$root/art/catalog.json"`。目录中仅放获准 JPEG 和清单。清单是数组，每条如下。path 相对于立绘清单，source 写实际出处，license 写实际许可或授权依据。仅在核对许可范围后把 localAIAllowed 设为 true。工具校验声明，不能替代人工授权审查。示意条目没有可用素材。

```json
[{"path":"drawing.jpg","sha256":"替换成文件的 SHA-256","source":"授权来源","license":"授权依据","localAIAllowed":true,"work":"作品","role":"R1","costume":null}]
```

## 人工盲标

1. 评审只看 review.json 和照片副本。模板中路径相对于照片清单目录，不提供分集、立绘、相似度、排序或模型判断。逐张核对所有拍摄主体，在 subjects 数组每人填写一项，包含背身、遮挡、裁切及合照。无人或无 Cos 拍摄主体填空数组。只在核对完成后把该照片 reviewed 设为 true。模特、作品或角色无法判定时保留未完成，不能跳过难例或编造标签。另存 filled.json。
2. 人物框 box 为按 EXIF 方向校正后、以左上角为原点的归一化 x、y、宽、高。person 使用跨场次一致的匿名真人 ID。role 使用跨作品、跨别名统一的角色 ID。costume 为角色下的服装版本 ID，不能确认时为 null。tags 按实际添加 back、occluded、cropped、poster、bystander、mirror、crossMakeup，分别表示背身、遮挡、裁切、画面有海报、路人、镜像、同人在验收集有其他妆造。非拍摄主体不单独标作角色。

```json
{"reviewed":true,"subjects":[{"box":[0.1,0.05,0.5,0.9],"person":"P2","work":"原神","role":"R1","costume":"C1","tags":["occluded"]}]}
```

3. 样本负责人在看预测前核对清单、立绘及完整标注。调参集全部拍摄主体用作真人参考，盲测集逐人查询。两集不可共享任何模特、场次、连拍、近重复或同一照片身份。若冲突，先修订整组分集并重做准备。立绘不能来自盲测照片。把所有只在盲测出现的完整角色 ID 填入顶层 heldOutRoles 数组，核对无跨作、换装或别名泄漏后设 splitVerified 为 true。程序拒绝模特重叠和留出名单与盲测独占角色不相等的输入。正式验收前还需人工确认各项样本量、代表性和切片充足，另设 sampleVerified 为 true。
4. 使用冻结的 trial 和另存的评审文件。报告含评审文件摘要。不会改写照片或标注。保留首轮报告，勿查看结果后在同一盲测集调参。更换输入或改协议需另开试验。

```sh
offline_cos cos.py report "$run" "$run/filled.json" "$work/model" > "$run/graded.json"
```

## 判读

每个真人框独立编码，立绘用整图。复用 [#28 图像编码器](../Search/vectors.py)，JPEG draft 448、校正方向、RGB、按框裁剪、双线性缩至 224×224，批量最多 4 张，MPS 优先，CPU 回退。精确比较 L2 归一化 float32 向量内积。作品、角色、角色与服装组合各自取同标签最佳参考，平分按输入顺序。首位低于 0.45 或领先不同标签不足 0.02 时该项拒答，否则保留至少 0.45 的前五个不同标签。角色首位至少 0.65 计高置信。均为冻结的实验阈值，未经本库调优，分数不代表正确概率。

| 指标 | 分子 | 分母 | 目标 |
| --- | --- | --- | --- |
| work | 作品前五命中 | 全部盲测拍摄主体 | 单列核对 |
| photoRole | 角色前五命中 | 有真人参考的已知角色，允许兼有立绘 | ≥90% |
| artOnlyRole | 角色前五命中 | 只有立绘参考的角色 | ≥75% |
| costume | 角色与服装版本组合前五命中 | 已知角色中服装已人工判定者，含缺对应版本参考者 | ≥70% |
| binding | 该人物框首位角色正确 | 合照中每位已知角色拍摄主体 | 单列核对 |
| unknownHigh | 被高置信指向库内角色 | 整角色留出集的全部拍摄主体 | ≤5% |

- 绑定在人工定位条件下评测，不测自动找人或真人身份识别。已知角色拒答计未命中。未判定服装单列 unlabeledCostumes。各项给出 counts、rate、有效场次数 sessions、覆盖 coverage 和拒答 unknown 的分子分母。零分母 rate 为 null。candidates 含参考来源、分数和逐项结果，failures 标出失败位置。解码或空框失败保留对应位置，禁止放行。
- slices 单列难例，自动区分合照、异人同服和同角色异装。byWork 分列原神、崩坏：星穹铁道、绝区零、鸣潮、明日方舟、碧蓝航线、Fate、尼尔、蓝色星源及新增作品。缺少已核对盲测人物的作品列在 missingWorks。保留「蓝色星源」，「蓝色星原：旅谣」只作待核候选，不自动合并。
- 报告通过退出 0。未完成评审或分集核对时 metrics 为空。合成、少于 1 万组、未确认样本充足、缺指标分母、缺切片或作品、提取失败、任一数值门槛未达标均退出 1。作品和绑定无指定通过线，仍需人工核对。清单、授权或快照无效时直接报错。可用 review.json 替代 filled.json 试验阻断。

## 本机授权样本试跑

macOS 26.6.2 arm64，PyTorch 2.11.0 MPS、Transformers 4.57.6、Pillow 13.0.0、NumPy 2.3.5。断网沙箱、nice 18，1,000/1,000 份 JPEG 清单和文件摘要核对通过，耗时 5.04 秒。调参 604 组、10 场，盲测 396 组、5 场。场次沿用 #27 的日期分组，仍需人工复核。整图探针成功 15/15，加载 2.31 秒、读取核验与解码裁切 1.43 秒、推理 1.89 秒，临时特征 46,080 字节，进程峰值 RSS 1,369,260,032 字节，未测显存及其他设备。

人工复核 0/1,000，未提供获准立绘，九项作品均暂无已核对样本。空评审报告退出 1，尚无质量、误认或真实错例结论。另用自制纯色合成 JPEG 完成双人裁剪、真人与立绘两路匹配及评分通路测试。
