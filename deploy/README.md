# Unraid 部署

默认只向宿主机回环地址发布设备端口，无 GPU 依赖。要允许设备直连，请将 DEVICE_IP 设置为 NAS 的固定内网 IPv4 地址，防火墙限制可信局域网，不转发到公网。
在本目录执行 `cp env.example .env && chmod 600 .env`，填随机独立密码和已存在的绝对路径。
Docker 管理员能看到容器环境，限制管理权限。原片、Lightroom、模型目录只读，
数据、缓存、备份目录给专用 LUMA_UID/LUMA_GID 读写权限（默认 99/100）。
使用互不嵌套的目录，不要通过不同共享路径重复暴露同一文件。不要包含子挂载。
SSD 与 HDD 使用真实池或磁盘路径，避免 /mnt/user 聚合视图。
程序核对备份与三个 SSD 目录的文件系统设备号，物理磁盘和介质类型由管理员核实。
**部署或升级前**核实 BACKUP 已挂载到独立 HDD，在该私有目录创建空文件
`.luma-backup`。详见[跨池滚动备份与恢复点格式](ARCHIVES.md)。
隔离演练服务 restore 使用 CACHE 临时空间，详见[每周试恢复](ARCHIVES.md#每周隔离试恢复)。
独立 archives 服务执行归档，缺盘时检查 `docker compose logs archives` 和
`docker compose exec server python /archives.py status`。

## 复用 PostgreSQL

PGHOST 指向受信任隔离网络内的 PostgreSQL 15+，按需设置 PGPORT。
仅使用 luma 库与同名无角色成员关系的普通登录，要求 plpgsql，pgvector 可省略。
由管理员在维护库用 psql 创建，已有同名对象先核实归属。通过实例访问控制限定此登录仅可连接 luma，
尤其注意其他库默认的 PUBLIC CONNECT。服务不会修改全局配置。

```sql
CREATE ROLE luma LOGIN;
\password luma
CREATE DATABASE luma;
\connect luma
REVOKE ALL ON DATABASE luma FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE luma TO luma;
GRANT USAGE, CREATE ON SCHEMA public TO luma;
```

执行 `docker compose up -d --build --wait`。用 `docker compose logs server` 定位失败，
修正后追加 `--force-recreate` 重建。容器内可执行 `python /server.py --database-only` 单独诊断数据库。

## 独立实例

保留 PGHOST=db，另设 ADMIN_PASSWORD 和专用空 SSD 目录 PGDATA_SSD。
使用 `docker compose -f compose.yaml -f standalone.yaml up -d --build --wait`，
重建追加 `--force-recreate`。仅首次初始化执行 init.sh，后续更改环境变量不会重置数据库密码。

两种部署方式的入库扫描都需要在 luma 库中创建会话临时表。升级已有实例时，
若检查提示缺少 TEMPORARY 权限，请由管理员在该实例运行
`GRANT TEMPORARY ON DATABASE luma TO luma;`，再重建服务。保留原有数据目录。

## 配对与撤销

Compose 的 server 启动时检查挂载和数据库，在 SSD 数据目录下创建私有的
`devices/identity.pem`（目录 0700、文件 0600）。这是独立设备 TLS 身份，禁止通过共享目录
分发私钥。容器重建要保留 DATA 和数据库。保护该目录的备份，若身份丢失或泄露，
撤销原设备、替换身份并重新发码。设备连接与 Caddy、Web 根证书、SMB 登录相互独立。

登录内网 Web 后打开「设置 → 设备配对与授权」，选「配对 Mac」或「配对计算节点」。
每次生成配对码或撤销设备都需重新输入管理员密码。配对码十分钟内限用一次。
请在切换页面前复制完整配对码。收起设置、切到后台、断网或到期时页面会清除显示，
已复制到系统剪贴板的内容请在配对后自行清除。点「完成并刷新」核对设备类型、名称、
编号末八位和最后活动时间。撤销时请先核对编号，同名设备的授权相互独立。

新 Server 启动时会向专用数据库登记设备证书的公开指纹，Web 不挂载设备私钥。
若已更新代码但原设备服务仍在运行，先确保备份服务已采用新的授权表排除规则，
在可信 NAS 终端运行下面一条命令，再刷新列表。它只在 Server 容器内核对本机监听端的证书，
不会重启设备服务、替换身份或重置已有配对。普通 Compose 安装用 `docker compose exec server python /devices.py publish`。

```sh
docker exec Luma-Server python3 -B /app/deploy/devices.py publish
```

在可信 NAS 终端按需执行以下命令。独立实例请将 `docker compose` 换成前述双文件命令。

```sh
docker compose exec server python /devices.py invite mac
docker compose exec server python /devices.py invite worker
docker compose exec server python /devices.py list
docker compose exec server python /devices.py revoke <设备UUID>
```

每次 invite 输出一个含服务器证书指纹和 256 位随机凭据的完整配对码，十分钟内仅限指定角色
使用一次。只经可信私密渠道交付，不要发到日志或作为命令行参数。列表给出 ID、名称、角色、
最近活动 UTC 时间和授权状态。active 表示授权有效，不代表在线。撤销完成后新请求一律拒绝，
无法远程擦除离线副本。配对中断、凭据未能保存或更换设备时，检查列表并撤销旧记录。

- Mac 在「设置 → 设备」输入内网主机、端口（默认 7443）、名称和完整 Mac 码，点「立即配对」。
  可点「检查授权」。Luma 2 图形端的两种配对分别保存在[当前用户的独立目录](luma2/README.md#数据边界)，普通版和独立 Mac 命令行节点使用钥匙串。忘记凭据只清除本机副本。
- 计算节点复制 `device_client.py`，使用 Python 3.9+。Windows 在节点独立环境安装
  `pywin32`，用当前用户 DPAPI 保存凭据。执行
  `python device_client.py pair 192.168.1.10 工作站 --port 7443`（改为实际地址）
  并按提示输入 Worker 码。用 `python device_client.py status` 检查授权。
  配对只新建文件。已有凭据不会被覆盖，路径冲突时也不会消耗配对码。可用
  `python device_client.py --config 路径 pair ...` 单独配对。先在 Server 撤销设备，
  再用 `python device_client.py forget` 离线移除本机凭据，使用自定义路径时同样在子命令前加 `--config 路径`。
  默认凭据位于 Windows 用户的 LocalAppData 或其他系统用户主目录下的 `.luma/worker`，
  非 Windows 路径使用 0600 权限。不要授予节点数据库口令或原片写权限。

Mac 和 Windows 独立计算节点的配对、实验语义索引和 Mac 人体姿态任务、Web CPU 查询及 Mac 离线索引同步见 [JOBS.md](JOBS.md)。
Windows 可使用[独立源码套件](JOBS.md#分发独立源码套件)，按[节点说明](WINDOWS_WORKER.md)在配对前离线检查 DPAPI 和 CUDA。

### 扩展设备操作

原生客户端和 Python 客户端均强制 TLS 1.2+。Swift 在 Network.framework 验证回调，
Python 在 TLS 握手后、发送任何凭据前，对照可信配对码核验叶证书 DER 的 SHA-256。
使用固定证书作为服务身份，不走系统 CA 或域名校验。替换证书后需要重新配对。
每个连接只收一条 `LUMA1 ` 前缀的 JSON 行（op、payload、token），响应为 result 或 error
的 JSON 行。仅 [jobs.input](JOBS.md#设备接口) 可显式请求在响应行后附带一个二进制块。
单条含附加块上限 4 MiB，大批量操作需分页。HTTP、Cookie、Web 管理请求无入口。
服务端只保存凭据摘要。除配对外，两端可检查本设备 status。只有 Mac 能读取 library.sync。

- Mac 后台线程使用 `try MacDevice.saved()?.call("status")`，Python 使用
  `DeviceClient.load(path).call("status")`（path 是 pathlib.Path）。可传第二个参数字典。
- `devices.py` 的 handlers 按服务端授予的角色显式注册操作，默认拒绝。回调签名为
  `handler(db, device_id, payload) -> dict`。使用当前事务和已验证的设备 ID，勿自行提交。
  认证和执行持有同一设备的行锁，撤销与操作串行。Worker 只增加获准任务相关操作。
- 其他服务端模块通过 `with server.database() as db:` 使用专用事务，搜索路径仅有
  pg_catalog，业务表显式写 schema 名。SQL 语句默认超时 5 秒。新服务端文件需同步加入
  Dockerfile 与 .dockerignore 白名单。

## 隔离验收

- `python3 -m unittest` 在无挂载的开发机执行。
- 在有 PostgreSQL 16 工具和 Dockerfile 所列 Python 依赖的开发机，以普通用户运行
  `sh test_database.sh`，使用临时私有 PostgreSQL Unix socket、OpenSSL 和回环随机端口测试并发配对、撤销、重启、角色与浏览器隔离。Mac 还会用 swiftc 构建真实客户端验证指纹和授权，不写系统钥匙串。
- 在专用 Linux Docker 测试机运行 `sh test_compose.sh /mnt/test-ssd /mnt/test-hdd`，
  两个目录均为独立可丢弃文件系统中的绝对路径。脚本创建临时子目录、重建独立实例、
  模拟缓存权限和备份挂载错误，结束时关闭容器，保留测试文件供检查后清理。

## NAS 只读入库

首次扫描前确认 ORIGINALS 指向正确、已挂载的 NAS 全量备份库。当前一个 Luma 数据库
对应一个根目录。Server 不创建原片目录，不改原片，也不跟随符号链接。以下命令在
deploy 目录执行。独立数据库仍需使用上述双文件 Compose 命令。

### 自动检查新备份

在 `.env` 设置 `LUMA_SCAN_INTERVAL=300`，用原有的 Compose 文件组合执行
`up -d --build --wait`。Server 启动时检查一次，每轮结束后等 300 秒再检查。
首次发现照片时（包括此前只扫到空目录），如有等待稳定的照片，下一轮最多等 30 秒，此后恢复配置的间隔。
有效间隔为 1 至 86400 秒。默认值 0、未设置或配置无效时关闭自动扫描。修改后重建服务。
每轮都会遍历目录，大图库请按硬盘负载增加间隔，停用重复的外部扫描计划。

Mac 完成整组备份后即可退出。NAS 独立核对传输记录、指纹和拍摄参数，Web 可浏览已就绪的照片。
自动入库无需 AI 库、模型或计算节点。已获准的模块会自动补齐[已评分照片的三类任务](JOBS.md#已评分照片的自动任务)。Large 全库[自动排队](JOBS.md#自动排队)另行设置，默认关闭。
在 NAS 分别启用语义索引或人体姿态后，可在 Web「分析管理与设置」里为所选模块[优先分析当前照片或当前页](JOBS.md#优先分析新照片)。

首次接入没有传输记录的已有图库时，第一轮先记录文件信息，等待稳定。自动扫描按同级目录名和文件主名
倒序处理，日期目录会优先检查近期照片。每批最多 32 个完整照片组，整组核验后随批次提交，Web 和 Mac
可立即读取已就绪部分。中断后重新遍历目录，未变的已核验组复用指纹。整轮成功后才更新上次成功时间。

首次完整遍历后，Web 日期栏和普通图库也会列出已观察至少 30 秒的候选组，包括日期目录下各层子目录。
浏览时逐组核对文件状态，预览优先读配对 JPG。选中照片后优先核验这一组，后台按原顺序继续扫描。
候选组在核验前各计一组，核验后按照片身份去重，数量可能减少。传输中、空文件和已删除的组不参与。
升级此功能时请一同更新 Server 和 Web。正在处理的批次可重新读取，已提交的未变组保留原摘要。

登录 Web，在「分析管理与设置 → 只读入库」点「刷新进度」，查看本轮已检查组数、上次成功时间和
就绪、等待稳定、传输中组数。扫描中显示已提交的清单，包含此前就绪且本轮还未检查的组。
组数按存储位置统计，同一照片的多份副本在图库可能合并。
Linux PSI 最近 10 秒的 I/O 等待占比达到 20% 时推迟本轮，其他扫描正在运行时也会等待下次检查。
卷离线或扫描失败时按面板时间重试。请先核对挂载、目录权限、传输状态和 `docker compose logs server`。

### 手动检查与完整核对

```sh
docker compose exec -T server python /ingest.py scan
docker compose exec -T server python /ingest.py list --limit 100
docker compose exec -T server python /ingest.py scan --full
docker compose exec -T server python /ingest.py list --after 123
```

- 每次 scan 遍历目录，默认复用成员、设备、文件号、长度、修改和状态变更时间均未变的
  已入库指纹。空闲时可手动加 --full 逐文件重新计算 SHA-256。与其他扫描冲突时手动命令报错退出。
- 同目录同主名按 Mac 的扩展名规则分组，附带 XMP、ACR。跳过隐藏目录、隐藏照片、
  #recycle 和没有照片的附属文件。外部新增、移动或替换后，需至少两次相隔 30 秒的
  一致观察，期间为 settling。扫描中发生变化时，丢弃未提交的读数并重新检查该目录一次。持续变动、目录不可读、
  只读挂载缺失或根设备号和目录文件号变化时扫描失败，保留已记录的清单并标为离线。
  核对挂载后再次扫描。更换卷或重启导致标识变化时，需先人工核对卷身份，当前不自动改绑。
- 新版 Mac 备份会在首个新文件出现前写入同目录隐藏 JSON 记录
  `.luma-transfer-<主名小写 NFC 的 SHA-256 前 16 字节十六进制>`。整组回读后才原子写入
  complete 和逐文件 sha256。未完成的组保持 transferring，按原清单重试备份，切勿手动
  删除标记。仅完整记录与现有成员和摘要全部相符才可立即入库。后续外部编辑需重新等待
  稳定。旧版 Mac 没有传输记录，升级前应先核对未完成的历史传输。
- list 输出 JSON。online 为上次扫描的可用性，count 为已记录 ready 组数，卷离线时仍可
  查上次清单。仅完整遍历成功后，未找到的组才标为 missing，不能据此删除原片或评分。
  只有 online 且 ready 的副本可作为后续处理候选。读取或提交任务时仍需核对当前权限、
  排除范围、版本和摘要，任何一项变化都要丢弃旧输入。

同步模块在初始化时调用 `ingest.install(db)`，在已授权事务里调用
`ingest.page(db, after=0, limit=100)`，与 list 格式一致。groups 按 revision 递增，
每条含 location（相对目录和小写主名）、state、revision 和 files。仅 ready 返回文件
相对路径 path、字节数 size、与 Mac PhotoEvidence 一致的 Base64 sha256。location 标识
位置，照片身份仍需使用照片文件的摘要。每页持久化后用该页最后一条记录的 revision
继续，顶层 revision 为当前最大版本。每个位置仅保留最新状态，重连可从 0 重新核对。
离线时暂停消费，切勿依据缺页清除本地记录。

`sh test_database.sh` 在隔离 PostgreSQL 中验证入库、替换、掉线与分页，macOS 还会
构建真实传输写入器，在写入和回读前后模拟进程退出。Linux 双盘挂载测试见 test_compose.sh。
`sh test_web.sh inventory` 用合成图库、独立数据库和回环 TLS 验证自动入库、卷替换及恢复、
负载控制和可选的语义排队。`sh test_web.sh roundtrip` 还会验证 Mac 退出后整组备份自动进入 Web。

## Mac 离线快照

在「设置 → 设备」配对并确认与 ORIGINALS 对应的原片根目录后，Luma 2 自动同步，重连时自动续传。「图库 → 共享图库」可立即核对。未挂载 SMB 时仍可通过设备服务交换评分与索引，原片传输等待文件连接。
按 Mac 的主照片 SHA-256 对应身份。索引请求发送游标和保护记录版本，不接收 Mac 绝对路径或缓存配置。
首次同步前自动备份评分库。客户端每页在单个 SQLite 事务里更新索引、排除范围、进度和游标。
未到末页不更新上次成功时间。共享索引不保存评分副本，重建时保留本机评分历史。

每页重新验证设备。Server 先发失效的位置（含删除和同路径换图），再发新增和更新后的照片组。
每页附带完整的普通与 AI 排除目录。已撤销设备不能继续下载，撤销不会抹去其本机数据。
服务端为每台 Mac 保留当前和上一次请求的检查点，响应丢失可重放。游标缺失、
配对设备变化或服务端回退时，重建当前来源的快照。NAS 标为离线时保留 Mac 当前进度。

管理员可调整共享排除目录。目录相对于 ORIGINALS，使用 `.` 指整个原片根。
两种排除独立设置，均包含子目录。以普通排除和 AI 排除分别执行以下命令。

```sh
docker compose exec -T server python /ingest.py exclude 260104
docker compose exec -T server python /ingest.py exclude --ai 260104/私人
docker compose exec -T server python /ingest.py exclude --remove 260104
docker compose exec -T server python /ingest.py exclude --ai --remove 260104/私人
```

普通排除与 Mac 本机规则合并，允许浏览和手动评分。共享 AI 排除按 NAS 相对目录管理。
Mac 提交回收、恢复和永久删除的 NAS 相对位置、文件名、摘要、记录编号与核验版本。恢复或同一路径的新副本须经 Server
扫描核验才能重新入库。未挂载和扫描缺失不会启动永久删除的保留期。设备服务每分钟检查一次最后副本已永久删除满 30 天的派生结果。

设备接口先核对 `protection.sync` 返回的规则、历史排除、删除和主动清理版本。Mac 在可替换的
索引外保留版本凭据，完成本机清理才发送 `protection.ack`，之后才能合并索引和评分。
Mac 打开共享图库及此后每 30 秒检查一次。共享原片分析和参考图读取还需要实时核对服务授权。离线检索沿用上次结果。
Mac 的「共享清理」会暂停分析并清除发起时已配对设备的语义向量、人脸特征与坐标、姿势估计、索引和画面摘要。管理员可通过 `devices.py list` 查看 `cleanup` 回执。
`processed` 表示该设备已确认当前保护记录，`pending` 表示尚未确认，可能离线。
`revoked` 表示已禁止服务端访问，无法确认本机擦除。旧客户端和未实现清理回执的节点
不会自动标记为已处理。

计算节点的服务端处理程序须在已认证事务中取得 `protection.epoch(db)`，领取和提交时都调用
`protection.authorize(db, location, revision, expected_epoch)`。仅返回当前获准副本的文件清单，
失效时返回 `None`。另须核验模块、模型参数和实际读取的字节。若派生存储安装了
`public.ai_reconcile(bigint)`，规则变更事务会传入新版本号，同步撤销旧任务、清理失权结果。
`ai_policy` 中该版本的 `clearing` 非空表示主动清空。任何清理错误都使事务回滚。

运行 `sh test_database.sh --protection` 验证回执、失权和离线重连。macOS 可通过
`SEMANTIC_RUNTIME` 指定已准备的可信离线环境，额外实测同画面复用、旧任务与备份重放。

运行 `sh test_database.sh` 会用临时 PostgreSQL、TLS、合成照片和隔离的 AppKit 客户端验证
首连备份与匹配、离线冷启动、增量中断后重启、旧游标重建、撤权、排除及换图保护。

## 可选的内网 Web 登录

Web 使用独立的 `web.yaml`。Mac 和计算节点直连设备端口，不用安装 Web 根证书。只给浏览器
开放 NAS 固定内网 IPv4 的 TCP 8443，在防火墙限制可信局域网，不开放 HTTP，不做公网转发。
浏览器通过 Caddy 访问页面、静态资源、API、WebSocket 和预览。Web 进程只监听私有 Unix
套接字。Caddy 不挂载数据库、原片、设备凭据或预览目录。

1. 将 env.example 末尾的 Web 设置加入 .env。WEB_IP 默认只允许本机访问，改为实际地址，
   例如 192.168.1.10。WEB_STATE 选独立的本机 SSD 目录，禁止 SMB 共享。为 WEB_UID 和
   WEB_GID 预留专用账号和组。该账号需要读取 ORIGINALS 和写入 CACHE/previews 的权限。
   两个目录须分开，缓存不得位于原片目录下。下例使用 1101 和示例路径，请按实际设置替换。
   在 NAS 本地管理终端准备**新目录**，不要覆盖已有 CA 或修改其他应用目录权限。
2. 在 deploy 目录启动服务并设置唯一的 admin 密码。独立实例使用
   `docker compose -f compose.yaml -f standalone.yaml -f web.yaml`，PGHOST=db、PGPORT=5432。
   使用已有实例时省略 `-f standalone.yaml`。后续管理沿用相同的 Compose 文件组合。

```sh
install -d -m 700 -o 1101 -g 1101 /mnt/cache/luma/web/ca /mnt/cache/luma/web/run /mnt/cache/luma/cache/previews
docker compose -f compose.yaml -f web.yaml up -d --build --wait
docker compose -f compose.yaml -f web.yaml exec web python /webapp.py reset
```

3. 在已认证的 NAS 管理终端只导出根证书，记录 SHA-256 指纹。通过可信渠道传送公钥证书，
   在客户端核对指纹一致后再安装并启用对此根证书的信任。只在需要 Web 的设备上执行。
   不要通过未验证的网站获取根证书。信任根证书意味着设备也会信任由其签发的其他证书，
   妥善保护 CA 目录和离线加密备份。私钥不得复制到浏览器设备。

```sh
cert_dir=$(mktemp -d)
docker compose -f compose.yaml -f web.yaml exec -T caddy cat /data/caddy/pki/authorities/local/root.crt > "$cert_dir/luma-web-root.crt"
echo "$cert_dir/luma-web-root.crt"
openssl x509 -in "$cert_dir/luma-web-root.crt" -noout -fingerprint -sha256
```

4. 访问 `https://192.168.1.10:8443/`（换成 WEB_IP）并登录。如果出现证书警告，请停止，
   核对地址、时间、根证书指纹和信任设置。Caddy 使用内部 CA 自动签发及续期 IP 证书。
   保留 WEB_STATE/ca，重建时用 `up -d --force-recreate --wait`，重建后再次核对指纹。
   如果 CA 意外改变，先检查挂载。若丢失或泄露，先在各设备移除旧根信任，隔离旧密钥，
   通过新的私有目录重新签发并再次核验。可单独执行 `stop caddy` 暂停 Web。

初始状态无默认密码。忘记密码时在 NAS 管理终端再次执行上面的 reset 命令。
网页改密和 NAS 重置都需两次输入相同的新密码。密码可以很短，也可以只用数字或中文，
不能为空，最多 256 个字符，不含换行符或空字符。
管理员密码经 Argon2id 哈希后保存在 Luma 库，服务器只保存
随机会话凭据的摘要。连续失败五次后需等一分钟。浏览器会话最长 12 小时，退出会注销该
会话。重置会撤销所有浏览器会话，已连接的 WebSocket 周期复查授权，设备配对不受影响。
恢复数据库备份后，**在重新开放 Caddy 前**重设密码，避免恢复旧凭据。

正式 Unraid 套件把公开根证书单独只读挂载为 `/run/luma-public/root.crt`。可在登录页或
「设置 → HTTPS 连接」下载 `/Luma-CA.crt`。安装前，分别核对下载文件、页面和可信 NAS 终端
提供的 SHA-256 指纹。若挂载缺失、文件包含额外内容或证书无效，下载入口会提示联系管理员。
「设置 → 修改密码」需输入当前密码。保存后，所有浏览器都需重新登录，本机待同步评分继续保留。
从同地址的试用站切换时，正式图库使用独立的评分队列、预览和偏好设置，保留原有试用数据。

### NAS 网格与单张

启动上面的 NAS 只读入库。普通浏览按索引里的拍摄日从新到旧排列，同一天从早到晚，同秒按文件名自然升序。只有日期的排在当天末尾，缺少日期的排在列表末尾，同等条件按路径降序。每页 72 组，打分不改变排序，不为排序读取原片。
侧栏支持顶层日期和年份下的日期目录，识别 YYMMDD、YYYYMMDD 和 YYYY-MM-DD 及其场次后缀。直接点日期即可筛选，不用等全库核验。
核对当前照片时可继续翻图。此时点星级，页面等原片身份核实后再写入评分队列。如发现已有评分记录，
请看清当前星级后重新选择。候选照片离线时不能修改，筛选、相册和同步只使用已核验的身份。
点击缩略图或按 E 进入单张，左右键或两侧箭头翻片，G 返回网格。用 I 查看照片信息，
可单独收起胶片带。Z 切换原大，可滚动查看局部。预览失败可重试，扫描发现原片被替换时普通图库会更新列表。

Web 和 Server 挂载同一只读 ORIGINALS。页面和胶片带复用长边最多 480 像素的缩略图，
不同设备共用长边最多 2560 像素的浏览预览。优先使用配对 JPG，无法解码时尝试主照片。
照片信息优先读 RAW，用 JPG 补充。原大按需返回全尺寸 JPEG，不保存原大缓存。
网格优先读取尺寸和比例合适的相机内嵌缩略图。单张预览和原大始终读取主画面。
服务端在 `CACHE/previews` 下按输入摘要存放已核验的 `v1-thumb-*.jpg` 和 `v1-preview-*.jpg`。
候选只缓存缩略图，按卷、路径和文件戳区分，存为 `v1-observed-thumb-*.jpg`。核验后首次复用时可直接改名。
这些文件可再生，不备份，当前没有自动清理。原片移动或替换后可能留下旧缓存，需留意 SSD 可用空间。

### 智能相册与续选

- 在 Mac 侧栏或 Web 图库面板打开「智能相册与续选」。先选好范围、筛选和照片，再选择路径升序或降序。
  点「保存续选位置」记录当前照片身份。在另一端打开上次记录即可定位，即使文件改名或页码变化也能继续。
  记录以最后一次送达为准。照片被移除、仅本机可见或已经不符合条件时会提示原因。
- 填写名称再点「保存智能相册」会新建一组动态条件。同名普通相册、收藏、评分互相独立，不复制原片。
  Mac 可先用 ⌘F 设置与、或、排除及范围。Web 可在当前条件上追加文件名或相对路径，选择星级或配对状态。
  每次打开按最新索引重新求值。Mac 选「全部照片」可涵盖本机与 NAS，Web 只能查看 NAS。
  绝对路径、备份和 Lightroom 状态不参与共享，布局与快捷键留在设备上。
- Mac 离线可保存和使用记录。Luma 2 按保存面板提示共享兼容条件。人脸组、语义和非路径排序等仅存本机。Web 读写共享记录需要联网。
  共享记录包含条件文字和相册名称，请勿包含私人信息。仅本机照片的身份留在 Mac。
  升级后先运行一次 NAS 入库扫描，补齐现有照片的拍摄参数索引。未知参数不会命中严格条件。

### 触控选片

- 点左上角的图库面板按钮切换筛选与偏好设置。默认深色、右手布局，点「浅色模式」或「左手模式」
  切换。浏览器允许本地存储时，两项偏好会保留在此设备上。手机单张默认收起图库和胶片带。
- 左右滑动翻片，上滑展开照片信息，下滑返回网格。单击画面隐藏或恢复工具栏，
  双击局部放大或还原，双指缩放浏览预览。放大后单指平移，回到适应窗口后再翻片。
  需要检查原始像素时点「原大」或按 Z，点「适应」回到全图。
- 在触控板上，单张适应窗口时可双指左右或上下滑动。照片跟手移动，轻滑或滑到尽头会回弹，
  快甩或滑过足够距离后翻一张。启用系统「减弱动态效果」时直接切换。捏合放大后双指平移。
  在网格上滚动浏览、捏合调整缩略图大小，在胶片带上横向或纵向滚动只移动胶片带。
- 长按单张画面打开「整理」。长按网格缩略图进入多选，点其他缩略图增减选择。
  「全选本页」只选当前范围中本页可见的照片。「查看所选」只浏览这些照片，返回网格可继续调整。
  多选期间暂停单张评分和整理，点「取消多选」恢复。
- 点「批量修改」可改分、清分、追加、移除或覆盖标签。用逗号分隔多个标签，覆盖时留空会移除全部无冲突的标签。
  核对变更数、跳过数和每张照片的变化，取消勾选例外再应用。整批先写入本地队列，再逐项同步。
  在本页会话中点「撤销」可整批恢复。其他端已更新的字段保留新值，冲突列表会显示照片和字段。
  关闭页面后待同步记录仍可重试，撤销按钮只作用于当前会话。

### 连拍锁图对比

- 单张模式点「对比」锁定当前照片。参考图暂时从胶片带移出，用方向键、翻页按钮或胶片带切换候选。
  「查看所选」时只对比所选照片。大屏横向窗口（至少 900 × 540）可点「多图」，同屏显示参考图和本页最多三张候选。
- 双击细节、滚动鼠标滚轮或双指缩放。放大后拖动画面，关闭「联动平移」可分别对齐眼睛、衣纹等细节，再开启联动。
  点「原大」或按 Z 为所有对比图加载全尺寸画面，普通缩放时切换候选沿用参考图的构图。点「适应」恢复全图。
- 点「点脸」或「点眼」，在每张图上依次点同一人的脸或眼部，自动切到原大或两倍细节。再次按同一按钮可重新定位。
  合照可从「人物 1」菜单添加其他人并切换。手动位置只留在当前对比的画面中，新候选需重新点选。锁图对比不需要上传 Mac 本机人脸数据。
- 评分、整理和照片信息对应标有「当前」的候选。点「解锁」回到该候选的单张视图，G 回到网格。
  对比无需运行人脸分析，不会按相似度合并照片身份或清理副本。

### Web 快速选片

- 保持图库页面打开即可接收 Mac、其他浏览器或经 Mac 同步的 Lightroom 主照片评分。
  Server 收到改星或清分后，Web 通常在几秒内更新。网络或服务恢复、iPad 从后台返回时会核对版本。
  当前照片仍在本页时，缩放、锁图对比和已输入的标签会保留。待同步的本机选择优先显示，冲突请在 Mac 核对。
- 「仅未评分」和严格星级条件会随评分变化更新。按画面描述、参考图或截图排序时，
  只更新这页已返回照片的状态，不会在后台重新发送查询或图片。要纳入新的匹配结果，请重新搜索。
- 按 1–5 或点星星评分，按 0 或点「清分」清除。A 切换自动前进，方向键移动选择。
  点「仅未评分」会略过已排除文件夹和评分冲突，打分后同一照片的副本一起移出。
  按当前范围内去重后的照片显示页码和位置，翻页会跳过整页已评分的照片。
- 点「整理」收藏当前照片、添加标签或加入普通相册。点名称旁的 × 移除该照片。用图库面板查看收藏、标签或普通相册，空项目自动隐藏。可离线排队，上线后刷新查看最新成员。
- 点「撤销」或按 ⌘Z / Ctrl+Z 撤销本次打开页面后的评分或整理操作，并回到原片。服务端核对操作
  版本后恢复先前的来源和星级。若有其他端改动，过期撤销不生效。出现评分冲突时在 Mac 核对。
- 写入当前站点的 IndexedDB 队列后，页面才更新星级并显示待同步。网络恢复或重新打开
  页面会重试，也可点「重试」。服务端确认后才显示已保存。队列写入失败会暂停评分。
  队列占用与预览分开，保留原操作和观察到的版本重试。请勿清除浏览器站点数据，未提交内容可能丢失。
- 在支持 Service Worker、Cache Storage 和 IndexedDB 的可信设备上联网登录，浏览过的照片可短时断网续选。
  离线重开只能读取已缓存的清单和图片，单张缺少预览时改用缩略图。拍摄参数和原大需要联网。
  已缓存逐人标注及对应画面的照片可继续修改人物标注。离线预览仅保留档案艺名，查看完整档案和跨照片出镜记录需要联网。
  Mac 与 Web 修改同一人物时，已知后续版本优先。若两端基于不同版本修改，服务端按校正时间合并，保留原操作和人工确认。时间相差不超过一秒、时钟异常或缺少时间且内容不同时，保留本机修改待核对。其他人物可继续同步。
  保存的标注和评分先写入本站待同步队列，约 2 秒后上传。换到另一图库时，尚未上传的操作留待原图库恢复。
  手机、iPad、桌面的默认上限分别为 512 MiB、2 GiB、5 GiB，按可用配额收缩，尽量给修改
  预留 8 MiB。先淘汰较早的图片，再淘汰清单。浏览器仍可能回收站点存储。
- 退出会核对待提交项。默认先同步，或明确勾选放弃，已送达的操作不会撤回。默认保留
  预览，也可同时清理预览和本站偏好。需联网完成退出。预览库不可用时仍会向服务器注销，
  所选清理会在存储恢复后、再次允许离线访问前完成。若无法读取待提交队列，需明确跳过
  本次同步，保留本地操作供下次登录重试。退出、登录过期或收到拒绝访问响应
  后，需再次登录才能通过图库读取缓存。离线时无法得知服务端撤销，缓存访问最长持续到
  上次已确认的会话期限。站点存储未额外加密，共用设备请清理并保护操作系统账号。
- Mac 离线时 Web 仍可向独立服务提交。Mac 重连后按[共享评分模式](../README.md#mac-与-web-共享评分)接收星级。
  评分本身不迁移文件，也不会启动 Lightroom。

### Web 开发与隔离验收

- 在 `webapp.py` 注册路由，默认需要会话。登录表单 POST 到 /login，登录后 GET /api/session
  和 WSS /ws 可读到账号。写请求和 WebSocket 使用相同 HTTPS Origin，退出用 POST /logout。
  改密用 POST `/api/password`，JSON 提交 `current` 和 `new`，与登录共用失败次数限制。
  设备管理仅限在线 POST `/api/devices`，需 `X-Luma-Site: 2`。展开时 `list` 返回当前会话的确认凭据，
  `invite` 和 `revoke` 需提交该凭据与当前密码。每次刷新或成功操作会使旧凭据失效，
  密码错误计入同一失败次数。运行 `sh test_web.sh DeviceAccess` 验证授权、热登记和直连。
  浏览器 POST `/api/ratings` 时带 `X-Luma-Site: 2`，避免旧试用页提交遗留操作。
  图库订阅 `/ws?gallery=1`。连接时和随后每次变化时发送评分日志、标注和入库版本、候选组稳定时间及卷在线状态，
  版本号使用十进制字符串。服务复用每 3 秒的会话检查，空闲时不反复加载图库。
  POST `/api/photo-states` 接收最多 120 个入库版本号，仅返回仍可见照片的身份、评分和整理版本。
  POST `/api/ratings` 的响应头 `X-Luma-Journal` 用于识别迟到的旧回执。
  GET `/api/photos?offset=0&limit=72` 按路径分页，单次最多 120 张。可用 day 选择顶层日期目录。
  普通浏览时，带 `pending: true` 的候选组只有 revision、文件路径及大小等浏览信息，尚无 photo。
  向 `/api/photos/{revision}/identify` 发 POST，可核验当前组并取得真实 photo、最新 revision、评分和整理版本。
  候选组的 stars 为 null 表示评分未知。已核验组按身份去重。
  可选参数 collection 取 favorite、tag:名称 或 album:名称。collections 列出有 NAS 可见成员的字段。
  每项 marks 按字段返回 present 和 base。present 为 null 时需解决冲突，false 仍保留移除的版本。
  整理操作向 POST `/api/ratings` 提交 id、photo、field、base、present（布尔值，撤销时改为 undoOf）。
  返回 id、status、field 和 mark。名称使用 NFC，区分大小写，1–80 个可打印字符，两端无空格。
  已核验组的 rating 含 base 版本号列表和 stars，空值 null 表示冲突。POST `/api/ratings` 使用 JSON，
  传 id（操作 UUID）、photo（主照片摘要）、base 和 stars（0–5），撤销时用 undoOf 替代 stars。
  评分请求只收到该操作的 id、status 和当前 rating，不能读取设备事件流或指定评分来源。
  `/api/photos/{revision}/{thumb|preview|full|info}` 只接受清单版本号与指定类型，
  重查卷和文件状态。浏览器不能指定磁盘路径。
- 在隔离的 Python 3.12 环境安装 Dockerfile.web 所列依赖，将 PostgreSQL 16 工具、OpenSSL
  和 Caddy 2.11.9 加入 PATH。普通用户运行 `sh test_web.sh`。测试使用临时数据库、独立 CA、
  回环随机端口、合成 DNG、JPG 和缓存，缩短证书寿命验证续期。不会安装系统根证书。
  macOS 还会用 swiftc 构建命令行测试，直连临时设备服务，验证本机 SQLite 库中的 Web 星级和离线批量撤销冲突。
  单独验证 Mac 筛选、标签、例外及重试时，在 deploy 目录运行
  `tmp=$(mktemp -d) && swiftc -j3 -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) test_batch.swift -o "$tmp/batch" && CFFIXED_USER_HOME="$tmp" "$tmp/batch"`。
- 使用 Node 26 在临时目录验证翻页、预取、键盘与模拟触控操作、队列重开和冲突。
  `deps=$(mktemp -d)` 后执行 `npm install --prefix "$deps" --ignore-scripts happy-dom@21.0.4 fake-indexeddb@6.2.5`，
  再运行 `NODE_PATH="$deps/node_modules" node --test gallery.test.cjs offline.test.cjs pose.test.cjs`。不启动真实浏览器。
- 安装 Playwright 及其 Chromium、WebKit 后，在 `deploy` 目录运行 `node --test test_trackpad_web.cjs`。
  测试拦截页面请求，使用合成照片验证双向翻片、回弹、慢预览交接、减弱动态、缩放与胶片带滚动。
- 在专用的 Linux Docker 测试机上，使用两个独立的可丢弃文件系统和空闲 127.0.0.1:8443，
  以有权分配目录属主的账号执行 `sh test_web_compose.sh /mnt/test-ssd /mnt/test-hdd`，
  验证容器重建和停用入口。结束后保留临时文件供检查，含测试 CA，检查后清理。

### 独立白模的本地接口

Mac 应用和 Web 使用相同的 `web/pose.html`、`pose.css`、`pose-female.js`、`pose-model.js`、`pose.js` 和 `pose-export.js`。新增资源时需同时维护 `build.sh`、`preview/{bundle,check}.sh`、`test_pose_window.sh` 与 `webapp.py` 的静态清单。页面只允许同源的脚本和样式，保持演示与图库分离。无需加载外部模型或依赖包。

Mac 2.5.0（36）的[私有白模构建](luma2/POSE.md)同时提供原始素体和标准 SAM 时，独立演示默认正面显示「SAM 造型」，采用 Maid 脸型和身体比例，配「及肩短发」。在 Mac 应用中可切换 Maid、Lady、Girl 三款原作脸型。直接用浏览器打开本地 `pose.html` 仅支持临时编辑、示范和导出，不提供脸型选择、姿势库或角色搭配。

用标准 SAM 另存成功后，Mac 经 `poseHair` 将版本 ID、脸型和发型写入当前图库的 `local_pose_hair`。重开时恢复，两项造型选择均不参与姿势同步。旧记录缺少 `face` 时沿用原发型，脸型默认为 `maid`。

[角色搭配](../README.md#三维人体白模)在 Mac 经内置页面的 `poseLooks` 桥写入当前图库的 `local_pose_looks`，Web 存在同源 `localStorage` 的 `luma2.poseLooks.v1`，退出时可选择清除。每处可保存 256 套，角色名限 60 个可见字符。搭配不进入网络请求或姿势版本。运行 `node --test pose-looks.test.cjs pose.test.cjs` 可用合成几何验证体型、拖动、发型、搭配与隐私边界。

自定义姿势按版本追加。Web 经登录会话访问 `/api/poses`，Mac 使用本机 SQLite 和独立的 `poses.sync` 设备接口。Worker 无访问权。服务端随每日核心档备份，恢复演练的 `core.poses` 统计已核验的姿势版本数。Mac 本机未同步版本不计入服务端备份。运行 `sh test_web.sh Login.test_custom_pose` 可在临时图库验证另存、重开和 Mac 双向同步，`sh test_archives.sh` 验证隔离恢复。

- `PoseModel.demo()` 生成示范动作的关节。`PoseModel.fit(points)` 只取关节方向，返回固定比例的新坐标。名称沿用 `Benchmarks/Pose` 的 root、centerShoulder、centerHead 和 left/right 加 Shoulder、Elbow、Wrist、Hip、Knee、Ankle。每点为 [x,y,z]，以米计，人物自身左侧在正面画面右边，Y 向上，Z 朝向正面观察者。输入必须完整，估计来源和缺失情况由调用方另存。
- `PoseModel.figures` 列出当前构建中的扩展体型。用 `defaultFigure` 和 `defaultHair` 读取编辑器默认外形，`hairStyles` 列出九款发型和无发。原始素体将 `none` 显示为「原样」。详见[原始几何与可选发型](POSE-MESH.md#原始几何与可选发型)。`PoseModel.landmarks(points,figure)` 给出可见关节对应的位置，拖动时用它判断命中，再对规范关节应用位移。
- `PoseModel.render(points, view)` 输出从左上开始的 RGBA 字节。view 必填 width、height 像素，可选 figure、hair、yaw、pitch 弧度（正数分别从人物左侧、上方看）、zoom 倍率、panX、panY 画面宽高比例（右下为正）、ground 开关和 background（dark、light 或默认 transparent）。可合并 `PoseModel.presets.front` 等预设。`PoseModel.camera(view).project(point)` 返回 [像素横坐标, 像素纵坐标, 深度米数]，`unproject` 反向换算。
- `PoseViewer.show(points, {sources, evidence})` 更新独立窗口动作，第二个参数可省略。按关节名传入 sources（original、inferred 或 demo）和 evidence（visibility、confidence 和 depth）。`PoseViewer.body`、`PoseViewer.view` 和 `PoseViewer.snapshot` 返回副本。snapshot.initial 保留初始白模，body、manual（手调关节名数组）、sources 和 evidence 跟随镜像互换左右，mirrored 表示镜像状态。动作改变时在 document 发送 posechange。离线像素、手势、访问测试之外，仍需用 Mac、桌面浏览器和 iPad 实机验收。

Mac 版 Luma 2.5.0（41）的[照片转白模](RTMPOSE.md#mac-单图)窗口只注册 `posePhotoSAM`，通过内存消息接收核验过的原片画面、选人信息和 SAM 网格。Swift 端在独立的[本机 SQLite 缓存](RTMPOSE.md#本机白模缓存)中保存识别结果和已生成的人物网格。网格默认仅留本机，可[核验旧白模缓存并同步至 NAS](../README.md#同步本机-ai-结果)。重开仍核验原片和授权。窗口可沿用已确认角色的脸型和发型，不注册姿势库、搭配或导出接口，`PoseViewer.body` 和 `PoseViewer.snapshot` 始终为 `null`。

Mac 已标注主体的[实拍对照](../docs/subject-pose.md#实拍白模对照83手动启用实验)只使用当前核验的内存消息。换人核验期间及无法定位时，`PoseViewer.body` 和 `PoseViewer.snapshot` 均为 `null`。聚焦窗口用选中主体的可信投影和白模投影计算，原片与估计摄影机共用缩放和裁切偏移。对照像素、取景框和人物序号不进姿势库或导出。

### 人物管理与联合搜索

登录 Web 后点「人物 → 全部人物」。管理员先[批准人脸模块](JOBS.md#已评分照片的自动任务)。列表按 NAS 全库已授权且可核验的最新人脸候选分组。可改名、指定封面、拆分和合并。多选后用「全部同框」或「任意一人」查找照片，可叠加日期、星级、描述等条件。详见[人物分组和同框搜索](../README.md#人物分组和同框搜索)。

`POST /api/face-groups` 需要登录和写入保护。成员通过当前修订和人脸框显示，浏览器不接收特征向量。改名、封面、拆分、合并和搜索都要带上列表的版本。若已过期，刷新后重新选择，不能放宽筛选或自动重放修改。

### 网页实拍对白模（#83，实验）

桌面 Web 与 iPad 需登录并在线。启用[共享姿态](JOBS.md#在照片转白模中分析单张照片)后，打开单张照片，点「照片转白模」。也可从已保存的主要或次要人物进入「查看此人 SAM 白模」。两处都在图库内查看[同一人的 SAM 网格](RTMPOSE.md#在-web-生成原生网格)，不提供骨架编辑、另存或导出。独立白模示范仍可单独使用。

- 当前照片必须有 v4 识别结果。一位可选人物时直接读取，多位可选时先选人。人物标注需与当前画面和保存版本一致，人物框与检测框按方向校正后的像素坐标比较，交并比至少 0.5 且双向唯一。匹配失败时停止，不能代选他人。
- 查看或换人时向 `/api/pose-comparison` 同源 POST 当前修订和选项。服务端逐次核对授权、排除、删除、原片卷、文件状态和共享结果。标注画面沿用 `people.frame`，任务画面另按原文件完整摘要核对。
- 响应禁止缓存，包含所选人物的投影和去除元数据的正向 JPEG。Mac 已同步的单 RAW 无可用对照图时只显示网格。已存网格用 `cachedOnly: true` 读取，未命中也不会自动发图。新计算须先确认整图处理范围。仅有一位可选人物时，自动生成并保存该人物的 SAM 网格。必要时会再次发送整张原片，包含同框其他人。多位可选时先选人。
- 绘制前及查看期间约每两秒用修订号和 `X-Luma-Binding` 复核，成功返回 204。换人、收起、授权变化、页面隐藏或断网会清除临时对照。选项和绑定不进入姿势库或离线缓存。

在 `deploy` 目录运行 `sh test_web.sh comparison`。使用临时 PostgreSQL、回环 Caddy、合成照片和配对测试节点。加 `--webkit` 或 `--chromium` 可用 Playwright 验证图库内选人、换人、对照、透视、失败处理、断网和撤权。测试用真实服务复核绑定和缓存缺口，再用合成几何代替设备返回的网格，无需真实模型。可设置 `POSE_REPORT` 为截图目录。实际 Windows 推理需另验。

### 白模编辑（#84）

三端共用[编辑操作](../README.md#三维人体白模)。按下时选定部位，沿当前视角预览。拖动期间 `PoseViewer.snapshot` 仍是上次确认的姿势，放开时才更新。第二根手指接管、失焦、系统取消或 Esc 会丢弃预览。最近 50 步仅留在当前页面内，换人、调用 `show` 或打开另一个版本时清空。初始姿势、观察角度、照片和名称都不随撤销切换。手调和镜像只写入用户另存的新版本，不写入实拍姿势或偏好样本。

### 白模导出（#85）

`pose-export.js` 按当前可编辑白模的体型、脸型和发型渲染 PNG。临时原片网格不能导出。单幅 PNG 按当前视口比例渲染，长边 1920 像素。多视角图为 2880 × 1280 像素。所有图片均重新渲染，不读取屏幕画布或对照原片。Mac 由内置页面请求保存面板选择目标。浏览器可一步下载，或先预览再下载。浏览器允许分享该格式的文件时，只有点「系统分享」才把预览的文件交给系统。取消或拒绝后保留预览。

JSON 版本 1 使用上面的米制坐标和相机参数。每个 `joints` 条目含当前 `position`、`source` 和手调前的 `basis`。原始估计标为 estimated，缺失和补全标为 inferred，示范标为 demo，手调后 source 为 manual。visibility 为 visible、occluded、missing 或 unknown。depth 为 reliable、uncertain 或 unknown。confidence 为 0 至 1，未知为 null。这三项描述原始证据。旧数据若将推测或示范关节的深度标为 reliable，导出时改为 unknown。坐标和来源已随镜像交换，读取时无需再次镜像。

在 macOS 的 deploy 目录运行 `sh test_pose_window.sh` 验证 #82 至 #85。脚本在临时主目录编译和运行，使用应用的 AppKit 窗口、WKWebView 和独立 SQLite 图库。窗口不显示，鼠标和键盘事件只发给测试窗口内的视图。临时目录代替系统保存面板，退出时删除测试数据。

- 用左手招呼动作核对六个预设视角、地面和背景切换、拖动旋转、键盘缩放、平移和复位。解码普通、透明和三视角 PNG，检查实体表面、透明度与举手方向。
- 拖动双手、双脚、头和躯干，镜像并另存。验证 ⌘Z 与 ⇧⌘Z 由白模窗口处理，并在侧面指定远处的脚，从空白处拖动。第二个版本加入合成的遮挡和缺失关节。关闭窗口后从本机图库重开两个版本，核对复位前后的初始动作及手调结果。
- 从重开的版本导出 JSON，核对镜像方向、可见性、深度、置信度和手调来源。检查 PNG 和 JSON 未带入测试用的私有名称与路径。
- 在独立示范中核对版本名不可见、键盘缩放与 Esc 退出。用同一张合成 JPEG、逆序的两组关节及一个无法定位的人物框打开实拍对照，核对聚焦、叠加、换人提醒、定位失败、透明 PNG 与 JSON。进入示范后不能重新请求画面，撤权后停止显示且不会自动回到图库。

可在 `deploy` 目录用 Node 26 运行浏览器验收。测试在离线浏览器中加载本地资源，使用临时内存姿势库，解码实际下载的文件。桌面 Chromium 与横竖屏 WebKit 平板视口覆盖六处正面拖动、侧面指定部位、手势取消、双指接管、撤销重做、镜像和另存。整页重载后重开两个版本，核对恢复前后的坐标、导出来源与示范隐私。系统分享由测试替身接收并取消。设置 `POSE_REPORT` 为临时目录可保留编辑、预览和示范截图。

离线测试模拟 Mac 消息接口，用双色标记图检查左右人物、画面边缘、估计摄影机及按住看原片的像素。线上 Web 的登录和授权另由 `test_web.sh comparison` 验证。连续触摸由浏览器的 `Input.dispatchTouchEvent` 分发。WebKit 使用下列 Playwright 版本的内部测试会话，升级时须重新核验接口和受信触控事件。

```sh
(
  deps=$(mktemp -d)
  export HOME="$deps" CFFIXED_USER_HOME="$deps" NODE_PATH="$deps/node_modules" PLAYWRIGHT_BROWSERS_PATH="$deps/browsers"
  npm install --prefix "$deps" --ignore-scripts playwright@1.66.1 pngjs@7.0.0
  "$deps/node_modules/.bin/playwright" install chromium --only-shell
  "$deps/node_modules/.bin/playwright" install webkit
  node test_pose_web.cjs
)
```

仍需在 Mac 验证前台窗口切换和系统保存面板，在桌面浏览器与 iPad 真机验证连续手势、系统分享菜单和下载位置。脚本不使用真实照片或自动估姿模型。

### 仅 Mac 与 Lightroom Classic 的评分往返（#38）

在隔离的 macOS 测试账户或测试机使用空白 Lightroom Classic 目录。只需可信源码、
带 Swift 和系统 Python 3.9+ 的 Xcode 命令行工具及 Lightroom Classic。无需安装 Luma、
Server、PostgreSQL、Web、Node、模型或 Python 第三方包。不要在日常修图账户中运行。
在仓库根目录按版本选择一条命令。Luma 2 的参数指向包含 `Luma2Bridge.lrplugin` 的发行目录。

```sh
# Luma 2
/usr/bin/python3 -ISB deploy/local_roundtrip.py --lightroom --luma2-kit "/path/to/Mac kit"
# 普通版
/usr/bin/python3 -ISB deploy/local_roundtrip.py --lightroom
```

指定 `--luma2-kit` 后，驱动按 `deploy/luma2/bundle.sh` 的替换规则逐字节比对四个 Lua 文件。
使用当前账户持有的原始插件，目录和文件不要经过链接。缺件、多余文件或内容不符时在编译前退出。
驱动用 `LUMA2` 和 `LUMA_TESTING` 编译 Swift，在临时主目录使用 `Luma2/Bridge`，先打分再核验照片身份，
并检查未指定目标目录时拒绝投递。省略此参数会使用仓库中的普通版插件和 `Luma/Bridge`。

编译完成后，终端会显示本次随机生成的私有临时目录和两条路径。脚本不会启动 Lightroom、
探测或切换现用目录、安装插件或使用已有的 Luma 设置和收件箱。请在十分钟内完成两步。

1. 在 Lightroom Classic 新建空目录。在保存对话框按 ⌘⇧G 前往终端打印的
   `/tmp/luma38-test.…`，名称填 `test`，核对生成的路径为 `test/test.lrcat`。
   保持目录空白，关闭该测试目录的自动写入 XMP 和云同步。
2. 在增效工具管理器加载同次打印的 `RoundTrip.lrplugin`，名称为「Luma · 隔离评分测试」
   加随机后缀。保持目录与插件打开，等终端结束。全程不用手工导入、改星、停插件或重开应用。

脚本用单线程编译独立 Swift 测试程序。各阶段以新进程读同一份临时本地评分库。
目录选择和模式只写进程内的测试设置。临时插件包装对应版本的 `Init.lua`，每次只处理本次私有收件箱的一个已核对请求。
Luma 2 使用校验时保存的脚本内容。只加载临时插件，发行插件的正式注册、菜单和停用回调仍需单独验收。
暂停投递模拟插件离线，在私有收件箱写入另一目录的提示模拟切错目录，不打开第二个目录。
每次检查目录、原片和主照片身份，并核对原片内容与修改时间。

验收通过时，主照片未导入前有 1 条待处理。导入后是 3 星，零星重投导入仍为 3 星。
明确清除和重放均为 0 星，再恢复 3 星。插件离线或报告其他目录时，上次共同值为 3，
Luma 为 4，目录为 3。重开自动同步写入 4 星。手动模式等到确认才清分。关闭同步后，
Luma 的 2 星留在本机，重新启用后才写入目录。最后在目录清分，Luma 收到 0 星。
每次重复核对都不新增请求和历史。全程虚拟副本保持 5 星。

确认退出码为 0、最后一行 PASS 中的 SDK 版本和本次 `lightroom.jsonl` 的 `edition`（`Luma2` 或 `Luma`）。
最后的 `done` 按主照片 ID、主照片星级、虚拟副本星级记录，末两项应为 `0 5`。
成功、失败或超时后，都先在管理器移除本次临时插件，关闭测试目录，再清理本次临时根目录。
不要重用旧目录或插件。

开发机若已有 `lupa==2.9`，可用合成 SQLite 目录和 Lua 5.1 SDK 替身执行同一套步骤，结束后自动清理。

```sh
python3 -B deploy/local_roundtrip.py --simulate --luma2-kit "/path/to/Mac kit"
python3 -B deploy/local_roundtrip.py --simulate
```

在 `deploy` 目录运行 `python3 -B -m unittest -v roundtrip_catalog_scenario` 另测拒绝错误目录、
附加请求、路径替换和链接文件等情况。`SDK simulated` 只表示模拟通过，实机回读请执行上面的命令。

### 三端评分往返（#57）

在 macOS 上准备上述 Web 和 Node 测试环境，在同一个 Python 环境中安装
`lupa==2.9`（使用 Lua 5.1），在 deploy 目录执行
`NODE_PATH="$deps/node_modules" sh test_web.sh roundtrip`。脚本隔离主目录、临时图库和证书。
运行期间会主动停止 Web 和设备服务，此时 Caddy 返回 502 属于预期结果。
每个阶段会复核卡、Mac、备份目录内的文件数量、位置和内容，测试结束删除临时目录。

| 阶段 | 自动验收结果 |
| --- | --- |
| 存储卡导入与冷启动 | A.JPG、A.xmp 和 B.JPG 共两组回读通过。Mac 离线给 A 打 3 星，未评分的 B 同样备份。仅有 A 一张主照片。重投零星导入不清分，明确清分后重复投递仍为 0 星，再恢复到 3 星。 |
| Mac 进程退出后自动入库 | 平板先打开空图库，NAS 启动自动检查后原页面出现两组未评分照片。分析管理显示就绪 2 组，未启用语义任务。 |
| 平板 Web 改分 | Mac 首次配对后原页面收到 A 的 3 星，经 Caddy 改为 4 星。丢弃保存响应时显示待同步，重开页面后原操作已保存。 |
| 普通版手动与自动模式 | 手动模式下 Mac 保持 3 星，换根目录或服务后不沿用自动授权。启用自动后重开 Mac，4 星出现在当前筛选，索引游标与同步时间不变。智能相册留待手动图库同步。 |
| 插件停用与恢复 | Mac 直连设备接口收到 4 星，插件待同步 1 条。恢复后主照片变为 4 星，虚拟副本保留 5 星。 |
| 目录清分 | Mac 待提交由 1 变为 0，保持打开的平板 Web 自动显示未评分，仍在看同一张原大图。再次同步后 A 只有 3、4、0 三笔历史，虚拟副本仍为 5 星。 |
| 仅文件可达与重连 | 服务停止时拒绝释放 B，Mac 离线清分待提交。恢复后 Server 收到 Web 对 B 的 5 星，对账前仍拒绝释放，对账后两种选择均保留。胶片带显示 B 冲突，B 退出释放候选。 |
| 延迟响应与关闭 | 等待评分响应时继续改分，冲突显示双方选择。关闭同步后忽略迟到的网页标签，手动同步图库也不上传收藏。再次启用后合并双方标记。 |
| 保护变化与撤销 | 拒绝保护版本过期的请求。发布合成软删除记录后隐藏 B，保留待提交收藏。AI 排除目录内 A 的人工标签继续同步。撤销 Mac 授权后本机编辑不丢失。 |

本测试运行 Swift 命令行客户端、PostgreSQL、设备 TLS、Caddy HTTPS、图库页面代码和 LumaBridge 插件。
卡与备份目录默认使用本机临时目录。默认快速测试使用模拟 DOM 和 IndexedDB、合成目录和模拟 SDK，
另测错误目录、非空目录、夹带文件、链接原片和主照片被替换等拒绝写入的情况。

#### 浏览器往返

在同一 macOS 环境中，按需选用 WebKit 横屏触控视口（1194 × 834）或桌面 Chromium（1280 × 820）。
两者都运行上表的完整流程，默认仍使用模拟 Lightroom SDK。以下命令在 deploy 目录运行。

```sh
(
  set -e
  deps=$(mktemp -d)
  export HOME="$deps" CFFIXED_USER_HOME="$deps" NODE_PATH="$deps/node_modules"
  export PLAYWRIGHT_BROWSERS_PATH="$deps/browsers" ROUNDTRIP_REPORT="$deps/screens"
  npm install --prefix "$deps" --ignore-scripts playwright@1.66.1
  "$deps/node_modules/.bin/playwright" install webkit
  sh test_web.sh roundtrip --webkit
  sh test_web.sh roundtrip --pwa
  "$deps/node_modules/.bin/playwright" install chromium --only-shell
  sh test_web.sh roundtrip --chromium
  echo "$ROUNDTRIP_REPORT"
)
```

- 浏览器在独立临时会话中经 Caddy HTTPS 表单登录，认证 WSS 接收入库和评分变化。只访问本次回环站点。
  浏览器仅在此会话跳过证书校验，Python 客户端仍用本次 CA 校验证书。脚本不修改系统信任。
- `--webkit` 和 `--chromium` 点选 A，检查预览解码和 3 星。点 4 星后，让服务端完成保存，再丢弃响应。
  切换到仅含 B 的智能相册时中断首次加载，
  检查原排序、A 的 4 星和待同步数量。重试成功后刷新页面，核对浏览器从 IndexedDB 重发了相同的操作和版本。
- 清分前后保留 A 的原大图。服务停机时在已载入 B 的第二个标签页点 5 星，检查 502 和待同步提示。
  恢复后自动重发，Mac 对账后两个标签页都显示 B 的冲突，B 的清分按钮停用，A 仍保持原大。
- 设置 `ROUNDTRIP_REPORT` 时保留合成图截图。`--webkit` 和 `--chromium` 停用 Service Worker，
  以便拦截指定的保存响应。`--pwa` 单独验收短时断网，使用同一套横屏 WebKit、真实 IndexedDB 和站点的 Service Worker。

#### 断网关页重开（#57）

`sh test_web.sh roundtrip --pwa` 会核对页面已由 `/offline.js?device=tablet&site=2` 接管。预览两组照片后关页，
停止临时 Caddy，确认 HTTPS 已拒绝连接。保留原浏览器会话，打开新页面。

1. 检查离线标记、两组照片清单、两张缩略图和 2560 像素浏览预览。A 保留从 Mac 收到的 3 星。
2. 把 A 改为 4 星，给 B 添加「断网」标签。待同步由 1 条增长到 2 条。再次关页重开，仍能看到两项修改及待同步提示。
3. 启动原 Caddy，等待页面自动显示已保存。核对服务端与 Mac 收到 A 的 4 星和 B 的标签。
   继续验收主照片清分、虚拟副本、服务中断、B 的并发冲突和本机副本保护。

浏览器上下文的证书例外只用于本次回环站点。真实 iPad 的证书信任、后台唤醒和站点数据回收仍需实机复验。

#### 在已挂载的 SMB 上验收整批备份（#57）

仅在获准使用的测试位置按 [SMB 测试目录](JOBS.md#macos-已挂载的-smb-测试目录) 的步骤执行
`prepare`，在 NAS 独立核对新目录及标记。每次测试新建目录。将本次的路径、共享名和标记填入下列变量。
从 deploy 目录运行，并将 `--mounted-smb` 及其三个参数放在命令末尾。

```sh
scratch='/Volumes/media/test/.luma-smb-替换成实际目录名后缀'
share='test.local/media'
nonce='替换成随机标记'
sh test_web.sh roundtrip --pwa --mounted-smb "$scratch" "$share" "$nonce"
```

Swift 在新建的 `roundtrip/2026/2026-01-05` 下独占写入 A.JPG、A.xmp 和 B.JPG，分批回读并生成两份传输记录。
设备服务只扫描预留的 `roundtrip` 子目录。卡、Mac 原片、预览、服务、证书、数据库和模拟 SDK 均留在本机临时目录。
各阶段核对照片组、文件位置、内容、身份和传输记录。脚本退出后保留 SMB 测试目录。

在 NAS 独立核对这五个文件的 SHA-256 与测试末尾的五行摘要。一致后使用同一次输出的 `cleanup-roundtrip` 摘要逐项清理。
出现额外文件、内容或身份不一致时中止清理。中断后保留现场核查，切勿递归删除。

```sh
digest='替换成 cleanup-roundtrip 后的摘要'
python3 smb_scratch.py cleanup-roundtrip "$scratch" "$share" "$nonce" "$digest"
```

**实测范围**。在 Mac 上以 WebKit 27.2 横屏触控视口和已挂载的 Unraid SMB 共享运行组合命令。
两次离线开页都能读取两组照片，第二次仍显示 2 条待同步。重连后 Mac 收到 A 的 4 星和 B 的标签。
通过模拟 SDK 核对主照片 3 → 4 → 0 和虚拟副本 5 星。服务停机和并发改分时本机原片都保留。
Unraid 独立复核两张 JPG、一份 XMP 和两份传输记录，五项 SHA-256 全部一致。
逐项清理后，Mac 和 Unraid 两侧均确认本次测试目录已移除。
本次只在 Unraid 存放合成备份。服务、测试数据库与浏览器在 Mac 上运行，测试期间 SMB 保持挂载。

#### 在隔离的 Lightroom Classic 验收（#38、#57）

只验收本机双向评分可直接使用[无 Server 的独立命令](#仅-mac-与-lightroom-classic-的评分往返38)。
以下命令还会运行 Web 和设备服务。

仅在隔离的测试账户或测试机运行。先准备好 Lightroom Classic，再在 deploy 目录执行
`NODE_PATH="$deps/node_modules" sh test_web.sh roundtrip --lightroom`。脚本不会启动应用、切换目录或安装插件。
也可在准备好上述浏览器依赖的环境下运行 `sh test_web.sh roundtrip --webkit --lightroom`。

1. 按终端给出的随机临时路径，在 Lightroom Classic 新建空目录 `test/test.lrcat`。
   macOS 文件对话框中可按 ⌘⇧G 前往打印出的临时根目录，名称填 `test`。
2. 在增效工具管理器加载同次生成的 `RoundTrip.lrplugin`，保持打开，等待自动验收。
   启动限时 10 分钟，超时或目录不匹配即失败。不要从旧测试目录重用插件。

测试插件有独立标识，使用仓库的 `Init.lua`，仅向它提供本次隔离收件箱和单次轮询任务。
每次操作核对目录、照片范围及身份，自动创建 5 星虚拟副本、投递请求、清分和回读。
停插件阶段暂停投递。待提交、历史、文件完整性和 Web 结果沿用上表断言。
脚本保留临时根目录及 `lightroom.jsonl`。回读行中 `result` 顺序为主照片 ID、主照片星级、虚拟副本星级，
`-` 表示副本尚未创建。确认 SDK 版本、最终 `done` 的两项星级为 0 和 5、命令退出码为 0。
移除测试插件并关闭测试目录后再清理临时根目录。真实 iPad、存储卡和 SMB 断开重连仍需在对应设备复验。

## 共享评分

Luma 2 自动补发旧评分时使用已有 Mac 配对和已核对的保护版本。只读 `ratings.match` 接收 `protection` 和 1–256 个不重复主片摘要 `photos`，只返回已核验的匹配摘要，不读取原片或改变图库清单游标。`ratings.sync` 的可选 `scope: "stars"` 只接受和返回评分字段，并回显范围。Mac 单独保存这个游标，先拉完历史再提交本机修改。旧服务无法确认范围时停止，升级服务后重试。计算节点无权调用这两项接口。

Mac 在共享图库完成身份和排除规则核对后，通过同一条设备 TLS 接口调用 `ratings.sync`。
断线后可以续传。Luma 2 自动同步时，已核验的本机独有照片可以先提交评分。
请求需携带当前图库标识 `library`、已确认的 `protection` 和本页涉及的本机主片摘要 `localOriginals`。
这项例外仅限评分。其他字段仍须匹配已在 NAS 核验的照片。请求不含本机路径。
未核验的旧评分留在本机。换图不继承原位置的星级。
PostgreSQL 保留评分历史，包括过期撤销。评分历史随核心归档保存。

按评分归档时，Mac 在移动每组文件前后通过设备 TLS 调用只读的 `ratings.check`，核对该设备的共享索引游标、
NAS 相对位置、主照片摘要和全部活动评分版本。仅匹配且仍未评分、未排除的照片可继续。若复核失败则回滚该组，
已归档的其他组仍可在 Mac 回收站恢复。旧服务端缺少此接口时需升级服务端并重新同步，不能仅凭 SMB 连接归档。

服务端入口为 `ratings.sync(db, actor, payload)`。在单个已认证事务中调用，actor 取自设备授权或
Web 会话。Worker 不可调用。Web 层需限定 NAS 可见范围，按需返回本次操作收据和当前照片，
不要把设备增量流原样发给浏览器。用 `ratings.identity(files)` 选择与 Mac 相同的主照片摘要，
`ratings.current(db, photos, field="rating")` 按照片返回所有活动操作。相同值的多个活动版本
共同表示一个结果，下一次评分的 `base` 需包含这些 ID。并发评分先按已知先后关系，再按校正后的操作时间合并。缺少可靠时间或相差不超过一秒时，不同选择留待核对。

- 请求的 cursor 是最后成功应用的事件 UUID。省略或失效时从头重放。edits 可省略，每次最多 100 条。
- 每条操作包含 UUID id、photo（主照片 SHA-256 的 Base64）、field（rating、favorite、tag:名称 或 album:名称）、
  base（同一照片同字段的版本 UUID 数组）、source、initial、before、after。Web 新评分用
  `"source":"Web","initial":false`。状态如 `{"choices":{"Web":4}}`，0 是主动清除，空 choices 表示未评分。
  除 rating 外各字段均以 1 表示加入，0 表示移除，独立记录版本。
  新操作记录 `at`（毫秒），可附 `offset` 和设备标识 `device`。请求的 `sentAt` 用于校正时间。撤销另附 undoOf，并用原操作的 before 作为 after。重试保留原操作标识、时间与内容。
- receipts 按请求顺序给出 id 和 status。accepted 表示已登记，仍需核对冲突。stale 表示撤销未生效，或补交旧版回执时出现了更新的评分记录，已保留现有选择。
  missing 需补齐父操作后重发，unavailable 需先复核照片，invalid 和 collision 需检查请求。
  events 每页最多 100 条，含 edit、actor 和 accepted 标志。分页使用返回的 cursor，直到 complete 为真。

在临时 PostgreSQL 上运行 `sh test_database.sh`，macOS 还会验证两个独立 AppKit 客户端的离线改分、
按来源或首次最高分合并、清分、重放以及有版本检查的撤销。
