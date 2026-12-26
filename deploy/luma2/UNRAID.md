# Luma 2 · Unraid Server 和 Web

独立核对 `unraid-server-web.tar.gz` 的 SHA-256，解压到全新的私有目录，在本文件所在目录执行 `sha256sum -c SHA256SUMS` 并核对 `REVISION`。保留完整目录结构。包内不含镜像、模型权重、口令、私钥和 Python 依赖。

## Compose Manager 离线部署

适用 Unraid 6.12、Docker 24 和 Compose 2.27 的六服务组合。使用独立 PostgreSQL 15，只通过 Unix 套接字和系统用户身份认证。设备服务及 HTTPS 仅向指定的内网 IPv4 发布 TCP 7443、8443。两者共用关闭容器互通和 IP 伪装的桥接网络，这两个选项仍允许访问网关。其余五个服务和可选的第八个服务 Luma-Gemma 均禁用网络。只用于可信内网，不做公网转发。

已有 `luma` 项目请直接看「原项目升级」，跳过首次安装和初始化。

### 准备运行环境

- 将已核验的本机核心镜像标记为 `luma/core:15-alpine-v1`。按源码库 `deploy/preview.sh` 的 `build_image` 准备，需含 PostgreSQL 15 服务端及工具、OpenSSL、Caddy、Python 3 和对应依赖，账户 `postgres`、`lumasvc`、`lumaweb` 的 UID 和 GID 分别为 70、22626、22627。确认数值身份在宿主机上没有无关授权。
- Web 与可选 Gemma 使用本机 Linux x86_64 镜像 `python@sha256:239247b4474bd06f64928957080b8b3f0e6b889288c1d1c9cbe77ad489628254`。分别按 `deploy/Dockerfile.web`、`deploy/Dockerfile.gemma` 核对 Python 3.11 依赖，Web 须含 cryptography 42+。
- `pull_policy` 固定为 `never`。在 NAS 执行 `docker image inspect` 核对上述两个引用及其镜像 ID。升级要先独立校验镜像、依赖和应用版本，避免使用强制拉取或自动更新功能。渲染器只生成文件，不安装运行环境。

### 准备宿主目录

下文以 `R=/mnt/ssd/database/Luma`、`A=/mnt/disk2/library/.luma-archive` 为例。将地址、物理盘、共享目录全部换成实际值。核对 SSD 和归档盘真实挂载、容量及设备号。确保两个根目录隔离且无 SMB 访问权限，原片库与归档不能重叠，尤其注意 `/mnt/user` 也能看到物理盘上的共享内容。原片库只给 22626、22627 读取和进入权限。

| 宿主位置 | 所有者和权限 | 用途 |
| --- | --- | --- |
| `R` | root:root 0700 | 私有 SSD 根，核实物理挂载后新建空文件 `.luma-mounted`，0444 |
| `R/db`、`R/pg` | 70:70，分别 0700、0755 | 空数据库目录和 Unix 套接字目录 |
| `R/data`、`R/cache`、`R/restore`、`R/devices` | 22626:22626 0700 | 持久资料、缓存、试恢复临时空间、仅 Server 可见的设备身份 |
| `R/ca`、`R/run`、`R/previews` | 22627:22627 0700 | Caddy 数据、Web 套接字、预览 |
| `R/encoder` | 22627:22626 02710 | 私有 Gemma 套接字，Gemma 可写，Web 和 Server 只读挂载 |
| `R/surface` | 22627:22626 02710 | 单人原生网格请求的临时 Unix 套接字，Web 可写，Server 只读挂载 |
| `R/public/root.crt` | root:root 0444 | 单独复制给 Web 的根证书 |
| `R/releases/<提交号>` | root 管理，目录 0755、文件 0644 | 解压并核验的完整发行包，`R/current` 软链接指向此目录 |
| `R/lightroom`、`R/models` | 目录 0555，文件只读 | 空 Lightroom 挂载和已授权的模型 |
| `R/runtime/web` | 目录可进入，文件可读取 | 只读 Python 依赖 |
| `A` | 22626:22626 0700 | 独立归档盘，核实物理挂载后新建空文件 `.luma-backup` |

