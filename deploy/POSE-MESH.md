# 日系女性白模的三维资产

Luma 的「日系女性」是固定比例的成年练功服素体。头脸、瞳面、发束和服装造型为本项目制作，均用三维曲面与灰阶材质表现。身体取自 MakeHuman Community 的 MPFB2 核心数据。页面从本机资源直接读取成品，无贴图、照片或在线依赖。

## 许可与来源

MakeHuman Team 将 MPFB2 的基模、变形和权重等图形数据按 [CC0 1.0 Universal](https://creativecommons.org/publicdomain/zero/1.0/) 发布，见[官方许可说明](https://static.makehumancommunity.org/about/license.html)、[核心资产问答](https://static.makehumancommunity.org/mpfb/faq/can_i_sell_models.html)及下表固定版本的许可文件。基模文件标注的权利人为 Data Collection AB、Joel Palmius 和 Jonas Hauquier。只取图形数据，未采用 MPFB2 或 MakeHuman 程序代码。

[上游版本](https://github.com/makehumancommunity/mpfb2/tree/30c159e4632ce72a6c0c6ec9650987cf432608cc)为 `30c159e4632ce72a6c0c6ec9650987cf432608cc`。各链接指向实际使用的文件，SHA-256 按原始文件字节计算，压缩文件保留压缩状态。

| 文件 | SHA-256 |
| --- | --- |
| [LICENSE.md](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/LICENSE.md) | `5cefb60680cb9efd4550a2e65d719021cfbec9dad3658481d11d48ae863ce04d` |
| [LICENSE.ASSETS.md](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/LICENSE.ASSETS.md) | `f6089cba01cb570a24712b41ab8a586ccd3cc5ef53dc266ca50b95c288956d2c` |
| [base.obj](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/src/mpfb/data/3dobjs/base.obj) | `8e761e6624b8f54536409135d1636da63b32486a90d4897f84e121d144f6fb4c` |
| [weights.default.json](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/src/mpfb/data/rigs/standard/weights.default.json) | `154b866774a8c2b055a8e86419f22a87b76c60440fdcb70bcb78345f00924e89` |
| [african-female-young.target.gz](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/src/mpfb/data/targets/macrodetails/african-female-young.target.gz) | `1147ae55ecb0f66bade3f45176b3af187e265878322db172ad1090e9f3108e84` |
| [asian-female-young.target.gz](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/src/mpfb/data/targets/macrodetails/asian-female-young.target.gz) | `ee17da733288434e5b6fa120497f1fa6e72bf7faad5d694b0431d7275139170d` |
| [caucasian-female-young.target.gz](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/src/mpfb/data/targets/macrodetails/caucasian-female-young.target.gz) | `e9d6212373ac5f1e2c596fa145e363385f4d169c3c6c88ede3bab93b681af041` |
| [female-young-averagemuscle-averageweight-idealproportions.target.gz](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/src/mpfb/data/targets/macrodetails/proportions/female-young-averagemuscle-averageweight-idealproportions.target.gz) | `e23ce571fde4469264a520c5631f19b8a75f20a2bb0a56d315ca7fbeb683d19f` |
| [universal-female-young-maxmuscle-averageweight.target.gz](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/src/mpfb/data/targets/macrodetails/universal-female-young-maxmuscle-averageweight.target.gz) | `b1b77fc23f47ebe4a47b14651aadcedf44b2d9c2a1323fbda396952b98632627` |
| [universal-female-young-averagemuscle-minweight.target.gz](https://github.com/makehumancommunity/mpfb2/blob/30c159e4632ce72a6c0c6ec9650987cf432608cc/src/mpfb/data/targets/macrodetails/universal-female-young-averagemuscle-minweight.target.gz) | `5c65527e5d6e83b98ffa3da5bd61372eff70f89e95585bdacd0e3f70e48062aa` |

## 派生过程

1. 离线解析 OBJ，对每个顶点叠加上表六组成年女性变形的坐标增量。按表中顺序，系数为 0.20、0.46、0.34、0.52、0.13、0.14。关节标记组的中心用于确定初始朝向，只保留身体外表面。
2. 平滑练功服轮廓并消除私密细节。将权重合并为骨盆、躯干、头部，以及左右各六段的上臂、前臂、手、大腿、小腿、脚。调整肩颈、手掌、手指弧度与屈伸过渡，按固定 15 关节的长度烘焙为米制初始姿势。
3. 移除原头脸，重新塑造日系头型、弧形眼睑、分层瞳面和短发。以样条轮廓生成曲面，在头顶、侧边与刘海铺设渐细发束。领口和袖口随初始网格形变。删除辅助面和未引用的顶点。
4. 保留每个顶点最大的三个权重并归一化，以 10 字节表示一个顶点。前三个小端有符号 16 位数为坐标乘 30000，随后两字节各含两个 4 位值，依次为三项关节索引与材质。末尾两字节为前两个权重，第三个权重取 255 减去前两项。每个四边面由四个小端无符号 16 位顶点索引组成。顶点与四边面分别编码为 Base64。

[成品数据](web/pose-female.js)含 28,144 个顶点和 27,020 个四边面，SHA-256 为 `190d1f8a809e0f543e851c5b4b11a95c9612d8e3a950932d7a34f733ed6569e4`。可用 `shasum -a 256 deploy/web/pose-female.js` 校验。交互和导出共用 [pose-model.js](web/pose-model.js) 的双四元数蒙皮与 CPU 光栅化。内置「中性素体」继续使用原有参数曲面。

## 私有构建与回退

常规构建使用仓库内置的日系女性和中性素体。私有模型、原件和包含模型的输出均留在仓库外，使用方需确认相应素材的授权范围。上文 CC0 声明仅适用于所列公开图形数据。

Mac 2.5.0（36）按[私有白模构建步骤](luma2/POSE.md)同时指定 `LUMA_POSE_MESH` 和 `LUMA_POSE_MHR`，会在八款原始素体之外提供标准 SAM。独立演示默认正面显示「SAM 造型」和「及肩短发」。只指定后者或校验失败都会停止构建。若提示「标准 SAM 造型资源不可用」，请更新完整白模资源后重新打开。该版本不会自动换成旧素体。

- Mac 主应用及预览构建读取可选环境变量 `LUMA_POSE_MESH`，取值为受控私有目录中 `standard.lumamesh` 的绝对路径。预览核验使用同一个变量。显式指定后，路径无效、文件缺失、符号链接或字节与固定版本不同都会使打包失败。
- Web 私有暂存环节运行 `python3 -I -S -B deploy/pack_pose.py "$LUMA_POSE_MESH"`，将标准输出写入独立暂存区的 `pose-female.js`。其余五个静态文件和脚本顺序不变。打包脚本只接受[固定的两份输入](pack_pose.py)，在完整核验后将纯几何数据按 Base64 追加到原有资源。私有版本限受控环境使用，离线浏览器的缓存中也有这份资源。
- 取消变量后重新生成常规应用，Web 恢复同版本原始 `pose-female.js` 并刷新离线版本。请勿将构建产物覆盖到仓库。已存在的私有构建和其他设备的缓存需要各自处理。

### 原始几何与可选发型

私有构建使用 `LMF2`。八套 OBJ 的 50,454 个顶点和 98,541 个三角面全部按源文件顺序保留，包括原始头脸、手脚、眼部和随模型提供的头发。原有边界与缺口保持原样。白模使用统一灰阶光照与按变形后的面重建的法线，不加载材质引用或纹理。顶点坐标在原文件六位小数精度下逐点一致。关节是另行标注的驱动点，蒙皮权重由各肢段和网格连通性计算，使用各自的逆绑定帧。测试中还原绑定姿势的最大单轴坐标误差小于 10⁻¹² 米。

文件以四字节标记开头，随后为八套模型。每套以两个小端无符号 16 位整数记录顶点数和三角形数，接着依次是单侧髋、膝、踝、肩、肘、腕和头部的三维标记，另有两个 16 位发型适配比例。每个顶点含三个小端有符号 32 位坐标和四字节骨骼权重信息。所有坐标均为整数微米。每个三角形使用三个小端无符号 16 位索引。无文件名、用户数据、脚本、纹理或外部引用。

仅指定 `LUMA_POSE_MESH` 的私有版在编辑器中只列出八款原始模型。独立演示和未匹配到角色搭配的可编辑实拍对照从 Art_Miss 和发型「原样」开始。「原样」保留 OBJ 自带的长发和头脸。逐点、逐面核对八套源文件后确认，Art_Lady 头顶的 48 个边界顶点在源文件中已围成开口，Art_Maid 也有开口。保留这些边界，低头或俯视时可能看到缺口。

仅含原始素体的版本在可编辑实拍对照时优先使用已匹配的角色搭配。独立编辑器可另选发型，选中的发束只叠加在原模型上，可能与原有头发或肩臂相交。

### SAM 网格造型

**标准 SAM** 用随包的中性 MHR 网格（`LMR1`）演示和编辑动作。**原片网格**只为本次选中的人物生成，头部朝向、四肢姿态和相机都由 SAM 估计。即便选用同一造型，原片网格与标准体型的轮廓仍可能不同。网页按当前副本和选定人物读取 [NAS 保存的原片网格](RTMPOSE.md#在-web-生成原生网格)，造型切换不改写已存结果。

网页「照片转白模」和 Mac 的「SAM 造型」默认采用 Maid 的脸型和身体比例。在同一身形上可切换 Maid、Lady、Girl 三款原作脸型，不改变发型和动作。九款分层发型中，「双马尾」采用低扎造型。选「无发」仍保留所选脸型。刘海随转头自然遮住眉眼时，无需修正。

网页默认使用及肩短发。如果人物唯一匹配到已确认且无重名的角色，可沿用浏览器里保存的发型。试换脸型和发型不会改写搭配。

Mac 在标准 SAM 下自动匹配唯一的角色搭配。旧搭配没有脸型时采用 Maid，保留原发型和旧记录。旧通用版的 `neutral/none` 对应「无发」，`female/pony` 对应「高马尾」。无匹配时默认 Maid 和「及肩短发」。手动选择仍可用的原始体型时，未另选发型就保留「原样」。

Mac 版 Luma 2的「照片转白模」只展示[原片网格](RTMPOSE.md#mac-单图)。有可用的 `LMF2` 资源且头部和躯干定位可靠时，可在同一网格上试换脸型和发型。若唯一匹配到已确认角色的搭配，只沿用其中的脸型和发型。默认用 Maid 和「及肩短发」。缺少造型资源时仍显示已生成的网格。

Mac、网页和 iPad 的单图预览在造型可用时提供「目光跟随」。初次打开默认关闭。开启后，双眼先转向虚拟摄像机，视角偏移增大时头部逐渐跟上。发根和下颌随头部转动，颈根和身体保持原位。原片网格始终使用透视投影，[缺少 EXIF 时沿用估算焦距](RTMPOSE.md#mac-单图的镜头和透视)。画面平移和数字缩放不改变视线。关闭后在当前机位恢复原有头部和眼睛朝向。开关只在当前窗口或白模面板内有效。

在单图预览中，「聚焦人物」和「查看全图」只改变裁切。「全身取景」按当前角度和镜头重新计算观察距离。再次点击或切到「叠加」会回到原片的取景范围，保留当前角度、焦距和人物聚焦选择。Mac 点「原片构图」、网页点「原片视角」会恢复原片的机位和焦距。换人时沿用开关，按新人物的原姿势和机位重新计算。详见[三端取景核对记录](../docs/sam-gaze-checks.md)。

跟随以生成时的头颈姿势为基准，按头部到镜头的相对角度平滑过渡。下表是近似角度，偏航和俯仰同时发生时两者共同减弱跟随。原本已转头的人物只用剩余转动范围。头部与躯干方向相互矛盾时保留原姿势。

| 方向 | 头部开始分担 | 最多额外转动 | 计入原姿势后的转动上限 | 逐渐减弱至完全停止 |
| --- | ---: | ---: | ---: | ---: |
| 左右 | 9° | 43° | 72° | 61° 至 125° |
| 上下 | 5° | 20° | 38° | 34° 至 78° |

使用[私有构建的测试环境变量](luma2/POSE.md#验收)并安装网页测试依赖后，在仓库根目录运行 `node --test deploy/pose-sam-faces.test.cjs deploy/pose-surface.test.cjs`。测试将三款脸型装到合成的原片网格上，核对瞳孔、眼睑遮挡、头颈、发型、连续绕行和返回、预览交互与请求。未提供 `LUMA_TEST_LMF2` 的常规构建会跳过需要这些脸型的检查。

离线画面对照使用同一份 LMR1 中性参考网格，按原片网格格式送入单图预览。固定 135 mm，分别在近景和全身取景下对照开关。Maid 及肩短发在 12° 主要转眼，35° 和 55° 头部跟随，75°、90° 和 110° 逐渐减弱，130° 和跨越背面的 ±175° 回到原姿势。反向回到 −55° 时恢复跟随。另以俯仰 ±32° 和斜向机位检查颈肩，以无发、Lady 双马尾和 Girl 长直发检查下颌和发根。实机操作需另行验收。

试换脸型、发型或手调透视只重绘画面，不改变[本机缓存](RTMPOSE.md#本机白模缓存)中的原生网格。切人或关闭时清除当前预览和临时造型。此处不能转入标准体型编辑、另存或导出。

在独立编辑器使用标准 SAM 时，PNG 和三视图按当前外形渲染，姿势版本和 JSON 只记录规范化的 15 个关节及相关信息，不含网格、体型、脸型或发型。
