# Windows x64 离线运行库（实验）

适合没有 Python 3.11 的计算节点。另备已核验的 [Windows 节点源码套件](JOBS.md#分发独立源码套件)。
运行库只提供 Python 和依赖。模型、配对凭据、照片和源码套件均单独保管。
完整包用于语义任务，不含[可选姿态任务](WINDOWS_WORKER.md#5-可选的姿态任务)所需的 OpenCV 和 ONNX Runtime GPU。姿态依赖请单独准备，保留现有运行库。
普通用户只在新的本地目录解压，无需系统安装、pip、管理员权限或修改 PATH。

## 在 Mac 上制作

在可信的仓库根目录执行。使用本地磁盘，准备约 7 GiB 可用空间。
以下命令显式联网下载 29 个固定发行件，共约 2.63 GiB。仅 Mac 需要访问官方包源。

```sh
work=$(mktemp -d /tmp/luma-runtime.XXXXXXXX)
python3 -I -B deploy/build_windows_runtime.py --download "$work/cache" "$work/runtime.zip"
```

命令输出 ZIP 的 SHA-256。通过独立可信渠道交给节点用户。
默认离线运行。保留缓存后，断网也可生成新的输出文件。

```sh
python3 -I -B deploy/build_windows_runtime.py "$work/cache" "$work/rebuilt.zip"
cmp "$work/runtime.zip" "$work/rebuilt.zip"
```

只想验证 Python 和当前 Windows 用户的 DPAPI 时，在第一条打包命令中加 `--dpapi-only`，
改用新输出文件名 `dpapi.zip`。只需 Python 和 pywin32 两个发行件，约 18 MiB。
完整包与预检包各自解压到新目录。

[锁文件](windows-runtime.lock.json)记录每个发行件的官方地址、字节数和 SHA-256。
Python 使用 [PSF 3.11.9 Windows x64 嵌入版](https://www.python.org/downloads/release/python-3119/)，
摘要取自相应 [Sigstore 记录](https://www.python.org/ftp/python/3.11.9/python-3.11.9-embed-amd64.zip.sigstore)
中 `messageSignature.messageDigest.digest` 的 Base64 解码值。
torch 使用 [官方 CUDA 12.8 索引](https://download.pytorch.org/whl/cu128/torch/)发布的
`2.11.0+cu128` Windows cp311 wheel 及链接中的 SHA-256。
其余 wheel 包括 [pywin32 312](https://pypi.org/project/pywin32/312/) 和传递依赖，摘要取自对应版本 PyPI JSON 的
`urls[].digests.sha256`。更新时按 Windows AMD64、CPython 3.11 的条件核对各 wheel 的
`Requires-Dist` 与[节点要求](requirements-windows.txt)，并重做实机验收。

打包器只读取清单内的发行件。显式 `--download` 只补齐缺件，遇到损坏或不符的缓存即停止。
程序不执行 wheel 中的安装脚本。内置的 `python311._pth` 固定导入目录，
pywin32 的 DLL 放在 python.exe 旁，省去系统注册和启动钩子。
ZIP 中的 `runtime-manifest.json` 列出其他每个文件的相对路径、字节数和 SHA-256。

## 在 Windows 离线核验

将两份 ZIP 复制到本地固定盘。完整运行库 ZIP 约 2.72 GiB，展开约 4.27 GiB，
建议为两者合计留出 8 GiB，另算模型。使用短路径和当前普通用户独占的新目录。
完整检查还需要已有的 x64 Microsoft C++ 运行库和匹配的 NVIDIA 驱动。
如系统阻止操作或缺少前提，停止检查，不解除阻止、不修改执行策略、不提权。

先按[节点说明](WINDOWS_WORKER.md#1-核对套件)核验及解压源码套件。
以下 PowerShell 在该套件根目录运行。按实际位置替换路径。
独立取得运行库 ZIP 的 SHA-256 后，校验、解压并回读清单中的每个文件。

```powershell
$ErrorActionPreference = "Stop"
$archive = "D:\Luma\runtime.zip"
$runtime = "D:\Luma\runtime"
$expected = Read-Host "Runtime ZIP SHA-256"
if ($expected -notmatch '^[A-Fa-f0-9]{64}$' -or (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $expected) { throw "ZIP checksum mismatch" }
if (Test-Path -LiteralPath $runtime) { throw "Use a new directory" }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::ExtractToDirectory($archive, $runtime)
$manifest = Get-Content -LiteralPath (Join-Path $runtime "runtime-manifest.json") -Raw -Encoding UTF8 | ConvertFrom-Json
if (@(Get-ChildItem -LiteralPath $runtime -File -Recurse -Force).Count -ne ($manifest.files.Count + 1)) { throw "Unexpected file count" }
foreach ($entry in $manifest.files) {
    $file = Get-Item -LiteralPath (Join-Path $runtime $entry.name) -Force
    if ($file.Length -ne $entry.bytes -or (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne $entry.sha256) { throw "File checksum mismatch" }
}
$python = Join-Path $runtime "python.exe"
& $python -I -B .\deploy\windows_worker.py --check-node
```

完整包应显示 `ready: true`、`dpapi: ok`、`cuda.state: ok` 和 CUDA 12.8，退出码 0。
预检包应显示 `dpapi: ok` 和 `cuda.state: missing`，退出码 1，此时停止。
这两项检查均不读取配对凭据、连接服务器或加载模型。
同一套完整运行库可供 Large 256 和 Base 224 共用。通过后按[节点说明](WINDOWS_WORKER.md#离线模型和推理预检)运行 `--check-model`，核对 Large 256 输出，再独立配对。
沿用此处的 `$python`，给 Python 命令加 `-I -B`，避免生成字节码缓存。

## 实机核验

以下历史数据使用 Base 224。Large 256 的 CUDA 推理须另行验证。

2026-12-20，Windows x64 在本地新目录逐一回读了 `2f3ac0e` 生成的运行包内 19,237 个文件
和另行准备的 6 个固定模型文件。使用嵌入版 Python 3.11.9 和 torch 2.11.0+cu128，
`--check-runtime` 返回 `dependencies ready`，`--check-node` 报告已就绪、无缺失依赖、DPAPI 正常。
RTX 4080 SUPER 的 CUDA 版本为 12.8，计算能力为 8.9。PyTorch 报告总显存 16,375 MiB。

随后以随机测试数据验证了节点凭据的 DPAPI 写入和读回，删除临时文件后，
用独立的内存配对凭据完成了 [SigLIP 2 实机推理](JOBS.md#siglip-2-实机推理)。
本次只在合成图片上核验运行库、模型和设备协议，未使用生产图库或已有设备凭据。
