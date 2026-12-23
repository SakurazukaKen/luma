# Windows 计算节点 · Large 256、Gemma 2、三维姿态与人脸候选

默认关闭。Windows 可直接连接内网 Luma Server，无需 Git、完整仓库、Mac、Caddy 或本地数据库。
使用独立的 Windows 普通用户，不授予原片共享、数据库或评分权限，不映射 SMB。
限制出站网络只允许内网 Server 的设备端口。节点只按租约接收获准的图像字节，可能含 EXIF。

## 1. 核对套件

从可信管理员单独取得 ZIP 的 SHA-256。先核对再解压到全新的本地目录。
以下核验仅用于命令行 ZIP。使用桌面 ZIP 时，改按 `WINDOWS_DESKTOP.md` 核验，然后在桌面包根目录继续第 2 节。
以下 PowerShell 命令中的地址和路径请替换为实际值。每一步成功再继续。

```powershell
$ErrorActionPreference = 'Stop'
$zip = "D:\Luma2Node\windows-worker.zip"
$kit = "D:\Luma2Node\worker-large256"
$expected = Read-Host "ZIP SHA-256"
if ($expected -notmatch '^[a-fA-F0-9]{64}$' -or (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $expected) { throw "ZIP checksum mismatch" }
if (Test-Path -LiteralPath $kit) { throw "Use a new directory" }
Expand-Archive -LiteralPath $zip -DestinationPath $kit
$manifest = Get-Content -LiteralPath (Join-Path $kit 'manifest.json') -Encoding UTF8 -Raw | ConvertFrom-Json
$entries = @($manifest.sha256.PSObject.Properties)
if ($entries.Count -ne 14 -or @(Get-ChildItem -LiteralPath $kit -Force -File -Recurse).Count -ne ($entries.Count + 1)) { throw 'Unexpected file count' }
foreach ($entry in $entries) {
    $file = Join-Path $kit $entry.Name
    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $entry.Value) { throw 'File checksum mismatch' }
}
$manifest.commit
Set-Location -LiteralPath $kit
```

`manifest.json` 列出 Git 提交号和源码、本文、依赖清单的 SHA-256。保留解压后的目录结构。
使用 Luma 2 附加组件套件时，核对提交号与外层 `REVISION` 一致。
凭据、模型和虚拟环境分别存放在套件目录之外。

## 2. 最简预检和完整 CUDA 检查

### 只看硬件（无 Python，到此停止）

核对 ZIP 后仅在本机新目录解压。以普通用户双击根目录的 `precheck.cmd`，等待一行 JSON，
只复制这一行即可。脚本用系统 Windows PowerShell 5.1 离线运行，不安装软件、不读取节点凭据、
不连接服务器、不写报告。若出现系统拦截提示、请求管理员权限或显示 `LUMA_PRECHECK_UNAVAILABLE`，
请停止。不要解除阻止、修改执行策略或提权。

- x64 表示系统是否为 64 位。nvidia 为 ok 时，在 gpus 中查看 rtx4080super、驱动版本 driver 和总显存 vramMiB。
  只查询系统目录或 NVIDIA 官方工具目录中已有的 nvidia-smi。
- dpapi 为 ok 表示当前用户可用随机字节在内存中完成一次保护和解保护。unavailable 表示该项未能验证。
- linkGbps 只列出已连接以太网和 Wi-Fi 接口的标称速率，可能包括虚拟接口。空数组表示无可用值。
  看到 10 不能证明 NAS 路由、SMB 权限或实际吞吐。

此步不会启动节点，也不检查 Python、CUDA 推理或配对。只有准备部署时才继续单独运行 --check-node。

### 最简预检

只需本机 Python 3.11 x64。创建空虚拟环境后即可检查解压结构和缺失的依赖。
无需下载 wheel、配对或准备模型。只做这一步的用户到此即可停止。

```powershell
py -3.11 -m venv C:\Luma\worker-env
$python = "C:\Luma\worker-env\Scripts\python.exe"
& $python -I .\deploy\windows_worker.py --check-node
```

此时预期退出码为 1，JSON 中 `windows` 应为 true，`missing` 列出待装的包。
如有可信的 pywin32 离线 wheel，可只安装它再检查。预期 `dpapi` 变为 `ok`。
未安装对应的 torch 时 `cuda.state` 为 `missing`，此时尚未检查 GPU。

```powershell
& $python -I -m pip --isolated --disable-pip-version-check install --no-index --only-binary=:all: --find-links C:\Luma\wheels pywin32
& $python -I .\deploy\windows_worker.py --check-node
```

### 完整 CUDA 检查