本版 `deploy/unraid/render.py` 已为 Web 和 Server 配好 `/surface`。即使暂不用网格，首次安装和从旧版升级也要先准备此目录，Compose 不会自动创建。核实 SSD 挂载和 `R` 后，仅在路径尚不存在时以 root 新建，任何一步失败即停止。

```sh
R=/mnt/ssd/database/Luma
mkdir -m 0700 "$R/surface" &&
    chown 22627:22626 "$R/surface" &&
    chmod 2710 "$R/surface"
```

已有目录应核对为独立实目录，无符号链接或额外授权。`stat -c '%u:%g %a' "$R/surface"` 应显示 `22627:22626 2710`。保留 setgid 位，让 Web 创建的 `worker.sock` 继承 Server 组，权限 0660。正常空闲时目录为空，勿预建套接字、放入模型或将目录挂给其他服务。

`R/ca` 使用可信 Caddy CA 数据的独立副本，包含 `caddy/pki/authorities/local/root.crt` 和 `root.key`。私钥权限 0600。用 `cmp` 确认根证书与 `R/public/root.crt` 一致，另从可信终端用 `openssl x509 -in "$R/public/root.crt" -noout -fingerprint -sha256` 核对指纹。私钥仅挂给 HTTPS 容器。设备私钥在首次启动时独立生成。

### 可选的 NAS 路径整理

在 Unraid 上启用时，先核对共享目录实际所在的全部磁盘和缓存池。以下示例适用于图库属主为 99:100、原片共享为 `/mnt/user/media/photos`、实际数据分布在 cache、disk1、disk2 的环境。原片目录必须已存在。不要递归修改图库权限。先确认 `R` 位于预期的 SSD 上，再为整理服务单独创建套接字目录。

```sh
test ! -e "$R/paths" && test ! -L "$R/paths" &&
    install -d -o 99 -g 22627 -m 2710 "$R/paths"
stat -c '%u:%g %a' "$R/paths"
```

应显示 `99:22627 2710`。渲染时追加 `--path-disks cache disk1 disk2`。只有 Luma-Paths 按 99:100 读写三处物理图库和自己的套接字目录。它没有网络和数据库挂载。Web 以 22627 身份通过继承组的 0660 套接字请求整理，Web 与 Server 的原片挂载都保持只读。启动后执行 `docker compose exec -T web python -Bs -c 'import path_disk; print(path_disk.call())'`，确认每块盘对应不同设备号。更换阵列或缓存池时先暂停并核对映射。

在 Web 的「任务 → 路径整理」先扫描，再核对每组目标路径。确认没有 Lightroom 目录引用或其他程序同时写入这些文件后提交。关闭网页不影响进度。只在各成员当前物理盘上独占改名，同名冲突不会覆盖。不删除旧目录。故障后先在原批次继续，让未完成的改名与索引重新对齐，再运行图库扫描。撤销也会检查文件有没有变化。

### 可选的 Gemma 2 · 560 查询

在下方渲染命令末尾加 `--gemma`，单独增加 `Luma-Gemma` 及 Compose Manager 图标和管理入口。省略时仍为六服务。两种配置均关闭 Gemma 的全库自动排队。已评分照片的三类任务随各自授权自动补齐。查询服务不负责授权、同步向量或计算图库索引。

**全库补齐另行启用**。管理员确认授权且已初始化 Gemma 后，可在生成的 Compose 项目中把 `server` 的环境变量 `LUMA_GEMMA_AUTO_ENQUEUE` 从 `off` 改为 `experimental`，核对最终配置并重建 Server。渲染脚本直接写入固定值，单改 `.env` 不会生效，重新渲染后需复核。只补齐已在 NAS 整组核验入库的照片，不触发仅在 Mac 的原片上传或本机推理。

