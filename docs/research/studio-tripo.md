# Tripo 服装设定图到 Blender

对应工单 [Tripo 怎样从服装设定图生成可在 Blender 继续加工的衣物？](https://github.com/SakurazukaKen/luma/issues/240)

**建议先用同一件衣物的独立视图生成网格，在 Blender 检查后再试穿。** 只有整身图时，可先提取衣物参考图，或生成整身后再分件。两条路线都需要核对遮挡处。Tripo 的分件和自动绑定不能证明衣物已适配目标三维人体白模。[图像准备](https://www.tripo3d.ai/product-doc/studio/model-generation/image-preparation) · [分件说明](https://www.tripo3d.ai/product-doc/studio/module-post-processing/segmentation) · [Blender 蒙皮说明](https://docs.blender.org/manual/en/5.0/animation/armatures/skinning/parenting.html)

## 设定板如何交给 Tripo

- **多视角建模要拆图。** 将同一件衣物按视角分别裁出，保留完整轮廓，统一姿势、比例、光照和背景。左右以穿着者为准，可用单侧口袋检查方向。按正、左、背、右整理，实际按界面的方向槽放图。整张拼板作为单图输入没有逐视角对应关系。Batch 会逐张生成不同模型。[官方多视角示例](https://www.tripo3d.ai/blog/multi-view-to-3d)
- **Studio** 的 Multi-view 使用 2–4 张图，指南要求至少正面加一侧，推荐四面齐全。可用 PNG、JPG、WebP，建议各至少 512 × 512。单图可直接建模，或先生成其他角度。生成的背面属于推测，需核对设计。[Studio 多视角指南](https://www.tripo3d.ai/product-doc/studio/model-generation/multi-view-to-3d) · [图像准备](https://www.tripo3d.ai/product-doc/studio/model-generation/image-preparation)
- **Studio MCP** 要求每图小于 20 MiB。多视角建模按字段传入 `front` 和 `left`、`right`、`back` 中至少一个，所以正背两图也满足其文档要求。若先由单图生成四面，按 `result_key` 核对方向，逐张重新上传后对应填入建模字段。勿按文件名或返回顺序猜方向。[MCP 指南](https://www.tripo3d.ai/product-doc/studio/mcp/mcp-guide) · [MCP 工作流](https://github.com/Tripo-Developer/Tripo-Studio-MCP/blob/main/skills/tripo-studio-mcp/references/workflows.md)

## 从整身角色到白模服装

| 阶段 | 如何判断 |
| --- | --- |
| 整身角色 | 能看见衣物仍可能只是人体表面的纹理或连体网格。若只有整身设定图，Studio 的 Character Extraction 可先提取上衣、裤子等二维参考图。[图像准备](https://www.tripo3d.ai/product-doc/studio/model-generation/image-preparation) |
| 可拆分部件 | 支持的高清模型可在生成时启用 Generate in Parts，此类结果不能再用 Segmentation。另一条路是先整体生成，再按描述或粒度分割。后分割会将四边面三角化。MCP 后续选择部件时要用新模型 ID 和服务返回的确切部件名。[分件限制](https://www.tripo3d.ai/product-doc/studio/module-post-processing/segmentation) · [MCP 工作流](https://github.com/Tripo-Developer/Tripo-Studio-MCP/blob/main/skills/tripo-studio-mcp/references/workflows.md) |
| 独立衣物 | 建议在 Blender 隐藏人体后单独检查衣物，排除残留皮肤、缺失背面、袖口或下摆被封死。分割可能留下开放切面，面向打印的 Fill Parts 会封面，不能据此判断衣物内部形状正确。[分件与填充](https://www.tripo3d.ai/product-doc/studio/module-post-processing/segmentation) |
| 白模服装 | 建议样板对齐目标体型和静止姿势，绑定目标骨架并核对权重。用抬臂、屈肘、坐姿检查穿插、错误牵拉和轮廓，再验证脱换、重新加载。自动权重可能需手调，哪些动作及偏差可接受需由制作者验收。[Blender 蒙皮说明](https://docs.blender.org/manual/en/5.0/animation/armatures/skinning/parenting.html) |

## 回到 Blender

- **直接发送**。DCC Bridge 官方列出 Windows 或 macOS、Blender 4.1+、Chrome 116+ / Edge 116+ / Opera 102+，套餐为 Pro、Max 或 Team。启用插件，Studio 打开 DCC Bridge 的 Blender 开关，侧栏显示 Connected 后用 Export → Send To → Blender。检查场景新增对象。官方只说明这条发送路径，不能据此假定改动自动回写。另一个能在 Blender 内发起生成的 API 插件单独计费。[Bridge 安装与限制](https://www.tripo3d.ai/integrations/blender)
- **文件交接**。Studio 可导出 FBX、OBJ、GLB、USDZ、STL、3MF。继续编辑四边面可优先试 FBX，GLB 便于携带材质但可能三角化。MCP 可请求 Blender 预设并嵌入纹理，导出成功后凭导出 ID 获取短期下载链接。两种来源均可在 Blender 用 File → Import 导入，复核比例、朝向、拓扑、部件和贴图。[导出格式](https://www.tripo3d.ai/product-doc/studio/export-and-integration/export-dcc) · [MCP 文件交接](https://github.com/Tripo-Developer/Tripo-Studio-MCP/blob/main/skills/tripo-studio-mcp/references/delivery.md) · [手动导入](https://www.tripo3d.ai/help/features/how-to-export-and-import-to-dcc-tools)

## 外发与积分

本地裁图可离线完成。Studio 上传时图像已外发。MCP 先申请上传授权，再向指定地址 PUT 图像内容，提交建模是后续步骤。收费任务提交后若状态不明，先查原任务，重复提交可能再次扣费。[上传流程](https://github.com/Tripo-Developer/Tripo-Studio-MCP/blob/main/skills/tripo-studio-mcp/references/delivery.md) · [任务计费](https://www.tripo3d.ai/product-doc/studio/mcp/mcp-guide)

MCP 仅支持个人账户。按官方参考表，生成多视角图片和拆图有会员限制但不扣积分。以 HD v3.1 为例，单图或多图建模基础价均为 15 积分，多图需付费套餐。生成时分件可能另加 30，且须关闭纹理。后分割每次 40，重新分割再计费。纹理等另算。导出自有模型有套餐和次数限制，实际权限与总价须在提交前核对。[MCP 积分表](https://github.com/Tripo-Developer/Tripo-Studio-MCP/blob/main/skills/tripo-studio-mcp/references/credit-rules.md) · [重新分割费用](https://www.tripo3d.ai/product-doc/studio/module-post-processing/segmentation)

本次只核对公开资料，未上传、生成或扣费。衣物是否完整、分件能否保留到 Blender、动作表现及实际加工成本均待样板验证。