继续使用以上虚拟环境，另备显卡驱动和可信的 Windows 离线 wheel 目录，含清单中各包及所有依赖。
目录只放一个匹配驱动的 CUDA 版 torch 2.11.0，以及一个适用的 pywin32 构建。
本节点沿用计算包的固定版本，pywin32 沿用本机兼容版本。套件不含 wheel 或模型。

```powershell
& $python -I -m pip --isolated --disable-pip-version-check install --no-index --only-binary=:all: --find-links C:\Luma\wheels -r .\requirements-windows.txt
& $python -I -m pip --isolated check
& $python -I .\deploy\windows_worker.py --check-runtime
& $python -I .\deploy\windows_worker.py --check-node
```

`--check-runtime` 核对 Python、计算包版本及 Windows 的 pywin32 导入。
单独运行 `--check-node` 可在配对前进一步检查本机条件，无需模型。它用一次性随机字节在内存中往返验证
DPAPI，查询首个可见 CUDA 设备，不推理、不读写节点凭据、不连接 Server。只向终端输出一行 JSON。

- `ready: true` 和退出码 0 表示本机预检通过。查看 `cuda.runtime`、`capability` 和 `vramMiB`，
  分别为 torch 的 CUDA 版本、计算能力和总显存 MiB。请在本机确认首个可见设备是目标显卡。
  此检查不验证模型、实际推理、网络带宽或调度。
- `ready: false` 和退出码 1 表示尚有缺口。按 `actions` 修复后重跑本步骤。
  `missing` 列出缺少或版本不符的包。DPAPI 失败时先检查当前用户与 pywin32。
  CUDA 报 `cpu-only` 时更换离线 wheel，报 `unavailable` 或 `failed` 时核对驱动和可见设备。

### 离线模型和推理预检

若已有核验过的完整 Windows 运行库，可直接设置 `$python = 'D:\Luma2Node\runtime\python.exe'`，无需另装依赖。
`--check-node` 报告的目标为 `semantic/Siglip2-787800c8-sRGB2560-v1`，1024 维。它仅验证运行环境和套件支持该配置。
另备获准使用的 `google/siglip2-large-patch16-256`（Apache-2.0）修订 `787800c8990e6f058423089178e718139608408c`。
在独立的本地目录 `D:\Luma2Node\model-large256`（Windows 默认路径）放置以下六文件，约 3.56 GB。
保留原 `model` 目录的 Base 224 文件，不在原目录内解压或替换。

- `model.safetensors`、`config.json`、`preprocessor_config.json`
- `tokenizer.json`、`tokenizer_config.json`、`special_tokens_map.json`

```powershell
$model = 'D:\Luma2Node\model-large256'
& $python -I -B .\deploy\windows_worker.py --check-model --model $model
if ($LASTEXITCODE -ne 0) { throw 'Large 256 inference check failed' }
```

此命令不连接服务器、无需凭据。它按 `Semantic/encoder.py` 的 `MODELS[LARGE_256]` 核对六个 SHA-256，
用合成图在 CUDA 上试编码并验证向量。检查 `ready` 为 true、`device` 为 `cuda`、`dimensions` 为 1024、
`vectorBytes` 为 4096。仅做 CPU 排查时可显式追加 `--device cpu`，CPU 通过只代表 CPU 试运行成功。

## 3. 独立配对

请管理员在 NAS 核对 AI 排除文件夹并启用实验语义队列，确认同一 Large 256 配置，再生成独立的一次性计算节点配对码。
配对时在提示下输入完整计算节点码，不写入命令行或日志。授权凭据由当前 Windows 用户的 DPAPI 保护。
命令行默认使用 `%LOCALAPPDATA%\Luma2Large\state\worker.dpapi`，独立于桌面版的 `node.dpapi` 和旧版凭据。
重开终端可直接用同一账户运行，无需重新配对。不要指定旧版凭据为 `--config`。

```powershell
& $python -I .\deploy\device_client.py pair 192.168.1.10 RTX4080-Large256 --port 7443
& $python -I .\deploy\device_client.py status
& $python -I .\deploy\windows_worker.py --check
```

`--check` 只通过设备 TLS 检查调度和协议。显示 `ready` 时服务端允许处理任务，`paused` 时暂停。
每个工作进程独立配对。自定义凭据文件时，请给所有 `device_client.py` 命令在子命令前加
`--config 私有路径`，给 `windows_worker.py` 的联网命令加同一路径。已有凭据不会被覆盖。
配对中断后请管理员查看设备列表，撤销未成功保存的记录。

## 4. 执行与恢复

