# Mac 上怎样把实拍照片、白模参考图和重绘指令交给 Codex 或 Antigravity？

[Codex 和 Antigravity 在 Mac 上怎样接收两张图和一段重绘指令？](https://github.com/SakurazukaKen/luma/issues/231) · 2026-12-27

**在桌面端先核对再发送**，Codex 能通过链接预填指令和工作目录，Antigravity 可在本地会话中粘贴指令。两者都支持手动拖入图片。查阅的 Mac 文档中均未找到一次打开含两张图片和指令的待发草稿的公开链接。[OpenAI 深层链接][links]、[图片输入][inputs]、[Google 桌面附件][google-app]、[Google 移动端链接][mobile]

**直接提交两张附件**，Codex CLI 可重复使用 `--image`。Antigravity CLI 的 `-i` 接受初始指令，直接执行并保留会话。其非交互输入只记录了文本方式。两家的 `-i` 含义不同。[Codex CLI][codex]、[Antigravity CLI][agy]、[非交互输入协议][headless]

## 两张图如何分工

一种可核对的示例是先放 `01-photo.jpg`，再放 `02-reference.png`，在同一段文字中同时写清序号、画面特征和用途。OpenAI 建议按顺序说明各图作用。查阅的文档没有给出跨客户端拖放顺序、角色字段或模型一定遵循角色的保证。[多图参考说明][edit]、[Google 附件与路径][mention]

> 请重绘图 1（实拍），保留人物本人的面部特征和原场景。按图 2（白模参考图）调整发型、服装轮廓、姿势、取景、光线方向和阴影。保留实拍的皮肤与织物质感，避免把灰白材质或白模脸型带到成片。请另存新图，保留两个输入文件。若缺图或无法辨认用途，请先说明。

## 各入口能做到哪一步

| 入口 | 能传什么、何时开始 | 附件与目录的限制 |
| --- | --- | --- |
| Codex 桌面链接 | `codex://new?prompt=<指令>&path=<目录>`，两个值分别做 URL 编码。指令停在输入框，用户发送后才开始。[深层链接][links] | `path` 要有效的本地绝对目录。新会话链接未列图片参数。把文件名写进指令只传了文字。[深层链接][links] |
| `codex app` | 打开指定工作目录。未安装时可能进入安装流程。[命令参考][codex] | 本机 `codex app --help` 未列初始指令或附件。`codex queue --help` 面向已有会话的文字队列，不能据此认定图片已附上。 |
| Codex 交互和非交互 CLI | `-C` 选目录，按顺序传两次 `--image`，附初始指令。`codex exec` 直接运行，也能从标准输入读指令。普通 `codex` 带指令会启动会话，勿假定会停在草稿。[命令参考][codex] | 两个图片参数各指一个文件，可用 JPEG 或 PNG。一次性目录若在 Git 仓库外，`exec` 有 `--skip-git-repo-check` 选项。需要先看草稿可用空白交互会话，逐张粘贴再输入指令。[图片输入][inputs]、[命令参考][codex] |
| Antigravity 桌面 | 可直接在消息框拖入两图，粘贴文字后手动发送。要指定目录可创建 Folder project 并添加目录。[桌面操作][google-app] | 本地内嵌图上限 20 MB，更大的文件按路径引用。`@` 提及文件提供完整路径，代理按需读取。Google 明确记载的 `antigravity://open?prompt=…` 预填说明适用于 iOS 和 iPadOS，Mac 支持情况未证实。[附件与路径][mention]、[移动端说明][mobile] |
| Antigravity 交互 CLI | 在目标目录启动空白 `agy`，逐张拖入或粘贴，补文字，按 Enter 开始。Mac 可用 Control-V 或 Command-V 粘贴图片。[输入说明][paste]、[快捷键][keys] | `--project` 指项目名或 ID，`--add-dir` 扩大工作区。未查到等同于 Codex `--image` 的参数。[命令参考][agy] |
| Antigravity 自动启动 | `agy -i` 运行指令并继续交互，`agy -p` 运行一次后退出。可在指令中点名工作目录内两个文件，请代理读取。[命令参考][agy] | 路径需要另行读取。`--input-format stream-json` 只接受字符串或文本块，传入图片块会报错并结束会话。即使工具操作被拦截，`-p` 也可能退出码为 0。[输入协议][headless]、[权限说明][permissions] |

**最少手动步骤**。Codex 打开预填链接后，按住 Shift 依次拖入两图，核对后发送。Antigravity 打开会话，依次拖入两图，粘贴指令，核对后发送。没有链接时，两端都能手动输入文字。先看清两张图和顺序，若只出现文件路径或缺一图，先停在输入框检查。[OpenAI 图片输入][inputs]、[Google 桌面操作][google-app]、[附件与路径][mention]

## 怎样判断交接结果

1. **打开与复制**。macOS 的打开回调能说明哪个应用打开了 URL。系统剪贴板能存多个项目，接收方自行选择读取的表示形式。没有查到任一桌面端承诺一次粘贴两图加文字并维持顺序。可以只复制指令，图片单独拖入。通用剪贴板启用时，同一 Apple 账户的附近设备也可能取得内容。[NSWorkspace][workspace]、[NSPasteboard][clipboard]、[通用剪贴板][universal]
2. **草稿与提交**。输入框中可辨认的两张图片只能证明客户端已列入草稿。若另做程序接入，Codex App Server 可在 `turn/start` 的输入列表中放文字与两个 `image` 或 `localImage` 项，并指定 `cwd`。可核对同一轮 `userMessage.content` 记录的两个图片项及顺序。`localImage` 项仅记录本地路径，仍需核实读取成功。Google 的独立 Python SDK 支持图片对象和文本列表，也不代表桌面端已接收草稿。[Codex App Server][server]、[Google SDK][sdk]
3. **重绘完成**。OpenAI 单列了生成与编辑能力，使用内置生成会消耗额度。Google 的 `generate_image` 工具支持创建或编辑及可选的 `ImagePaths`。这些说明无法证明某次会话有权限、已调用工具或正确用了两图。核验需另看工具结果、实际输出图及其是否符合指令。[OpenAI 图片编辑][edit]、[Google 工具说明][tools]

## 适用范围和权限

- 只核对了官方资料及本机公开版本、命令帮助。Codex CLI 为 `0.180.0-alpha.5.1`，核对了 `codex --help`、`app --help`、`exec --help`、`queue --help`。OpenAI 当前文档用 ChatGPT 桌面端名称并保留 `codex://` 兼容入口。Antigravity 桌面版为 `2.43.1`，Antigravity CLI 结论依据官方说明。Google 在 CLI 1.4.9 加入原生终端粘贴与拖图，1.5.18 修复附件截断或损坏。[OpenAI 桌面命令][links]、[Google 版本记录][changes]
- [AI 排除文件夹](../../GLOSSARY.md)按文件副本判断。交接前需核对两图来源和允许交给外部服务的范围，避免把整座图库作为工作区。目录选择、macOS 文件访问、代理命令审批、图像生成额度分别生效。网络卷也受系统访问控制，模拟按键或控制其他应用可能需要额外权限。[Apple 文件访问][access]、[Codex 权限][codex]、[Google 权限][permissions]、[生成额度][edit]
- 未读取图库、启动桌面应用、提交任务或调用生成。未对特定版本的粘贴顺序、实际附件接收、模型读取和成图效果做端到端验证。以上不决定产品默认发送方式。

[links]: https://learn.chatgpt.com/docs/app/commands#deep-links
[inputs]: https://learn.chatgpt.com/docs/image-inputs
[edit]: https://learn.chatgpt.com/docs/image-generation
[codex]: https://learn.chatgpt.com/docs/cli/reference
[server]: https://learn.chatgpt.com/docs/app-server
[google-app]: https://antigravity.google/docs/learn/knowledge-work/
[mention]: https://antigravity.google/docs/at-mentions/
[mobile]: https://antigravity.google/docs/mobile/getting-started/
[agy]: https://antigravity.google/docs/cli/reference/
[headless]: https://antigravity.google/docs/cli/headless/
[paste]: https://antigravity.google/docs/cli/prompting/
[keys]: https://antigravity.google/docs/cheatsheet/
[permissions]: https://antigravity.google/docs/learn/permissions-and-unattended-runs/
[changes]: https://antigravity.google/docs/changelog/
[tools]: https://antigravity.google/docs/hooks/
[sdk]: https://antigravity.google/product/antigravity-sdk/
[workspace]: https://developer.apple.com/documentation/AppKit/NSWorkspace/open%28_%3AwithApplicationAt%3Aconfiguration%3AcompletionHandler%3A%29
[clipboard]: https://developer.apple.com/documentation/appkit/nspasteboard/
[universal]: https://support.apple.com/en-ie/102430
[access]: https://support.apple.com/en-mide/guide/security-pdf/secddd1d86a6/1/web/1
