# M0 本机盲评

在 macOS 14+ 安装 Xcode 命令行工具和 Python 3.9+。先完成获准副本的隔离与各项 prepare 或 run。在仓库根目录执行

```sh
bash Benchmarks/review.sh
```

默认根目录为 `~/Library/Application Support/LumaAcceptance`。入口读取根目录的 manifest.json，编译独立 SwiftUI 窗口并在禁网沙箱中运行。点选一项即可开始，缺少模板的任务无法打开。自定义目录用 `--root "/绝对路径"`，指定任务用 `--run "相对根目录的运行目录"`。请用本机可信、稳定、获准且已排除禁止分析照片的隔离目录。工具检查清单声明，显示前核对 JPEG 摘要和方向，不能代替授权审查。

## 评审操作

- ← 和 → 翻页，⌘J 到下一个未判定项。每次改动自动保存，重开从第一项未判定开始。保存冲突或模板变化将停止本次写入。不要与其他窗口或外部程序同时编辑同一份评审。窗口隐藏路径、分集、评分和方法，不读取候选分数、特征或预测文件。
- **检索**。按 1 相关、2 不相关、0 清回未判定，随后自动前进。描述须全部满足。有临时参考图时比较主要画面内容。
- **跨妆真人**。按黄色选中框与编号逐个确认。真人使用跨场次一致的匿名 ID，妆造按真人区分，服装版本跨真人可比。逐人补漏检，无框照片也要复核。清晰正脸单独确认。无法判断时保留未判定。
- **作品与角色**。在图上拖框，每个拍摄主体一框，包含遮挡与背身。填真人、作品、统一角色 ID 和已知的服装版本。非拍摄主体只作场景标签。没有 Cos 主体可留空列表。
- **机位与姿势**。先选机位，逐人拖出可见区域框。按人物自身左右选关节再点击图中位置，所有可见关节都要标，隐藏点留空。姿势依次优先举手、坐、站。不确定的类别和机位保留未判定。
- 除检索外均需 **⌘↩ 整张核对**，包括无人照片。修改已核对内容会撤销该张确认。框错时移除该主体重新画。Cos 框自动换算为归一化坐标，姿势框与关节点换算为模板 size 像素。点返回任务切换，⌘Q 退出。

## 样本负责人

请在评审开始前安排任务。避免让评审看到运行目录、分集和任何预测。以下对应关系只供组织者使用。

| 任务 | 运行目录 | 新建评审文件 |
| --- | --- | --- |
| [检索](../Search/README.md) ① 至 ④ | semantic-28/blind、search-28-blind、semantic-28/tune、search-28-tune | review-filled.json |
| [跨妆真人](../Faces/README.md) | faces-29/run | filled.json |
| [作品与角色](../Cos/README.md) | cos-30 | filled.json |
| [机位与姿势](../Pose/README.md) | pose-31 | filled.json |

以上文件都在各自运行目录内。review.json 始终只读。给第二位独立评审加 `--reviewer B`，创建或恢复 `filled-B.json` 或 `review-filled-B.json`，代号限 24 位 ASCII 字母、数字与下划线。不同代号只隔离进度，请另行控制设备与目录访问。不要在同一评审中混用不同样本、协议或模板。所有照片、路径和标注只留在授权设备上，禁止提交或上传。

检索直接按原文档用 review-filled.json 评分。其余任务由样本负责人确认全部人工标注、整场、连拍和近重复隔离，再用下列命令另存 final.json。参数代表负责人实际完成的核验，工具不替人确认。姿势需双人独立标注并在默认评审中复核分歧。Cos 还要核对真人隔离、参考来源和全部盲测独有角色，`--held-out` 后逐项列出真实角色 ID，无留出角色时不跟 ID。仅在样本量、代表性及切片均已确认时添加 `--sample-verified`。

```sh
bash Benchmarks/review.sh --run faces-29/run --split-verified
bash Benchmarks/review.sh --run pose-31 --split-verified
# 以下为格式示例，请替换角色列表
bash Benchmarks/review.sh --run cos-30 --split-verified --held-out R1 R2 --sample-verified
```

定稿不会覆盖已有文件。后续按各项文档把评分命令中的 filled.json 换为 final.json。姿势仍需用同一份 final.json 执行 audit 并由另一位评审独立核对渲染，白模复核不在本窗口中进行。完成标注不代表通过验收。

## 开发验证

`bash Benchmarks/review.sh --test` 只编译窗口，使用临时合成数据测试保存与恢复、边界、坐标换算和四套评分模块的导入。不会启动窗口、读取私人数据或运行 Luma。
