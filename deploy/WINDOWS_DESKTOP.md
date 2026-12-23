# Windows RTX 计算节点 · Large 256、Gemma 2、三维姿态与人脸候选

节点只在 Windows 11 x64 当前用户的桌面会话中运行。双击 **Luma RTX Large 256** 打开本机管理页，关闭浏览器后节点留在通知区域。
已配对的节点打开后自动待命。托盘主动查询 NAS，按调度结果加载相应模型。无需选择任务类型或点击启动。
NAS 为已核验、获准且评分为 1 至 5 星的照片安排 SAM v4、Gemma 2 · 560 和人脸候选任务。
Large 256 仍可处理手动任务。可从 Mac 或 NAS 网页暂停已评分任务，正在分析的单张可完成。本机暂停独立保留。
托盘给 SAM v4、Gemma 2 · 560 和人脸候选报告 JPEG、PNG、单页 TIFF（`.tif`、`.tiff`）。只读取静态单页 TIFF，
按 EXIF 校正一次方向，保留原有大小和像素上限。Large 256 与手动命令行仍只报告 JPEG 和 PNG。
没有已授权任务时不加载模型。等待任务、全屏游戏让行、NAS 暂停和本机暂停的状态可在管理页查看。
没有系统服务或自动启动项。Web 和 Mac 不能启动已退出的托盘、远程开机、唤醒系统或解除本机暂停。
注销、重启或选择「退出 Luma 计算节点」后，需要再次双击启动。手动暂停会保留到本机点击「继续自动接收」。

## 核验桌面包

准备已经核验的 Luma Windows x64 完整离线运行库（Python 3.11.9、pywin32、CUDA 版 torch）、
至少一套受支持的离线模型和单独的桌面 ZIP。不要使用系统 Python 或仅验证 DPAPI 的精简运行库。
三者放在当前普通用户独用的本地固定盘目录，可复用已有完整运行库。不要从共享盘运行程序。计算节点无需数据库访问权限。
如遇系统阻止或提权提示，停止操作，不解除阻止、不改执行策略或防火墙。

Large 256 只接受 `google/siglip2-large-patch16-256` 的 `787800c8990e6f058423089178e718139608408c` 修订（Apache-2.0）。
使用该模型时，按包内 `README.md` 的模型清单另备六个文件（约 3.56 GB），放入 `D:\Luma2Node\model-large256`。
保留旧版 `model`、`desktop`、快捷方式和配对记录。先手动暂停并退出 Base 224 托盘，再使用新包。
新旧托盘有独立的窗口和状态，双方的 `--quit` 只作用于各自的版本。

在普通 PowerShell 中替换路径，从可信管理员通过独立渠道取得桌面 ZIP 的 SHA-256。逐步核验，新目录须不存在。

```powershell
$ErrorActionPreference = 'Stop'
$zip = 'D:\Luma2Node\windows-desktop.zip'
$kit = 'D:\Luma2Node\desktop-large256'
$python = 'D:\Luma2Node\runtime\python.exe'
$model = 'D:\Luma2Node\model-large256'
$expected = Read-Host 'Desktop ZIP SHA-256'
if ($expected -notmatch '^[a-fA-F0-9]{64}$' -or (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $expected) { throw 'ZIP checksum mismatch' }
if (Test-Path -LiteralPath $kit) { throw 'Use a new directory' }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $kit)
$manifest = Get-Content -LiteralPath (Join-Path $kit 'manifest.json') -Encoding UTF8 -Raw | ConvertFrom-Json
$entries = @($manifest.sha256.PSObject.Properties)
if ($entries.Count -ne 22 -or @(Get-ChildItem -LiteralPath $kit -Force -File -Recurse).Count -ne ($entries.Count + 1)) { throw 'Unexpected file count' }
foreach ($entry in $entries) {
    $file = Join-Path $kit $entry.Name
    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $entry.Value) { throw 'File checksum mismatch' }
}
$manifest.commit
```

