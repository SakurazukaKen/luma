# Luma 2 内网组件

`REVISION` 记录整套组件使用的 Git 提交。先向交付方独立核对 `SHA256SUMS` 的 SHA-256，再在此目录执行以下命令。Mac 使用本机临时签名，签名本身不能证明发布者身份。

```sh
shasum -a 256 SHA256SUMS
shasum -a 256 -c SHA256SUMS
codesign --verify --strict MacWorker/luma-worker
MacWorker/luma-worker verify-resources
```

以上检查无需配对，不启动服务，不读取钥匙串。任一步失败请停用这份文件并重新取得完整套件。各组件均需手动部署，包内不含口令、配对码、图库、容器镜像、模型权重或 Python 运行环境。

默认共享语义版本为 `semantic/Siglip2-787800c8-sRGB2560-v1`，使用 `google/siglip2-large-patch16-256` 修订 `787800c8990e6f058423089178e718139608408c`（Apache-2.0）。六个模型文件约 3.56 GB。每条向量为 1024 个小端 float32，共 4096 字节。旧 Base 模型和索引不能用于此版本。

## Mac 计算节点

适用于 Apple 芯片 Mac，macOS 14 或更新版本。将整个 `MacWorker` 目录保留在受信任的本机位置。搬移请保留文件权限（如用 `cp -Rp`），再运行 `verify-resources`。请勿修改只读的 `Resources`、添加模块或将离线环境放在其中。

在终端进入 `MacWorker`。先在 NAS 核对 AI 排除文件夹、启用相应任务，再通过私密渠道取得一次性计算节点码。将下面的主机地址和节点名换成实际值，只在提示时输入配对码。

```sh
./luma-worker pair NAS_HOST 7443 Mac节点
./luma-worker check --module pose
./luma-worker run --experimental --module pose
```

姿势分析使用系统 Vision。只在管理员已单独安排 v2 任务时使用 `--module pose-v2`。

做语义分析时，先准备可信的 Python 3.11 离线环境，目录下需要 `.venv/bin/python` 和 `model/`。依赖版本和 Large 256 六文件摘要见 `Resources/Semantic/encoder.py` 的 `missing_packages` 与 `MODELS[LARGE_256]`。用 `./luma-worker --help` 离线查看共享版本，再执行 `./luma-worker check` 核对 NAS 调度状态。配对和检查不会启动推理。确认环境与授权后执行 `./luma-worker run --experimental "/本机Large256环境绝对路径"`。

`run` 在暂无任务时退出。需要在当前终端持续等候时用 `serve` 替代 `run`，按 Ctrl+C 停止。配对使用钥匙串服务 `local.sakura.Luma2.devices` 下的 worker 账号。停用时先在 NAS 撤销设备，再执行 `./luma-worker forget`。

## Windows 计算节点

按使用方式选一个 ZIP 交付。通过独立渠道提供 `SHA256SUMS` 中对应的 SHA-256。接收方先核对摘要，再解压到全新目录。不要向任何计算节点提供数据库口令或原片共享权限。

- **桌面托盘版**用 `windows-desktop.zip`，先读包内 `WINDOWS_DESKTOP.md`。核验 `manifest.json` 中的 22 个文件和提交号，提交号应与外层 `REVISION` 一致。已配对的托盘打开后自动接收已授权任务，支持本机暂停。不设开机自启动或系统服务。
- **命令行版**用 `windows-worker.zip`，按包内 `README.md` 做离线检查。`precheck.cmd` 可先看硬件。桌面包已含命令行版清单中的 14 个文件，无需叠加解压。

两版语义推理都需要 Windows x64、Python 3.11、受信任的离线依赖、CUDA 环境和对应的模型。将 ZIP 解压到独立的新目录，用包内的 `--check-model` 命令离线核验模型和 GPU。若旧托盘仍在运行，先手动暂停并退出。新版托盘和命令行分别使用独立的计算节点码配对，保留旧版文件和凭据供回退。

两份 ZIP 都提供另行审批的 Gemma 2 · 560（768 维）脚本与 `requirements-windows-gemma.txt`，按各自说明准备独立 CUDA 环境。姿态与人脸候选脚本也已随包附带。人脸候选使用 SCRFD-10GF 和 LVFace-B Glint360K，生成 512 维单位向量。只用 `pose-mhr25` 的 ONNX Runtime GPU 和 CUDA，模型装在同级 `face-v2\model`。请按 ZIP 内的 `README.md` 另备权重和许可文件，并核对非商业研究用途。

已评分照片的自动任务使用 SAM v4、Gemma 2 · 560 和人脸候选。托盘可处理这三类任务的 JPEG、PNG 和单页 TIFF，旧 NAS 不支持时只领取兼容的任务和格式，不切换到旧版人脸模型。Large 256 沿用手动任务。

## Unraid Server 与 Web

核对 `unraid-server-web.tar.gz` 的 SHA-256，解压到新的私有目录，按包内 `README.md` 操作。保留 `deploy`、`Semantic` 和 `Benchmarks` 的相对位置。若含私有白模，只在授权范围内分发和启用，浏览器离线缓存也会保留该资源。