显式运行以下命令后，节点先校验模型并预热 CUDA，再领取 JPEG、PNG 或 RAW 配对的 JPG 任务。
命令行保持原有文件格式报告。如需自动处理单页 TIFF，请用托盘版的 SAM v4、Gemma 2 · 560 或人脸任务。

```powershell
& $python -I .\deploy\windows_worker.py --experimental --model $model --serve
```

`--serve` 仅在当前终端持续运行，断网时等待恢复。省略它可在暂无任务时退出。
只提交 1024 维小端 float32 单位向量。旧维度或异常向量会中止计算。
每次读取输入块和编码前会检查全屏 Direct3D 游戏。检测到游戏时交还当前任务并等待，默认每 15 秒重查。
已开始的编码允许完成。游戏检测无法覆盖所有无边框窗口。与新版 Server 配合时，
因游戏交还的任务占一次采样，保留剩余重试次数。按 Ctrl+C 交还任务则计一次中断。
关机或突然断连时，租约到期后由兼容节点接续。
重新打开 PowerShell 时，先进入解压目录并重新设置 `$python` 和 `$model`，再运行上面的执行命令。
解除配对时先请管理员在 Server 撤销设备，再离线运行 `& $python -I .\deploy\device_client.py forget`。

## 5. 可选的姿态任务

两份 Windows ZIP 都随附 `Semantic/rtmpose.py`、`Semantic/sam_body.py` 和 `Semantic/sam_surface.py`。姿态默认关闭。
在解压目录运行 `& $python -I -B .\deploy\windows_worker.py --help` 可离线查看选项，无需配对或模型。
不传任务选项时仍使用 Large 256，原有语义运行库、模型目录和凭据均可保留。

| 命令行选项 | 任务 | 独立模型目录所需文件 |
| --- | --- | --- |
| `--rtmpose` | v3 二维姿态 | `yolox.onnx`、`rtmpose-m.onnx` |
| `--sam3d` | v4 二维姿态和 SAM 3D Body 引导 | 前两份文件、`sam-3d-body-vith-body.onnx`、`LICENSE-SAM.txt` |

只在管理员已授权相应队列时选择其中一项。另备可信的 Windows CUDA 环境，含 pywin32、Pillow、NumPy、
OpenCV（`cv2`）和支持 CUDA 的 ONNX Runtime（`onnxruntime`）及其运行依赖。
`requirements-windows.txt` 和 Large 256 的离线预检不涵盖姿态专用依赖。
模型和许可文件须另行取得并核对授权，文件摘要见上述脚本。运行姿态任务时用 `--model` 显式指定独立目录。
不要覆盖现有运行库或把权重放进解压目录。

如需 SAM 原生网格，另备一套独立的 v4 环境，在其中加装 `onnx==1.18.0`，
在指定的模型目录下补齐 `mhr/rig.npz`、`mhr/lod1.npz` 和 `mhr/LICENSE.txt`。
仍使用 `--sam3d`，节点启动后核验资源，缺少网格依赖时继续执行普通 v4 任务。
新服务端通过 `surfaceSession` 启用单次识别。节点只使用本次完整下载并验证的画面中的 EXIF 35 mm 等效焦距。
未知时沿用原投影。旧服务端不启用此功能，节点也不发送新字段。
NAS 接收姿态后可在 `jobs.submit` 回执中返回非空 `cache`，请求保存本次识别中唯一匹配人物的网格。
节点复用本次结果，按人物分别发送 `jobs.mesh`，随后释放本次中间量。不会为缓存再次读取输入、重新推理或按检测序号选人。
即使单份网格传输中断，已接收的姿态仍算完成。无缓存请求或列表为空时保留临时查看方式。
请在交互预览期间持续运行，可用 `--serve --poll 2`。节点在内存中保存最近一次识别的选人和解码中间量，最长 90 秒。
再次选择时，只有同一任务租约、文件、画面和焦距全部匹配，才能免下载解码选中人物。覆盖、退出、暂停、授权失效或超时将释放中间量。
未命中时只按当前单人网格任务授权重新下载。节点不保存原片或网格，不将网格写入姿态或语义结果。

## 6. 可选的 EmbeddingGemma 2 · 560

此任务使用单独的 768 维向量库和授权。保留 Large 256 与姿态环境。另建本机 Python 3.11 x64 虚拟环境，
用经核验的 CUDA 12.8 离线轮子和 `requirements-windows-gemma.txt` 安装。只在新环境中运行以下安装命令。
模型根目录只放 `google/embeddinggemma-2` 修订 `f9972ac22e696a105c482202646979e33e4b5a1e`
中 `Semantic/embedding_gemma.py` 的 `FILES` 列出的 14 个文件，保留其子目录层级。不要放入缓存或链接。