若桌面包来自 Luma 2 附加组件套件，核对最后显示的提交号与外层 `REVISION` 一致。任一项不符请停止使用并重新取得完整套件。

## 创建入口并启动

沿用上面的路径。运行库和模型放在其他位置时，只需调整 `$python` 和 `$model`。
先在本机预检 CUDA 和当前用户的 DPAPI。以下示例同时核验 Large 256 并用合成图试运行，仅安装其他模型时跳过两行模型检查，保留同级定位参数 `$model`。通过后创建快捷方式。它只在套件目录内新建 `Luma RTX Large 256.lnk`，同名文件会保留，命令会报错。

```powershell
$tray = Join-Path $kit 'deploy\nv_tray.py'
& $python -I -B (Join-Path $kit 'deploy\windows_worker.py') --check-node
if ($LASTEXITCODE -ne 0) { throw 'Check Windows runtime and CUDA' }
& $python -I -B (Join-Path $kit 'deploy\windows_worker.py') --check-model --model $model
if ($LASTEXITCODE -ne 0) { throw 'Check Large 256 files and GPU' }
& $python -I -B $tray --install --model $model
if ($LASTEXITCODE -ne 0) { throw 'Check desktop kit and shortcut' }
```

在已登录的 Windows 桌面双击套件内的 **Luma RTX Large 256**，可自行把快捷方式复制到当前用户桌面。
首次打开会显示默认浏览器。托盘图标可能折叠在「显示隐藏的图标」内。左键打开管理页，右键显示菜单。
再次双击只会唤回已有管理页。资源管理器重启时，节点会重新添加图标。

| 操作 | 管理页按钮 | 托盘右键菜单 |
| --- | --- | --- |
| 复查环境 | 重新检查 | 检查本机 |
| 手动暂停 | 暂停本机 | 暂停本机 |
| 手动暂停后继续 | 继续自动接收 | 继续自动接收 |

1. 在管理页确认运行库、DPAPI 和 CUDA 检查通过。「已检测到」只表示对应文件存在，收到任务按需核验模型和许可。管理页只监听本机回环地址。
   从托盘重新打开页面，不要转发、记录或收藏带临时令牌的地址。
2. 管理员在 NAS 核对 AI 排除文件夹，按需启用对应队列、授权任务，并生成计算节点配对码。
   首次使用时在管理页填写内网 IPv4 地址、设备端口（默认 7443）、节点名和一次性配对码，点「配对并自动待命」。不要把配对码贴到终端或日志。
3. 已配对节点自动接收 NAS 发布的适用任务。托盘通过原来的认证连接向 NAS 发送能力报告（`jobs.demand`），不为接收任务另开端口。
   先领取普通任务或网格请求，取得有效租约后才加载模型，预热通过才读取图像。其他节点已领取时本机不会预热。
   预热失败时交还尚未读图的租约并撤下对应能力。NAS 暂停、网络中断或游戏让行时会自动重试。
4. 需要停止接收时点「暂停本机」。普通任务已开始处理时收尾，模型预热和临时网格计算可中断。本机暂停保存在状态目录内的 `paused` 空目录中，重新检查或重启不会解除。
   只有在本机点击「继续自动接收」才恢复待命。单独退出托盘不会设置暂停。

配对凭据由当前 Windows 用户的 DPAPI 保护，位于 `%LOCALAPPDATA%\Luma2Large\state\node.dpapi`，
与命令行和旧版节点分开。每次重开会在本机恢复配对，无需再输配对码或 NAS 密码。不要复制凭据到别的机器或账户。配对中断时请管理员检查是否要撤销未保存的授权。
同一账户不要在多个会话中同时使用此节点。

## 批量领取和读取原片