- 先在同平台准备 Linux x86_64、Python 3.11 环境。沿用 Web 的固定 Python 镜像与 `R/runtime/encoder/torch` 中的 `torch==2.11.0+cpu`。将 [依赖清单](../../Semantic/requirements-gemma560.txt) 中除 torch、torchvision 外的包及 `torchvision==0.26.0+cpu` 放在独立的 `R/runtime/gemma/packages`。不要替换 Gemma 的依赖。
- `R/models/gemma-560` 只能放获准使用的 `google/embeddinggemma-2` 修订 `f9972ac22e696a105c482202646979e33e4b5a1e` 的 14 个文件。按 [模型清单](../../Semantic/embedding_gemma.py) 的 `FILES` 核对相对路径和 SHA-256，保留子目录，不用链接。模型和依赖只读，允许 22627 进入及读取。
- 容器用 22627:22627，限制 2 CPU、5 GiB，不挂原片、数据库或设备凭据。仅套接字目录 `R/encoder` 可写，Gemma 使用 `/encoder/gemma.sock`。Web 文字查询和 Mac 无法编码时的文字回退使用此服务。升级时请核对 `R/encoder` 的所有者、组和 setgid 位，确保套接字继承 Server 组且权限为 0660。临时截图只在 Mac 编码。按已有向量搜相似和查看缺口无需编码服务。

### 渲染和启动

Mac 构建 76 的归档快速比对优先用 NAS 构建 75 的查询接口。旧服务可通过 SMB 核验，须支持 `archive.samples` 和 `protection.check` 的 `checkInventory`。服务需确认当前设备已同步至最新索引版本。已配对 Mac 通过 `archive.cached` 每次查询最多 128 组。服务只查 PostgreSQL 中的在线状态、可用索引、排除规则与 `public.file_samples_v1`。缺少特征时另用 `archive.samples` 每次补采最多 16 组。沿用构建 72 的缓存，无需重新配对或全库重扫。命中时以最近的索引为准，若曾绕过 Luma 改动原片，建议先完成索引同步再清理。

当原片目录在 `/mnt/user/` 下时，渲染器会把后面的共享名和相对目录写入 Server 的 `LUMA_SMB_ROOT`。其他布局请在 Server 上填入实际 SMB 路径，例如 `library/photos`，省略主机和开头的斜杠。Mac 会核对已配对主机名、挂载的共享和原片根目录。无法确认时暂停自动关联和原片写入。

在 Mac 的发行包根目录用 Python 3.9+ 执行。输出位置必须是全新的目录，默认使用 `deploy/web/luma.png`，也可用 `--icon` 指定核验过的同一图标。

```sh
python3 -ISB deploy/unraid/render.py ./luma \
  --ip 10.21.8.5 --ssd /mnt/ssd/database/Luma \
  --originals /mnt/user/library/photos --archive /mnt/disk2/library/.luma-archive \
  --autostart
```

`--autostart` 将项目的 `autostart` 文件设为 `true`，由 Compose Manager 随阵列启动。省略时写入 `false`，需手动启动。两种方式都保持 Docker 的 `restart: "no"`。不要同时打开单个容器的自启动。项目使用现有宿主路径，缺目录或缺标记时先停止启动流程并核实挂载，勿在空挂载点补目录或标记。缺盘时不能保证整组服务都停下，应逐一检查容器状态。

已有 `luma` 项目请跳到下方「原项目升级」。仅首次安装时，把生成的六个文件作为一个新项目放在 NAS 的 `/boot/config/plugins/compose.manager/projects/luma`。核对项目名、两个 Compose 文件、图标、标签、端口和目录。不要把任何凭据放入项目目录或发行包。首次设置 `admin` 时，另通过受保护通道写入 `R/admin.hash`，root:root 0600。仅含独立强随机密码的单行 Argon2id 校验值，版本 19，内存 65536 KiB，迭代 3 次，并行度 4，盐 16 字节，输出 32 字节。明文密码只交给管理员。

