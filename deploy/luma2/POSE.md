# 私有白模构建与离屏验收

Mac 2.5.0（41）的「图库 → 照片转白模」（⇧⌘P）只展示本机生成的 SAM 原生网格。先[安装三维姿态 v4、MHR 和运行环境](../RTMPOSE.md#mac-单图)。单人直接展示，多人先选人。生成失败会提示原因，不会改用系统识别或普通体型。

从 2.5.0（37）起，旧版下载或备份留下的 Mac 只读副本也能脱机转换。本机原片须可读、通过核验、未删除且允许 AI 分析，预览缓存不能代替原片。下表中的独立演示和编辑资源不能代替推理模型。

构建 39 首次识别与生成所选人物的网格共用一个进程。合照识别后 90 秒内，在同一窗口改选其他人物可继续使用首轮结果。成功后保存[本机白模缓存](../RTMPOSE.md#本机白模缓存)。重开同一副本仍核验原片和权限，选中已有有效网格的人物时不启动模型。构建 40 可在「图库 → [同步本机 AI 结果…](../../README.md#同步本机-ai-结果)」上传获准的网格。构建 39 的缓存须能核对完整画面版本和等效焦距。缓存不随应用或白模资源打包。

Mac 与同一 Git 提交导出的 Web 套件共用白模资源。Web 的版本以归档内的 `REVISION` 为准。所有命令在仓库根目录运行。原件、私有资源和含私有模型的成品均保存在仓库外，分发前请核对授权范围和浏览器离线缓存。

| 构建环境 | 新图库的独立演示 |
| --- | --- |
| 两项均未设置 | 仓库内置外形 |
| 仅 `LUMA_POSE_MESH` | [八款原始素体](../POSE-MESH.md#原始几何与可选发型)，沿用原始私包 |
| 同时设置 `LUMA_POSE_MESH` 和 `LUMA_POSE_MHR` | 正面展示「SAM 造型」配「及肩短发」，可换九款发型或无发，也可选回原始素体 |
| 仅 `LUMA_POSE_MHR`，或显式输入无效 | 停止构建 |

## 制作可编辑的标准 SAM 体型

需要 Python、NumPy、已获授权的 `standard.lumamesh` 和 [MHR v1.2.2 三份静态文件](../../Semantic/MHR.md#本地文件与依赖)。指定绝对路径。生成器检查原始字节和摘要，只创建新文件。标准体型不读取照片、识别结果或个人网格。实拍网格按[独立的授权流程](../RTMPOSE.md)处理。

```sh
umask 077
work=$(mktemp -d /private/tmp/luma-sam.XXXXXXXX)
export LUMA_POSE_MESH=/path/to/standard.lumamesh
export LUMA_POSE_MHR="$work/editable.mhr"
python3 -IB deploy/build_editable_mhr.py /path/to/model/mhr "$LUMA_POSE_MHR"
bash deploy/luma2/bundle.sh "$work/Mac"
bash deploy/luma2/check.sh "$work/Mac"
python3 -I -S -B deploy/luma2/addons.py "$work/Web"
```

Mac 读取当前工作树，Web 从 Git HEAD 提取页面、脚本和许可。请在同一份已提交的干净工作树上运行。构建和核验期间保留同一组变量。恢复通用版请运行 `unset LUMA_POSE_MESH LUMA_POSE_MHR` 并在新的空目录重新构建。

## 资源与许可

[生成器](../build_editable_mhr.py)从 Meta 的 MHR v1.2.2 提取中性 LOD 1 几何、三角面和四组蒙皮权重，推导关节位置并将骨骼索引映射至编辑器。标记为 `LMR1`，共 811380 字节，SHA-256 为 `ef906c95dd2de66a4f7996d512471d1a7d01d4fe1535ae2d000bcaf87294724f`。原始模型权重和照片均不随应用打包。

[打包器](../pack_pose.py)只接受固定长度、类型和 SHA-256 的普通文件，拒绝符号链接。原始 `LMF2` 与 `LMR1` 分别以标准 Base64 写入同一 `pose-female.js` 的 `PoseFemale[2]` 与 `PoseFemale[3]`，不增加静态请求。后者的注释附带来源、修改说明和完整 [Apache 2.0 许可](MHR-LICENSE.txt)，仅适用于这份 MHR 派生数据。合并脚本的 SHA-256 为 `afc4f619d1abcb149ad633265abad4c9977f3cc24d2f0a4ed1961193539ece00`。新版两端的 `pose.html` 和 Web 的 `index.html` 均标记 `data-editable-sam="required"`，避免资源缺失时误用旧素体。

## 验收

```sh
export LUMA_TEST_LMF2="$LUMA_POSE_MESH"
export LUMA_TEST_EDITABLE_SAM="$LUMA_POSE_MHR"
bash deploy/luma2/test_bundle.sh
python3 -I -S -B deploy/luma2/test_addons.py
pose="$work/Mac/Luma 2.app/Contents/Resources/Pose"
sh deploy/test_pose_window.sh --sam "$pose" --samples "$work/Samples"
```

离屏测试先核对六个随包文件，再在临时主目录运行不可见的 WKWebView。首次打开和视角复位都应朝向正面。可省略 `--samples`。指定时，目标须为尚不存在的绝对路径。测试通过后创建权限为 0700 的目录，仅输出首次打开、拖动手腕和切换双马尾的三张标准示范 PNG。合成对照、测试图库和中间导出均不保留。

通用版运行 `sh deploy/test_pose_window.sh`。仅含原始素体的包运行 `sh deploy/test_pose_window.sh --originals /path/to/Pose`。三种模式的验收资源不可混用。