```powershell
$gemma = 'D:\Luma2Node\embeddinggemma-2-560'
$gpu = Join-Path $gemma '.venv\Scripts\python.exe'
$weights = Join-Path $gemma 'model'
& $gpu -I -m pip --isolated --disable-pip-version-check install --no-index --only-binary=:all: --find-links C:\Luma\gemma-wheels -r .\requirements-windows-gemma.txt
if ($LASTEXITCODE -ne 0) { throw 'Check Gemma wheels' }
& $gpu -I -m pip check
if ($LASTEXITCODE -ne 0) { throw 'Check Gemma dependencies' }
& $gpu -I -B .\deploy\windows_worker.py --gemma --check-node
if ($LASTEXITCODE -ne 0) { throw 'Check CUDA or pywin32' }
& $gpu -I -B .\deploy\windows_worker.py --gemma --check-model --model $weights
if ($LASTEXITCODE -ne 0) { throw 'Check Gemma weights and runtime' }
```

预检通过时 `profile` 为 `semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1`。
模型检查会逐文件校验 SHA-256，以合成图验证 CUDA 上的 float32 推理，返回 `dimensions=768` 和 `vectorBytes=3072`。
使用已核验的嵌入式运行库时跳过安装步骤，把 `$gpu` 指向 `.venv\python.exe`，直接执行两个预检命令。
确认服务器已单独批准 Gemma 分析，再按第 3 节配对、检查调度并按需持续运行。

```powershell
& $gpu -I -B .\deploy\windows_worker.py --gemma --check
& $gpu -I -B .\deploy\windows_worker.py --gemma --experimental --model $weights --serve
```

计算节点只在预热成功后领取 Gemma 任务。出错时不切换为 Large 或 CPU。

## 7. 人脸候选

人脸模型仅供获准的非商业研究使用。其他用途请先另取授权。两个 ZIP 均不含权重。
请从管理员取得以下四个文件，原样放在 `D:\Luma2Node\face-v2\model`。
两份说明文件必须与 `Benchmarks/Faces/detector.py` 中的 SHA-256 相符。

| 模型 | 权重 | 授权说明 |
| --- | --- | --- |
| SCRFD-10GF | `det_10g.onnx` | `SCRFD-README.md` |
| LVFace-B Glint360K | `LVFace-B_Glint360K.onnx` | `LVFace-README.md` |

复用 `pose-mhr25` 的 Python 3.10.7 x64、`onnxruntime-gpu[cuda,cudnn]==1.22.0`、OpenCV headless 4.11.0.86、
NumPy 1.26.4 和 Pillow 12.2.0。按下列命令检查两份权重与许可，并在 CUDA 上分别试运行检测和识别。
检查不连接 NAS，不需要配对或图库。

```powershell
$facePython = 'D:\Luma2Node\pose-mhr25\.venv\Scripts\python.exe'
$faces = 'D:\Luma2Node\face-v2\model'
& $facePython -I -B .\deploy\windows_worker.py --face --check-model --model $faces
if ($LASTEXITCODE -ne 0) { throw 'Check face models, licenses and ONNX Runtime GPU with CUDA' }
```

确认 `ready=true`、`device=cuda`、`dimensions=512`，且 `profile` 为
`face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2`。任一模型或 GPU 检查失败时停止人脸任务，不会改用 CPU 或旧版人脸模型。

管理员核对 AI 排除和模型许可后，在 NAS 运行 `python jobs.py init-face --experimental` 单独批准。
升级会丢弃旧人脸特征和旧租约，保留人工确认、暂停与未完成的手动任务。新模型获准后，已评分且可分析的画面会重新排队。
托盘会自动接收任务，请勿同时开启命令行节点。若只用命令行，使用带有 pywin32 的环境按第 3 节配对，再运行以下命令。

```powershell
& $facePython -I -B .\deploy\windows_worker.py --face --check
if ($LASTEXITCODE -ne 0) { throw 'Check NAS face approval and version' }
& $facePython -I -B .\deploy\windows_worker.py --face --experimental --model $faces --serve
```

人脸任务沿用 SAM 的正向 sRGB 画面和摘要，长边最多 2560 像素。SCRFD 在 960 × 960 画布检测，
再按五个关键点将人脸对齐到 112 × 112，由 LVFace-B 生成 512 维单位向量。
每张照片最多提交 64 组框、眼位、置信度和特征。未检出也算完成。相似人脸仅供参考，模特身份由用户确认。