各容器共用公开图标 `https://内网地址:8443/luma.png`。若 Unraid 尚未信任本地 CA，在项目目录用已核验的 256×256 PNG 预填本机缓存。启用 Gemma 时在下方 Restore 后追加 Gemma。以下命令只新建缺失文件，已有文件必须与项目图标完全相同，遇到差异或软链接即停止。

```sh
(
    set -euC
    umask 022
    cd /boot/config/plugins/compose.manager/projects/luma
    for role in Web Server Database HTTPS Backup Restore
    do
        icon=/var/lib/docker/unraid/images/Luma-${role}-icon.png
        test ! -L "$icon"
        if [ ! -e "$icon" ]; then
            cat luma.png > "$icon"
        fi
        test -f "$icon"
        cmp luma.png "$icon"
    done
)
```

在 NAS 私有终端逐条执行，任何失败都应停止。确认当前无同名项目、同名容器或端口冲突。数据库初始化和管理员导入均只执行一次，拒绝覆盖现有数据。

```sh
R=/mnt/ssd/database/Luma
cd /boot/config/plugins/compose.manager/projects/luma
docker compose config --quiet
docker compose run --rm --no-deps -T --entrypoint sh db -s < "$R/current/deploy/unraid/bootstrap.sh"
docker compose up -d --no-build --pull never --wait --wait-timeout 180 web
docker compose exec -T web python -Bs /app/deploy/unraid/admin.py < "$R/admin.hash"
docker compose up -d --no-build --pull never --wait --wait-timeout 600
docker compose ps -a
docker compose exec -T archives python3 -B archives.py status
docker compose exec -T restore python3 -B restore.py status
```

登录验证成功后移除单次传输的 `admin.hash`。首次访问前核对并安装可信根证书，打开 `https://内网地址:8443/`。原片会自动只读扫描，间隔 300 秒。Gemma 全库自动排队关闭。首次使用请先核对 AI 排除，再按模块批准已评分照片的分析。归档首次启动检查核心档和 AI 档，此后每 15 分钟检查，隔离试恢复每周一次。归档不含原片、管理员凭据、设备私钥和 Web CA，须另行保护。试恢复仅使用独立临时目录和只读归档。

- 日常启停通过 Compose Manager 管理整个项目，或使用 `docker compose stop` 和 `docker compose up -d --no-build --pull never --wait`。禁用容器日志，故障时用 `docker compose ps -a`、`docker inspect` 的健康检查结果和上面的状态命令排查。
- 更换密码用 `docker compose exec web python -Bs webapp.py reset`。配对用 `docker compose exec server python3 -B devices.py invite mac` 或 `invite worker`，仅在私有终端查看配对码。

### 原项目升级

沿用原 Compose Manager 项目 `luma`、原目录和设备身份。勿另建项目、重跑 `bootstrap.sh` 或重新导入管理员。构建 41 会补建已评分队列和网格缓存相关表。已有批准的姿态和 Gemma 模块会开始补齐已评分照片。请先暂停或退出旧计算节点，核对 NAS 排除规则与评分范围。以下命令适用于已核对只有 Server 和 Web 需要更新的情况。若跨版本还变更了其他服务、镜像或依赖，先核对其升级要求。

1. 在原项目目录执行 `docker compose exec -T archives python3 -B archives.py pre-upgrade` 并确认成功。该命令只备份核心，另核对最近的 AI 周档。保留保护记录、当前项目六个文件和 `R/current` 的原目标。单独解压核验新发行包，放进新的 `R/releases/<提交号>`。
2. 用新包渲染到空闲的新路径，沿用原 IP、路径和自启动设置，比对六个文件。2.5.0（34）已为 `server`、`web` 配好 `/surface`。按上文核对 `R/surface` 权限，配置一致就原样保留。更早的项目若缺此挂载，按上文准备目录，确认配置仅增加这两个服务的挂载和对应环境变量。启用 Gemma 时另核对两个 Compose 文件中的新增服务与标签。若有其他差异，先停下核实。
3. 关闭对照，等在途任务完成，在原项目目录执行 `docker compose stop web server`。仅在配置有变时更新核对过的文件，然后将 `R/current` 切到新发行目录。逐条执行下列命令，遇到失败即停止。重建使这两个容器重新挂载新版本，其他容器保持运行。