在「均衡」或「全速」模式下，托盘每次最多领取同一模型的四张已评分自动任务。每张照片独立校验、提交和计数。遇到暂停或全屏游戏时交还未处理的任务。
Windows 托盘仅对 Gemma 2 · 560 的已评分自动任务合并向量推理。隔离进程逐张解码，单张解码失败不会改变其他向量的归属。
若 CUDA 报告显存不足，进程缩小批量，在同一 GPU 上重试已解码的画面，直到下次重新加载模型都保留较小批量。
Large 256 不进入已评分自动队列。手动派单和独立的 Large 全库队列仍逐张领取、逐张推理。
人脸候选与 SAM 按张推理，SAM 先处理完该张的网格请求再切到下一张。临时单人网格请求仍走独立授权流程。

当前 Windows 账户已经能读取 `\\<配对 NAS 的内网 IPv4>\media\photos` 时，托盘可直接读取租约指向的文件。
若共享位置不同，可在启动前把本机用户环境变量 `LUMA_SMB_ROOT` 指向同一 NAS 上的共享目录或本机已配置的绝对目录，
应与 NAS 服务的 `/originals` 对应。无需新建映射或输入 SMB 密码。程序只读打开文件，按租约核对长度和 SHA-256，
不枚举图库、不写入共享、不向模型子进程传路径。处理当前照片时最多预读下一张不超过 32 MiB 的原片。
旧版 NAS 未提供直读信息、共享不可用或文件不一致时，仍通过原有认证设备通道逐块取图。领取、回执和结果始终走认证设备通道。

## 选用 EmbeddingGemma 2 · 560

在 Large 256 模型目录的同级准备 `embeddinggemma-2-560`。保持原托盘、Large 256 和姿态运行库的依赖不变。
默认主目录为 `D:\Luma2Node\embeddinggemma-2-560`，应含以下两项。

- `model` 保存包内 `README.md` 第 6 节指定的 14 个模型文件。
- `.venv` 包含独立的 Python 3.11 x64 和 CUDA 12.8 运行库。使用标准虚拟环境时解释器为 `.venv\Scripts\python.exe`，
  使用已核验的嵌入式运行库时为 `.venv\python.exe`。仅在标准虚拟环境中执行第 6 节的安装命令。
  托盘子进程不需要配对凭据，DPAPI 仍由主托盘处理。

启动或复查后，「已检测到」会显示已安装的 Gemma 2 · 560。NAS 须单独授权 Gemma 分析。
取得对应租约后，独立进程复核依赖与权重，用合成图预热 CUDA。只有 768 维单位向量校验通过才会读取任务图像。
校验失败时撤下该模型，其他可用模型仍可接收各自的任务。修复后先暂停，再点「重新检查」和「继续自动接收」。
各模型共用托盘配对记录，队列独立。管理页显示本次运行所有模型的结果和失败尝试总数。

## 人脸候选

按包内 `README.md` 第 7 节核对非商业研究许可，在 `D:\Luma2Node\face-v2\model` 放置两份模型和两份授权说明。
托盘只用同级 `pose-mhr25\.venv\Scripts\python.exe` 的 ONNX Runtime GPU 1.22.0 运行人脸模型，
无需给托盘或语义环境添加依赖。此项不要求安装姿态权重。

检测到文件后，管理页显示「人脸候选 · CUDA」。管理员在 NAS 单独批准新模型后，托盘才能领取对应任务。
独立子进程核验文件并用合成图分别预热 SCRFD-10GF 和 LVFace-B。CUDA 不可用时交还未读图的租约，
撤下人脸能力并保留其他可用任务。检查显卡驱动、姿态环境和模型文件后，在托盘重新检查并恢复。
管理页只显示状态和任务数，身份由用户在图库中确认。

## 选用三维姿态（实验）

仅做语义检索可跳过本节。托盘仍使用原来的 Python 3.11 运行库，未启用姿态时不加载姿态模型。
请另备已获授权的权重、许可文件和独立的姿态运行环境，参见包内 `README.md` 第 5 节。
Windows 测试时的姿态环境使用 Python 3.10.7 x64、`onnxruntime-gpu[cuda,cudnn]==1.22.0`、
`numpy==1.26.4`、`opencv-python-headless==4.11.0.86` 和 `Pillow==12.2.0`。

