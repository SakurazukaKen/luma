# 在 Unraid 试用 Luma

此版本只展示随包分发的合成 JPEG。它不接入已有数据库、图库、Lightroom 或模型，不运行分析、归档和清理任务。仅限可信内网，不做公网端口映射。

## 使用

在部署时记录的私有 SSD 目录执行 `bash preview.sh status`。Web 地址为 `https://<NAS 内网 IPv4>:8443/`，用户名 `admin`。首次登录前用可信私密渠道交付的根证书确认网站身份。管理员可在可信 NAS 本机交互终端执行 `bash preview.sh reset`，输入新密码两次。操作会注销原有 Web 会话。

在同一目录用 `bash preview.sh invite mac` 或 `bash preview.sh invite worker` 按需生成对应设备的配对码。仅在无人录屏或记录输出的私密终端查看。Mac 设置中输入同一 NAS 地址、端口 7443 和完整配对码。配对码十分钟内仅能使用一次，过期后重新发码。已授权的设备可继续使用。

`bash preview.sh stop` 按 Caddy、Web、设备服务、数据库的顺序停止本实例，保留容器与所有数据。执行 `bash preview.sh start` 重新启动。宿主重启后需手动启动。不要删除数据库、设备身份或 Caddy 目录。若安装失败，核对保留的目录和容器，先停服再排查。

## 部署

需要 Linux x86_64 的 Unraid、Docker、空闲的 TCP 8443 和 7443、本机 postgres:15-alpine 镜像（Alpine 3.23）。首次构建使用 apk 安装依赖。四个容器共用一个镜像。PostgreSQL 仅开放私有 Unix 套接字，使用 peer 认证。设备服务和 Caddy 分别只发布到指定的 NAS 内网 IPv4。Web 应用仅通过另一个私有套接字连接 Caddy。

1. 在干净源码树执行 `python3 -B deploy/preview_bundle.py "$(git rev-parse HEAD)" <合成示例目录> <新包路径>`。示例目录只含顶层小写扩展名的 JPG，文件名用英数、短横线和下划线。打包只取指定 Git 提交中的运行代码和示例文件。
2. 在真实 SSD 池 `/mnt/meta/database` 下独占创建 `.luma26-` 加 12 位随机小写十六进制字符的目录，属主 root、权限 0700。HDD 上 `/mnt/disk1/media/photos` 下的同名目录必须不存在。验证软件包摘要后在新 SSD 目录用 `tar -xkzf` 解包并执行 `sha256sum -c SHA256SUMS`。
3. 用独立强随机密码生成 Argon2id 校验值，参数为 v19、内存 65536 KiB、迭代 3、并行度 4、盐 16 字节、输出 32 字节。通过已认证的加密通道将校验值单独写入 SSD 目录的 `admin.hash`，root 所有、0600。密码仅保留在可信 Mac 的个人私有文件中。不要把密码、配对码或私钥放进源码包、命令参数、环境变量或日志。
4. 在 SSD 目录执行 `bash preview.sh install <NAS 内网 IPv4>`。脚本独占创建 HDD 目录，把四张示例图复制到其 demo 子目录并逐项回读，随后容器只读挂载该子目录。安装完成后移除单次传输的校验值文件。通过受保护通道只取回 `instance/ca/caddy/pki/authorities/local/root.crt` 和设备 TLS 公有证书的 SHA-256 指纹。保留私钥在 NAS。