```sh
cd /boot/config/plugins/compose.manager/projects/luma
docker compose config --quiet
docker compose up -d --no-deps --force-recreate --no-build --pull never --wait --wait-timeout 180 server
docker compose up -d --no-deps --force-recreate --no-build --pull never --wait --wait-timeout 180 web
docker compose ps -a
```

启用 Gemma 时，再执行 `docker compose up -d --no-deps --no-build --pull never --wait --wait-timeout 300 gemma`。核对健康、HTTPS 登录、设备与归档状态。其他容器仍可能使用旧目录，请保留。若需回退，先停止新服务与同步，保留升级后的数据库和恢复点，核对旧版能否安全读取新结果。不要用旧程序清理新索引，也不要在原库删表。

### Luma 2 升级核对

1. 验证新版 Server 和 Web 均已启动，再更新 Mac 应用、Windows 托盘和浏览器页面。先保留节点暂停，在「任务 → 队列总览」核对模块、已评分张数和待办。需要暂缓计算时点「暂停全部」，这也会阻止手动任务领单，已领的一张可以完成。
2. 旧人脸特征直接丢弃，不回退旧模型。模特、角色、人工标注和手工样本关联保留。新版本使用 SCRFD-10GF 检测、LVFace-B Glint360K 提取 512 维单位向量。公开权重仅限非商业研究，其他用途请另行取得授权。发行包不携带权重。各计算节点另备两份权重和两份许可文件，核验后再按下节批准人脸模块。
3. 在「设置 → 设备 → 共享图库」用 `invite mac` 配对。已配对且能确认图库时自动同步评分、人工修改、人脸与兼容语义索引。旧回执仅补发 NAS 已核实且没有评分记录的一致正星级。已有清分或冲突不会覆盖。用「图库 → 共享图库」核对进度。断线仍可本机选片。
4. 计算节点另用 `invite worker`。它可按任务接收整张原片及元数据，无权管理图库或队列。Mac 在「设置 → 设备 → 空闲计算节点」开启接单，接电且本机空闲 15 秒后恢复询单，自动分析还须等待同一图库停止选片满两分钟。Windows 托盘配对后自动接单。节点暂停只影响该节点。
5. 核对授权后恢复节点和队列。在 Web「任务 → 队列总览」或 Mac「后台任务 → NAS 分析与派单 → 已评分照片」核对处理节点和进度。NAS 自动为已核验且授权的一致 1–5 星照片补齐 SAM v4 原生白模、Gemma 2 · 560 和人脸候选。清分或评分冲突后停止领取对应的新自动任务，保留已有结果和手动派单。未检出人脸或人体也算完成。
6. Web 进入「人物 → 全部人物」。Mac 在「图库 → 全部人脸管理」改名、设封面、拆分和合并，在 ⌘F 中选人，提交后查全库。断网可用已有索引。人脸组不自动确认模特。

### 分别启用共享结果

在原项目目录按授权选择下列命令。已有姿态模块只需启动新版 Server 并查状态。首次 `init-pose` 要求已有有效 Gemma 审批和分模块的节点报告。Gemma 和人脸要求已有 `luma_ai` 及有效权限快照。初始化命令本身不登记照片，后台随后按已评分范围补齐任务，重复执行返回 `unchanged`，保留暂停状态。若权限失效或遗留记录冲突，先核查旧档，不要用全库 `enqueue` 代替初始化。

```sh
docker compose exec -T server python3 -B jobs.py init-pose --experimental
docker compose exec -T server python3 -B jobs.py status --module pose
docker compose exec -T server python3 -B jobs.py init-gemma --experimental
docker compose exec -T server python3 -B jobs.py status --module gemma
docker compose exec -T server python3 -B jobs.py init-face --experimental
docker compose exec -T server python3 -B jobs.py status --module face
```