在语义模型目录（`$model`）的同级准备独立的姿态目录。托盘只检查本机固定位置，管理页不传入路径。

- 普通姿态继续使用 `pose-v4`。解释器为 `.venv/Scripts/python.exe`，`model/` 下放置 `yolox.onnx`、`rtmpose-m.onnx`、`sam-3d-body-vith-body.onnx` 和 `LICENSE-SAM.txt`。
- 需要 SAM 原生网格时，另建同级的 `pose-mhr25`，沿用上述目录结构和四个姿态文件。在它的独立环境中额外安装 `onnx==1.18.0`，在 `model/mhr/` 下准备获授权的 `rig.npz`、`lod1.npz`、`LICENSE.txt`。保留原有 `pose-v4` 和语义环境。

托盘优先检测完整的 `pose-mhr25`。文件缺失或新环境启动失败时可继续使用已安装的 `pose-v4`。无需修改原来的快捷方式。

姿态环境齐备时，「已检测到」显示三维姿态。NAS 明确发布姿态或网格任务后，节点才启动子进程，核验权重和许可并预热 CUDA。
「SAM 原生网格」从「按需核验」变成「可用」后，普通姿态和网格共用一次预热。网格启动失败时，仍可接收能够处理的普通姿态任务。

服务器允许时，节点按当前原片 EXIF 的 35 mm 等效焦距分析，在内存中保留本次选人与网格解码所需中间量，最长 90 秒。
自动任务中，若 NAS 接收姿态后指定要保存的网格，托盘只复用本次识别，逐人解码并提交。无法唯一匹配时跳过，不再下载或重新识别。
未要求缓存时，保留原来的临时选人方式。
网页点「确认分析并预览」授权本次整图处理。仅有一位可选人物时，自动生成并保存该人物的 SAM 网格。必要时会再次发送整张原片，包含同框其他人。多位可选时先选人。同一节点在 90 秒内匹配到本次识别的中间结果时可省去再次下载。网格由 NAS 按文件副本、画面版本和人物保存。
手动暂停会中断网格计算并释放中间量。节点不将网格、照片或选人数据写入磁盘。

同模型的连续任务共用当前进程。收到不同模型的任务时，先释放当前进程，再加载下一套模型。切换模型、暂停、游戏让行和断开连接都可能提前结束选人复用窗口。
Torch 子进程各用一个临时编译缓存目录，正常回收子进程后清理。无需额外设置用户名或共享缓存。

## 本机诊断与退出

在运行托盘的同一用户、同一交互式桌面会话中执行。远程命令行会话无法检查另一桌面的图标。
以下第一行可单独代替双击启动。`--background` 仅跳过打开浏览器这一步，已配对且未暂停的节点仍会自动待命，注销时节点退出。

```powershell
& $python -I -B $tray --model $model --background
if ($LASTEXITCODE -ne 0) { throw 'Check Windows desktop and notification area' }
& $python -I -B $tray --status
```

`--status` 不启动节点，不输出管理页地址、IP、配对码、凭据、设备名或本地路径。
`active` 表示是否发现当前用户会话的托盘窗口，`icon` 表示是否已向系统添加图标。
`running` 表示接收循环正在运行，等待任务时也为 true。未配对时状态为 `idle`，`paired` 为 false。
`task=auto` 表示当前未加载模型，`profile` 和 `model` 为空，`dimensions` 为 `null`。加载或短时保留模型时显示以下配置。

| task | profile | dimensions |
| --- | --- | --- |
| semantic | semantic/Siglip2-787800c8-sRGB2560-v1 | 1024 |
| gemma | semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1 | 768 |
| pose-v4 | pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4 | null |
| face | face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2 | 512 |

