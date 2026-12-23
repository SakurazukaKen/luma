# M0 机位与白模盲测（#31）

独立命令，macOS 14+、Swift 和 Python 3.9+。只用 [#27 清单](../README.md)内已获准本地 AI 分析、无排除的隔离 JPEG 副本。运行期间清单及文件须可信且不变。拒绝链接、未授权、跨集重复和摘要不符的输入。保留在权限 0700 的新目录内，路径、姿势、白模、失败样例和评审文件均不得提交或外传。

## 复现

在仓库根目录用 zsh 执行。使用系统 Vision，未捆绑或下载权重，发布前核实 [Apple SDK 协议](https://developer.apple.com/support/terms/)。不支持 Windows、NAS 或浏览器端推理。自制的解析曲面白模无需第三方人体模型。未验证其他设备、模型或部署许可。

```sh
cd Benchmarks/Pose
umask 077
mkdir -p .build
swiftc -O -parse-as-library Render*.swift -o .build/test && .build/test
swiftc -O main.swift Render.swift -o .build/pose
offline_pose() {
  nice -n 16 sandbox-exec -p '(version 1)(allow default)(deny network*)' python3 -B "$@"
}
offline_pose -m unittest
root="$HOME/Library/Application Support/LumaAcceptance"
run="$root/pose-31-new"
offline_pose pose.py prepare "$root/manifest.json" "$run"
```

按清单顺序单进程运行。protocol.json 先冻结阈值，frames.json 保留逐组二维点、置信度、估计框、机位候选、白模编号与失败原因。trial.json 记录资源、解码和推理实测。未测显存、并发、远端传输和缓存冷启动。Apple 的执行设备由系统选择。

## 先标副本，再看白模

1. 评审只拿授权副本和 review.json，不看预测、模型名、分集或白模。按 EXIF 校正后、长边最多 960 的 size 像素，以左上为原点，向右、向下为正。逐张标 pitch（up 仰拍、level 平拍、down 俯拍），subjects 列出所有拍摄主体，包含漏检，排除背景路人。无主体填空数组。逐组 reviewed 设 true。双人独立标注，分歧复核，整场、连拍和近重复隔离经人工核实后设 splitVerified 为 true。定稿为 filled.json。
2. 每人按下例填可见区域框 x、y、宽、高。visible 逐一填**所有**可见的左右肩、肘、腕、髋、膝、踝（前缀 left/right 按人物自身左右，后缀 Shoulder/Elbow/Wrist/Hip/Knee/Ankle）。隐藏点不填。clear 表示主体清晰。framing 分 full 全身、half 半身、close 特写。pose 优先 raised 举手，其次 seated 坐、upright 站。无法判断的类别和机位填 null。
3. 定稿后执行 audit。另一位评审对照同一张副本、subject 序号对应的人工框与该编号的 front、side 两张 PNG，独立填 answers。projection 看整幅构图投影，leftRight 看解剖左右，depth 看前后，completion 看遮挡和裁切补全，groupPosition 看同张各人的相对画面位置。leftArm/rightArm/leftLeg/rightLeg 各查近、远端方向。正确 true、错误 false、无依据或不适用 null。投影吻合不能证明深度。逐人 reviewed 设 true，另存 audited.json。评分校验首轮定稿和渲染摘要。

```json
{"box":[20,40,400,730],"clear":true,"framing":"close","pose":null,
 "visible":{"leftShoulder":[315,540],"rightShoulder":[125,545]},
 "back":false,"cropped":true,"occluded":false}
```

```sh
offline_pose pose.py audit "$run" "$run/filled.json" > "$run/audit.json"
offline_pose pose.py report "$run" "$run/filled.json" --audit "$run/audited.json" > "$run/graded.json"
```

## 冻结口径

- 2D、3D、矩形检测均用 Vision revision 1。置信度 ≥0.3 且至少三点的关节框向外扩最长边的 10%。与人工框按 IoU 降序一对一匹配，门槛 0.5。拥挤场景可能错配，单列未配对检测。主体召回只看清晰主体。二维误差按像素欧氏距离，分母含全部人工主要可见关节，限人工框高 5%。
- 景别按踝、髋膝、鼻肩的可见性依次估计。腕高于同侧肩判举手，髋膝接近水平且踝低于膝判坐，髋膝踝依次下降判站。遮挡、侧身和透视会误导规则。俯平仰仅在至少两个近水平边的矩形投票一致时估计。假设为竖立平面，顶底宽差除较宽边及归一化高度，超过 ±0.12 判俯或仰。海报倾斜、裁切、广角均可导致误判，不推断实际机高和距离。
- 单人用整图，多人按框再扩 15% 逐人跑 3D。至少四个同名点且投影残差中位数小于预测框高 15% 才渲染。用相机坐标的肢段方向、固定骨长和体型、髋部投影与中位缩放做正交近似。实体椭球表面逐像素求交、深度遮挡和漫反射，输出原视角和侧视。头、手、脚和遮挡部分均为推测，不能据此确定真人身材、人体间距离或接触。失败不回退骨架。
- 机位按照片计，其余分类按人计，人工类别未知不作标准答案。方向按清晰全身逐人计，四肢均对才通过。各项按调参、盲测独立报告。correct、coverage、unknown、failure 为分子与分母，failure 包含拒答和漏检。gapPoints 为命中率减目标的百分点。sessions 只计有效场次。按单人、多人、背身、裁切、遮挡、清晰全身切片。failures 用路径和从零开始的人工序号定位。
- report 退出 1 表示阻断。少于一万真实组、未人工复核、分集未确认、处理错误、缺必要切片或独立证据、盲测分母为零或未达 #31 门槛均不放行。独立检查项没有另设正确率目标，仍须人工判断误差能否接受。空模板验证阻断时将第二个参数换为 review.json 并省略 --audit。

## 本机 1,000 组试跑

Apple M5 Max、macOS 26.6.2，禁网沙箱、nice 16。总耗时 247.06 秒，首张 2.736 秒，单张 P95 0.265 秒。读取与摘要 4.78 秒、解码 68.61 秒、二维与矩形检测 10.67 秒、三维估计与写出 PNG 162.83 秒、写入二维结果 0.018 秒。子进程峰值 RSS 590,708,736 字节，frames.json 占 850,065 字节，PNG 共 13,895,720 字节。核验了 722 对 PNG 文件头。

| 集合 | 场次 | 完成组 | 无人框组 | 多框组 | 检出人数 | 白模对数 | 同图至少两对白模 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 调参 | 10 | 604/604 | 16 | 15 | 605 | 438 | 1 |
| 盲测 | 5 | 396/396 | 11 | 3 | 388 | 284 | 0 |

读取、解码与二维请求错误 0/1,000。三维估计或关联证据不足 271/993（27.3%），均记 incomplete。27 组无框需查漏检。没有人工标注，无法判断实际人数和背身、裁切、遮挡分布。复核 0/1,000，报告退出 1。下表记录人工核对前能观察到的缺口，检测数与生成数均不能证明正确。

| 盲测指标 | 目标 | 试跑结果 |
| --- | ---: | --- |
| 清晰主体召回 | ≥95% | 待人工框 |
| 主要可见关节 | ≥90% | 待人工框高和可见点 |
| 景别 | ≥90% | 检出后未知 3/388，待人工分类 |
| 基础姿势 | ≥85% | 检出后未知 264/388，待人工分类 |
| 俯平仰 | ≥80% | 未知 396/396。只要有可判定照片，按拒答计错必为 0%，差 80 个百分点 |
| 清晰全身肢体方向 | ≥90% | 104/388 未生成，待核实清晰全身样本和独立复核 |

矩形规则在调参集也仅一次输出俯拍，不能用于当前照片的机位分析。盲测没有同图多对白模，无法验证多人位置。保留逐人实验输出，深度未知。未满足放行条件。