配对的 Luma 2 核对删除和 AI 排除后自动交换兼容的 Gemma 向量，无需再次勾选或挂载 SMB。要核验旧白模缓存，请在「图库 → 核验旧白模缓存」确认。本次会读取匹配的 Mac 原片并同步获准的网格、人体关节、相机参数和画面摘要，不上传原片或 Mac 路径。

Web 在「任务 → NAS 分析与派单 → 分析模块」选择 Gemma 2 · 560（768 维）。查看状态不会入队。

- 搜索默认拆分人工条件。勾选「整句作为画面描述」后，整句交给选中的模型，已设置的筛选条件继续生效。搜索结果会列出当前模型的覆盖数，「未分析」只查该模型的缺口。
- 在「筛选」中点「查看当前照片索引」或「查看本页分析」，也可在网格勾选照片后打开「任务」。核对分析模块、所选照片和新增任务数量，再确认优先分析。范围变化后须重新核对。

### 验证单人原生网格

在 Web 单张模式打开「照片转白模」。若提示「造型不可用，已保留原始 SAM」，可继续查看原始网格。已有网格无需计算节点在线，单人直接显示，多人先选定拍摄主体。Mac 同步的单 RAW 无对照图时仅展示网格。Mac 同步未包含的其他人物须回 Mac 生成并同步。

需新计算时使用已配对、获准且有 v4 与 MHR 的 Mac 或 Windows 节点。保留自动或指定节点，点「分析当前照片」后核对整图授权，点「确认分析并预览」。仅有一位可选人物时，自动生成并保存该人物的 SAM 网格。必要时会再次发送整张原片，包含同框其他人。多位可选时先选人。仅本次新建或重排的分析在对照持续可见、授权和版本未变且引导有效时可自动生成。已有节点计算的姿态但缺少网格时，点「生成 SAM 网格（发送整图）」。同一节点可在 90 秒内复用中间结果。生成请求等待领取最多 20 秒，总时限 120 秒。

内部包默认用 Maid 和及肩短发。可在同一网格上切换脸型和发型。底部常驻显示等效焦距，试调透视不会改动缓存。无可用造型时仍显示原始 SAM 网格。网格本身无法读取或生成时提示失败。收起侧栏可结束预览。网格按副本、画面版本和人物存入 NAS 的 `luma_ai`，随 AI 档备份。套接字目录不保存网格。关闭页面或清除 Mac 缓存不会删除 NAS 数据。需要移除时在 NAS 单独清理相应姿态结果，已有归档另按保留规则管理。

## 其他环境使用源码构建

以下是另一套独立安装步骤。要求 Compose 和 Docker Engine 均支持健康检查 `start_interval`。首次构建另需可信基础镜像、系统包和 Python 依赖源。使用专属目录、项目名与端口，不能与上面的项目共用数据库、密钥或归档。

1. 进入 `deploy`，核对项目名、端口、挂载和专用用户不会与现有应用冲突。执行 `(umask 077; set -C; cat env.example > .env)`。设置两个不同的随机数据库口令，保留 `PGHOST=db` 和默认端口，`PGDATA_SSD` 指向空的专用 SSD 目录。容器初次初始化时读取 `init.sh`，修改 `.env` 不会重设旧库密码。
2. 所有宿主目录须已挂载、独立且不互相嵌套。原片库 `ORIGINALS`、`LIGHTROOM`、`MODELS` 对 Server 只读，`DATA` 和 `CACHE` 在 SSD，`BACKUP` 在独立 HDD。后三者给 `LUMA_UID:LUMA_GID` 读写权限。用真实池路径并核实物理磁盘，确认挂载正确后才在私有 `BACKUP` 中建立空标记文件 `.luma-backup`。
3. 用独立、无 SMB 权限的 `WEB_UID:WEB_GID` 读取原片，预建由其独占的 `WEB_STATE/ca`、`WEB_STATE/run`、`CACHE/previews`，权限 0700。设备和 Web 默认绑定回环。启用局域网时填 NAS 固定内网 IPv4 作为 `DEVICE_IP` 和 `WEB_IP`，用防火墙限制 7443 和 8443 到可信内网，不转发到公网。
4. 在同一终端用下列函数固定 Compose 项目和文件组合。先检查配置，确认所有目录和秘密已隔离后再决定启动。仅需设备服务时省略 `-f web.yaml` 并跳过 Web 设置。需要网格时先按下节追加 `-f surface.yaml`。下方启动和设置密码命令仅用于首次安装。