`largeAvailable`、`gemmaAvailable`、`poseAvailable` 和 `faceAvailable` 表示对应安装文件齐备且本轮未发现预热或运行失败。
`surfaceInstalled` 表示检测到网格文件，`surfaceAvailable` 表示当前姿态进程已通过网格预热。可选组件失败时 `surfaceFailed` 为 true。
GPU 预检和推理均在独立进程运行。等待任务时每 2 秒查询需求。模型一般空闲 30 秒后释放，有待选人的 v4 结果时可保留至 90 秒期限。全屏游戏、调度暂停、网络断开或任务禁用时释放进程，每 15 秒重试。
`paused` 且 `running=false` 表示本机暂停。服务端暂停时 `running` 仍为 true。
旧版 NAS 明确拒绝新能力报告时，节点先改报 JPEG 和 PNG。若仍不兼容，再撤下人脸任务并保留其他可用模型。
管理页会显示兼容提示。更新 NAS 后，暂停本机、重新检查并继续自动接收，即可重新协商。
出现 `error` 时从托盘查看处理建议。服务过旧、拒绝访问或响应异常时停止自动领取，请核对授权并更新服务后重新检查。
原命令行可按包内 `README.md` 手动选用单一任务，使用自己的配对记录。

```powershell
& $python -I -B $tray --quit
& $python -I -B $tray --status
```

`--quit` 只请求本会话的 Luma 托盘正常退出。等几秒再查，预期 `active` 和 `icon` 为 false，`state` 为 `stopped`。
不需要结束其他 Python 进程。若当前目录有空格或中文，保持使用上面的 PowerShell 变量和调用运算符。

## 升级、回退与移除

从手动选择任务的旧版升级时，先更新 NAS 服务并确认支持 `jobs.demand`。在 Windows 暂停并退出旧托盘，等待 `--status` 显示已停止，再核验新 ZIP 并解压到新目录。
复用现有完整运行库、模型和当前 Windows 用户的配对记录，更新 `$kit` 和 `$tray`，在新目录创建并打开快捷方式。同一会话若旧托盘未退出，再次双击只会打开旧管理页。
旧版手动暂停没有持久记录。首次打开新托盘后，已配对且本机检查通过的节点会自动接收已授权任务。若暂不接收，请先保持托盘关闭，或先暂停 NAS 调度再打开新托盘并点「暂停本机」。
回退前请先暂停并退出新托盘，再打开旧目录快捷方式。旧版仍需手动选择任务并启动，且不会读取新版暂停标记。

要切回 Base 224，先暂停、退出 Large 256，再使用旧目录原来的快捷方式、模型和凭据。
旧版需要兼容的 Base 224 服务端及索引，不能处理 Large 256 队列。不要互换模型目录或复制两版凭据。

移除时先退出，只移除这个版本的快捷方式和套件目录，保留共用的运行库、模型和用户状态。
若要解除配对，先让管理员在 NAS 撤销该计算节点，再移除该节点的 `node.dpapi`。不要清空整个用户状态目录。

## 管理员制作 ZIP

在可信的完整 Git 工作树根目录中执行，指定尚不存在的输出文件。

```sh
python3 -I -B deploy/build_windows_desktop.py windows-desktop.zip
```

命令锁定本地 HEAD 提交，生成源码套件和 `manifest.json`，输出 ZIP 的 SHA-256。
它包含命令行套件的 14 项文件（包内 `README.md` 是命令行说明），另含托盘启动和安装程序、
管理页、控制器、本说明及从 Luma 应用图标提取的四种尺寸。运行库、模型、照片与凭据不打包。
仅做 Large 256 语义任务无需安装姿态依赖。姿态脚本随包附带，使用时需另备运行库和模型。
制作离线运行库和模型前请在仓库中查看 `deploy/WINDOWS_RUNTIME.md` 与 `deploy/JOBS.md`。
