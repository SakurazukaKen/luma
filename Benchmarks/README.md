# M0 存储卡与离线基线

已准备好 #28–31 的 review.json 后，在仓库根目录运行 `bash Benchmarks/review.sh` 打开[本机盲评窗口](Review/README.md)。标注无需重新运行存储卡基线。

在 macOS 仓库根目录执行

```sh
bash Benchmarks/build.sh
cd Benchmarks
python3 -m unittest
python3 baseline.py --count 1000
```

支持 12 至 10000 张。只在全新临时目录和随机命名的稀疏磁盘映像运行。不要直接调用内部 Swift 程序。流程通过 Luma 存储卡传输和回读校验，卸载并删除映像，再评分并由两个新进程各扫描和解码一次本机图库。无需服务器。冷启动指进程重启，不清系统文件缓存，不切断主机网络，不计 AppKit 窗口启动时间。最后打印临时目录，保留输出供复查，使用后可删除该次目录。

## 跨端约定

复制 manifest.json 和 mac/ 到隔离测试环境。每个对象对应一个照片组，group 是稳定组名，path 是以此次目录为根的相对路径，sha256 核对文件内容，rating 为原星级（0 表示未评分，null 表示无记录），有 trialRating 时按它核对测试星级。Web 和节点只读获准的副本，Lightroom 只导入到独立测试目录。不要将答案字段作为模型输入。

接入自有数据时在外部先准备授权副本，authorization 填授权依据。group、authorization、session、burst 和 nearDuplicate 均用无首尾空格的非空字符串，sha256 用 64 位小写十六进制。手工核对 session、burst 和 nearDuplicate 的全局标识，同场次、同连拍或近重复不得跨 tune 和 blind。冻结后用 Python 的 baseline.validate(rows) 验证清单。该函数只检查声明，不核实授权、自动识别近重复或读取原片。合成样本按每 6 张一场、每 3 张一组分配，不代表真实分布。

example-1000.json 是本机 1,000 张合成试跑，example-10000-cold.json 是 10,000 张合成试跑的冷启动分集报告。report.json 中的 offline 和 cold 各汇总全库星级。导入等阶段中断见 failure.json。当前只实测本机导入和评分，未验证真实存储卡、真实照片质量、模型推理或其他客户端。

## 按调参集和盲测集导出报告

在 Benchmarks 目录执行，run 指向基线最后打印的临时目录。Mac 已生成 cold-result.json 和 offline-result.json。其他端可独立生成相同格式的 JSON，每次提交一个指标。报告命令只读取清单与结果文件，不打开照片。该命令使用 Python 3.9+ 标准库，无需编译 Swift。

```sh
run=/临时目录
python3 report.py "$run/manifest.json" "$run/cold-result.json" > "$run/cold-report.json"
python3 report.py "$run/manifest.json" "$run/worker-result.json" > "$run/worker-report.json"
```

下面是 worker-result.json 的格式示例，数值仅作演示。client、metric、observed 必填。用相同清单、指标定义和冻结的阈值对比各端，另存报告，避免覆盖输入。

```json
{
  "client": "worker",
  "metric": "character-top5",
  "device": "test GPU",
  "os": "test OS",
  "backend": "test runtime",
  "model": {"name": "test model", "version": "v2", "license": "test only"},
  "preprocessing": "resize 128",
  "peakRSSBytes": 8388608,
  "peakVRAMBytes": null,
  "concurrentP95Seconds": null,
  "stages": {
    "network": {"seconds": 0},
    "decode": {"seconds": 0.01},
    "inference": {"seconds": 0.2, "peakRSSBytes": 4194304},
    "write": {"seconds": 0.03},
    "cold": {"seconds": 1.2}
  },
  "observed": {
    "mac/2026/2026-01-01/P0.JPG": true,
    "mac/2026/2026-01-01/P1.JPG": false,
    "mac/2026/2026-01-01/P2.JPG": null
  },
  "errors": {"mac/2026/2026-01-01/P3.JPG": "decode failed"}
}
```

- client 标明来源，如 mac、web、lightroom 或 worker。设备、后端、预处理和模型字段填写实际非空文本。计时用非负秒数，峰值常驻内存和显存用非负整数字节。顶层为本次运行，stages 各阶段也可单独填峰值，可增加阶段。未测字段留空缺或填 null，0 仅用于实测为零。工具检查字段格式，无法核实许可或测量真实性。
- observed 用清单 path 作键。metric 为 rating 时填实际星级整数 0 至 5。其他指标填逐组核对结果，true 表示通过，false 表示未通过。null 表示已返回未知，缺键表示未完成。errors 可为未完成的清单路径记录失败原因。评分清单缺少原星级且无 trialRating 时，没有任何观测计作正确。
- results.tune 和 results.blind 各自列出场次数 sessions。correct、coverage、unknown 分别为正确数、返回结果数（含未知）、未知数，各按 [数量, 该集全部预期照片组数] 输出。failures 按路径保留错误、未知和未完成项。清单外结果归入 unexpected，不计入任何分母。退出码 0 表示报告已生成，验收需另查报告。输入无效时退出码 2。

## 本地授权副本回放

仅针对已经隔离、获准本地测试的 JPEG 副本，执行 `python3 baseline.py --manifest /绝对路径/manifest.json`。清单必须是 JSON 对象数组，path 相对清单目录，authorization 为 owner-local-only 或 synthetic-v1。清单本身和副本必须来自可信来源，运行期间保持不变。此模式沿用清单行数，忽略 --count。请留足两份副本空间。临时目录包含私人影像和路径，不要提交或上传，运行结束后按需清理。

导入前后核对 SHA-256。为隔离照片日期与重名因素，回放按清单顺序命名为 P0.JPG 等，统一指定测试日期 2026-01-01。输出清单保留 sourcePath、group 及原 rating（可为 null），path 指向测试副本。内容相同的副本共享评分，按清单顺序以最后一次打分为准。仅以独立的 trialRating 核对测试库的离线评分。不会向输入清单、原片或生产目录写入。

## 首期容量与发布检查

[四档合成压测、实机验收表与按模块放行](Release/README.md)复用以上授权、分集与盲评约定。
[授权 JPEG 的扫描和两级缓存](Release/cache.md)另测千张实拍副本。合成结果与容量外推不计入目标设备成绩。