```sh
luma2_compose() {
    docker compose -p luma2 -f compose.yaml -f standalone.yaml -f web.yaml "$@"
}
luma2_compose config --quiet
luma2_compose up -d --build --wait
luma2_compose ps
luma2_compose exec web python /webapp.py reset
```

### 可选的单人原生网格

在 Linux 上使用不同的 `WEB_UID` 和 `LUMA_UID`。预建独立的 `WEB_STATE/surface` 实目录，所有者为 `WEB_UID:LUMA_GID`，权限 02710。沿用上面的函数，在 `-f web.yaml` 后、`"$@"` 前追加 `-f surface.yaml`，并在后续管理命令中保留该组合。先运行 `luma2_compose config --quiet`。首次安装按上文启动，已有项目完成升级前备份后，仅更新这两个服务可用 `luma2_compose up -d --no-deps --build --force-recreate --wait server web`。未添加该文件时仍可读取已存网格，不能从网页请求节点临时生成。Compose Manager 的离线配置已经包含挂载，无需再叠加此文件。

### 首次连接与核对

- Web 管理员为 `admin`，由 reset 交互设置独立密码。从可信 NAS 管理终端用 `luma2_compose exec -T caddy cat /data/caddy/pki/authorities/local/root.crt` 仅导出根证书。用 `openssl x509 -in root.crt -noout -fingerprint -sha256` 核对可信指纹后才在浏览设备安装证书，访问 `https://内网地址:8443/`。私钥保留在受保护的 CA 目录。出现证书警告时停止访问并核实挂载和证书。
- 原生设备直连 7443。按需用 `luma2_compose exec server python /devices.py invite mac` 或 `invite worker` 生成对应角色的一次性配对码。私下交付，勿写入命令行或日志。用同一命令的 `list` 和 `revoke 设备UUID` 查看或撤销授权。
- 通用 Compose 默认关闭自动扫描和 Gemma 全库自动排队。已评分任务按上文分别批准即可。先核对只读原片根与 AI 排除文件夹，手动执行 `luma2_compose exec -T server python /ingest.py scan`。外部新增文件需相隔至少 30 秒的两次一致观察才能就绪。首次批准分析前，管理员先在 luma 库执行 `CREATE SCHEMA luma_ai AUTHORIZATION luma;`。核准全库分析范围后才用 `luma2_compose exec server python /jobs.py enqueue --experimental` 排语义任务，姿势任务另加 `--module pose`。
- 如需 Web 语义查询，在支持 `additional_contexts` 的 Linux x86_64 构建机保留 `../Semantic`，按上文校验模型，放入 `MODELS/gemma-560`，给 Web 用户只读权限。预建 `WEB_STATE/encoder`，属主 WEB_UID，属组为专用的 LUMA_GID，权限 02710，在上述函数的 `"$@"` 前追加 `-f gemma.yaml` 并重新检查配置、构建。通用 Compose 的初始化与状态命令将上文 `docker compose exec -T server python3 -B jobs.py` 换成 `luma2_compose exec -T server python -B /jobs.py`。
- 查备份和隔离试恢复用 `luma2_compose exec server python /archives.py status` 与 `luma2_compose exec restore python /restore.py status`。升级前先用 `luma2_compose exec archives python /archives.py pre-upgrade` 创建核心档。备份不含原片、设备密钥、密码或 Web CA，须另行保护。恢复时用隔离空库，核对保护记录后重新配对，切勿覆盖在用实例。
