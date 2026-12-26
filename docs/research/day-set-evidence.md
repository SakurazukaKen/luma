# 已有的人脸和整图向量能否区分同人换装与同装换景

**能提出候选，不能从现有两份向量直接拆出衣服和背景。** 建议先用缓存做单日原型。先判断人物能否对应，再在同一人物的候选内判断服装。整图相似度用于安排核对顺序。衣着证据不足时集中待整理。只有盲测证明局部特征能减少纠错且守住混人风险，才值得增加计算。

本研究回答 [#156](https://github.com/SakurazukaKen/luma/issues/156)，以 [#154 的单日目标](https://github.com/SakurazukaKen/luma/issues/154)和 [Luma 公开版本 e98baea](https://github.com/SakurazukaKen/luma/tree/e98baea86b1f90d98925c4da2727d74fa7e34e13) 为准。仅核对源码和论文，未运行真实图库基准。以下试验方案不代表已实现的功能。

## 现有证据

| 证据 | 可以回答什么 | 限制 |
| --- | --- | --- |
| 人脸 | [检测与对齐](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Benchmarks/Faces/detector.py#L106-L163)后用 112 × 112 的脸部区域生成 512 维单位向量。[点积、双眼和检测分](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/Faces.swift#L4-L54)可用于筛选相似脸。 | 输入没有系统覆盖衣服。检测分衡量检出质量，不能确认身份。匿名分组和模特样本匹配的门槛不同，[新版人脸基准](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Benchmarks/Faces/README.md#L58-L76)也明确尚未校准。 |
| 整图 | [EmbeddingGemma 2 编码](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Semantic/embedding_gemma.py#L86-L104)对有效位置求均值后归一化，每个输入输出一个 768 维向量。[索引](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/SemanticIndex.swift#L90-L112)按画面来源关联像素和向量。 | 这里的掩码筛出有效位置，没有标记衣服像素。索引没有可按人物框重新池化的空间特征。人脸和整图使用不同模型与维度，无法用两者相减得到衣服向量。 |
| 人工标注 | [逐人记录](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/People.swift#L39-L60)可关联模特、造型、角色与服装版本。[衣色](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/docs/subject-colors.md#L3-L7)属于指定画面中的人物。 | 衣色没有[自动预测值](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/docs/subject-colors.md#L37)，同色可有不同版型。角色相同也可能[服装版本未知](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/GLOSSARY.md#L70-L83)。两条空值不能证明同装。 |
| 人物区域 | [逐人姿势](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/docs/subject-pose.md#L3-L13)可提供已匹配人物的肩髋等坐标。[角色候选](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/CosCandidates.swift#L179-L223)会重新裁图编码，再与获授权的参考图比较。 | 关节和矩形没有给出服装轮廓。按需编码参考区域不等于全日已有衣服向量，角色候选也[只供排序](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/CosCandidates.swift#L151-L164)。 |

当前 Mac 套图接收已排序的照片组。单主体人工分支要求模特和场次非空，按场次、模特、造型、作品、角色、服装、发色、衣色、背景组成的键归组。未标注且无人工修正的合格单脸候选按目录分段，从段首算 900 秒，按背景分别做人脸分组。整图相似度没有直接参与服装判断。[现有实现](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/SemanticPhotoSets.swift#L12-L118)

因此，换景或离场再回来可能触发旧规则拆分，短时间内换衣也可能落进同一个人脸建议组。[现有测试](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Tests/SemanticPhotoSetTests.swift#L50-L112)明确要求部分跨时段和跨背景样例分开。单日目标需要单独验收，同时保留[尊重人工拆分、多人防误合](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Tests/SemanticPhotoSetTests.swift#L114-L148)等保护。[拍摄场次](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/ShootingSessions.swift#L24-L39)描述连续拍摄，允许同一套衣服横跨多个场次，无需改写场次。

## 论文能支持到哪一步

- [Xiao 等，ICLR 2021](https://openreview.net/pdf?id=gl3D-xY7wLq)在图像分类中替换背景，发现背景可以影响判断。由此应专测同装换景和同景换装。该实验没有测 Luma 的整图编码器。
- [Gu 等，CVPR 2022](https://openaccess.thecvf.com/content/CVPR2022/papers/Gu_Clothes-Changing_Person_Re-Identification_With_RGB_Modality_Only_CVPR_2022_paper.pdf)在换装行人重识别中专门抑制服装信息，以便跨衣着识别人。直接采用这种身份分数会丢掉本任务还要判断的换装差异。
- [Ge 等，DeepFashion2，CVPR 2019](https://openaccess.thecvf.com/content_CVPR_2019/papers/Ge_DeepFashion2_A_Versatile_Benchmark_for_Detection_Pose_Estimation_Segmentation_and_CVPR_2019_paper.pdf)分别标注服装区域、款式、尺度、视角和遮挡。[Kuang 等，ICCV 2019](https://openaccess.thecvf.com/content_ICCV_2019/papers/Kuang_Fashion_Retrieval_via_Graph_Reasoning_Networks_on_a_Similarity_Pyramid_ICCV_2019_paper.pdf)在服装检索中比较整体及局部特征。这些工作支持测试局部线索，不能据此推断简单裁图能达到相同效果。

## 两个方案共用的规则

1. **先限定范围。** 以选定拍摄日内的[照片组](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/GLOSSARY.md#L7-L23)为输入，RAW 与 JPG 成组。按文件副本先排除无权访问、AI 排除和回收项，再复用同一[画面版本](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/GLOSSARY.md#L46-L53)的结果，保留人工拆分。日期不明单列。读取和展示前核对[授权](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/Analysis.swift#L94-L127)、[画面及模型版本](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/SemanticIndex.swift#L951-L966)和[分析代次](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/SemanticPhotoSets.swift#L131-L137)。换图、改框、撤权或清除分析后丢弃相关建议。
2. **先核对人。** 已确认的不同模特、人工否决或拆分禁止合并。没有可靠标注时，仅用清晰且归属唯一的人脸比较全天固定代表，同时要求最佳分足够高且领先次选。沿用[唯一归属与固定代表](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/Faces.swift#L173-L209)及[同框竞争检查](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/Faces.swift#L234-L269)。若甲近乙、乙近丙而甲与丙不相符，乙不能把两组接起来。无脸且无可靠人工身份、多人归属不清或有冲突的照片集中待整理。衣服再像也不能绕过这一步。
3. **再核对衣服。** 只比较同一拍摄主体的证据。明确不同的服装版本分开，明确相同且无冲突的可跨景归回。时间、目录、场次和背景仅帮助排序。推测组保留候选状态，移动、拆分、合并只影响原型内存，不写回模特档案或任何人工标注。

### A · 仅用缓存

不补读原图做分析，不补跑模型。在同人的候选中，按已有逐人造型和衣色线索列出可能的服装组，用整图余弦排序。无法核验的缓存按缺失处理。没有独立衣着证据时，整图高分只提示优先核对，低分也不能判作换装。例如，同一人上午和下午均有相同的已确认服装版本，即使背景完全不同也可以归回。相反，同一棚内连续拍摄且只有人脸和整图高分，仍应核对是否换装。

### B · 在 A 上补算局部特征

只对人物已能对应、服装仍不明确的照片及其代表图试算。按[现有核验和裁图方式](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Sources/CosCandidates.swift#L105-L119)从获授权的当前画面取样。利用已有可靠肩髋点选取躯干部位，分别测试以下增量，身份判断保持不变。

- **B1** 比较躯干分区的颜色分布，观察光线变化和同色异装下的错误。
- **B2** 对同一区域另用现有图像编码器生成局部向量，比较图案与版型能否弥补 B1。不训练新模型。同一人物下逐一比较固定服装代表，最佳局部分足够高且明显领先其他服装时才建议归入，否则待整理。对每种分数独立校准门槛和次选差距。

裁图仍可能带入头发、手臂、道具和背景。区域太小、关节缺失、遮挡、与旁人重叠或只看到上身而区别仅在下装时，保留不确定性。缺少可比区域时回退 A，不能默认同装。额外读取、解码和编码均计入 B 的成本。试验产生的裁图和特征只留在本机内存。

## 如何盲测

1. **独立标注。** 在获授权的隔离样本中，由看不到算法输出的两人分别记录日内匿名人物、衣着、场景和可判断性，争议复核，无法确定单列。事先约定配饰或外套变化是否算换装。整日划分调参与盲测集，避免同场次、连拍、同版副本跨集，另报未见人物表现。盲测真值不能回流为输入。分开报告隐藏人工答案和保留原有人工辅助两种条件。
2. **直接测试问题。** 对同一人取三张照片。以甲为参考，乙同装换景，丙同景换装。比较整图、B1 和 B2 各自把乙排在丙之前的比例，平局、缺失和可比较数单列。再测异人同装同景能否通过人物判断。覆盖同色异装、仅下装改变、妆造变化、跨场次返回、穿插拍摄、背身、遮挡、多人和缺缓存。三张对照只检验排序，另在完整拍摄日检验最终分组。
3. **冻结再比较。** 预先锁定模型版本、选代表方法、门槛、风险上限和成本预算。同一批拍摄日分别运行旧规则、A、A 加 B1、A 加 B2。另做去掉整图排序的对照。先统计未经人工纠正的结果，再随机平衡不同方法的展示次序，记录整理到正确分组所需的操作数和时间。
4. **按日报告分子和分母。** 先看混人，再看换装误合、换景归回和纠错负担。每个照片组只计一次，同版副本不重复加权。待整理区不作为一个合并组。分母为零标为无数据。按拍摄日配对报告差值和不确定性，少量样本中未观察到混人不能证明风险为零。

| 指标 | 计算口径 |
| --- | --- |
| 混人组比例 | 在可核对且含至少两个照片组的自动组中，混入不同模特的组数 ÷ 此类自动组总数 |
| 换装误合率 | 同人异装却同组的照片组对数 ÷ 全部可判定同人异装对数 |
| 换景归回率 | 同人同装跨景且成功归回的对数 ÷ 全部可判定同人同装跨景对数，漏检和待整理也在分母 |
| 覆盖与成本 | 全部合规照片组中自动归组、待整理、局部特征可用的比例分别报告。另计每百组的移动、拆分、合并次数与人工耗时，记录冷启动和复用时的延迟、峰值内存和额外读取量。 |

**采用条件。** 在相同混人风险约束和相近覆盖率下，只有 B 在留出的拍摄日稳定减少换装误合或提高换景归回，另一项无明显退化，且节省人工时间、符合计算预算，才考虑补算。若误差主要来自人物归属或可见部位不足，优先改善待整理流程。实际收益、可接受阈值和设备开销仍需盲测确定。
