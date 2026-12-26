# PICO 能直接显示和编辑 Luma 的三维人体白模吗？

[PICO 新一代空间设备能怎样加载、变形和释放 Luma 的人体网格？](https://github.com/SakurazukaKen/luma/issues/204) · **可以用内存中的顶点和三角面直接显示。** 静态展示先用 `MeshModel`。需要连续摆姿时，先试由应用计算形变，再用动态 `RawMesh` 写回。两条路径均无需预制模型文件。SDK 能提交几何变化，拖动手腕时哪些顶点应随之移动仍需 Luma 定义。[PICO Mesh](https://developer.picoxr.com/document/spatial-sdk/mesh/) · [Luma 网格格式](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Semantic/MHR.md#投影与验证)

**版本与证据范围。** 核对 PICO Spatial SDK 6.3 随附指南与 API Reference，目标组合为 BOM 6.3.4 和 PICO OS 6.3。官方兼容表示例明确排除 6.3.4 搭配 OS 6.2。随附发行说明在 **6.2.8 → Added → SpatialPack** 已列出动态网格和程序化骨骼动画。仓库尚无相应 Gradle BOM，未做 APK 编译或真机验证。[版本兼容表](https://developer.picoxr.com/document/spatial-sdk/create-your-first-spatial-app/) · [发行说明](https://developer.picoxr.com/document/spatial-sdk/release-notes/)

## 从照片坐标到空间摆件

- **解码。** `mhr-lod1-v1` 只有格式、宽高和两段 Base64。小端 Float32 XYZ 共 18,439 点、221,268 字节。小端 UInt16 三元组共 36,874 面、221,244 字节。校验格式、尺寸、长度、有限值与范围、面表固定摘要和每个零基索引。传给 `MeshModel` 时将索引无符号扩展成 Int。传给 `RawMesh` 时 `indexCount` 是 **110,622**，最大合法编号 18,438，故 `UNSIGNED_SHORT` 足够。可用单个 `TRIANGLES` 子网格，起点与材质槽均为 0。[格式与校验](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Semantic/MHR.md#投影与验证) · [RawMesh 第一步](https://developer.picoxr.com/document/spatial-sdk/raw-mesh/)
- **放置。** 原点云以正深度中位数归一化，轴向为右、下、远。建议先减固定支点，再转成 `s × (ΔX, −ΔY, −ΔZ)`。Entity 局部坐标为右、上、朝向观察者，单位米。正比例 `s` 由目标展示尺寸与初始包围盒确定，摆姿期间保持不变，避免抬手造成整个人缩放。两轴翻转保持绕序，先沿用原索引并以背面剔除验证朝向。照片焦距仅用于回投对照，不能由该归一化网格推出真人身高。[坐标系](https://developer.picoxr.com/document/spatial-sdk/convert-coordinate-space/) · [Luma 投影约定](https://github.com/SakurazukaKen/luma/blob/e98baea86b1f90d98925c4da2727d74fa7e34e13/Semantic/MHR.md#投影与验证)
- **立体显示。** 将同一三维实体交给空间渲染器，让两眼从各自视点观察。用前后错开的合成标记核验双眼视差、头动视差与遮挡。单相机 `RenderTexture` 是二维预览，向双眼重复显示同一张图无法表达摆件内部的双眼视差。见随附 Spatial Editor → Shader Graph → Camera Index Switch 和 SDK → Rendering → Render 3D scenes or materials to a texture → Limitations。

## 选择几何更新路径

| 任务 | 建议与限制 |
| --- | --- |
| 展示、整体移动或偶尔换姿 | 用位置、三角索引、法线构造 `MeshModel`，以 `MeshResource.createWithMeshModel` 传入局部包围盒和名称。用网格与材质建立 `ModelEntity`，在 `SpatialView.initial` 中一次性 `content.addEntity`。摆放、旋转、缩放只改实体变换。换姿可调用 `replaceWithMeshModel` 整批换几何与边界，检查返回值。大网格高频整批替换有开销。[MeshModel 指南](https://developer.picoxr.com/document/spatial-sdk/mesh-model/) · [SpatialView](https://developer.picoxr.com/document/spatial-sdk/add-3d-content/) |
| 连续形变 | `RawMeshDescriptorBuilder` 声明 `isDynamic(true)`、容量、子网格和覆盖全部可达姿势的局部包围盒。建议将 POSITION 与 NORMAL 两个 FLOAT3 交错放在同一槽，偏移 0、12，步长 24 字节。创建 `RawMesh` 后检查有效性，用 `populateVertexBuffer`、`populateIndicesBuffer` 初填并检查成功，再交给 `MeshResource.createWithRawMesh`。固定面表只写一次。每个更新帧整槽写入 442,536 字节，约 432 KiB，仅为载荷估算。[RawMesh 步骤 1–3](https://developer.picoxr.com/document/spatial-sdk/raw-mesh/) |
| 局部编辑 | 应用维护最新顶点与面邻接，重算受影响三角面及共享顶点法线。调用 `MeshResource.updateRawMeshVertexBuffer(slot, writer)` 时可按绝对字节偏移写。公开签名没有起点和长度参数，未见保证未写字节跨帧保留或只上传局部范围。先整槽提交，再用真机对照验证稀疏写。改索引另有 `updateRawMeshIndicesBuffer`，容量或布局改变可用新的 `RawMesh` 整体替换。[RawMesh 限制与 FAQ](https://developer.picoxr.com/document/spatial-sdk/raw-mesh/) · 6.3 API Reference → `com.pico.spatial.core.ecs.resource` → `MeshResource`、`RawMeshBufferWriter.write` |

**提交约束。** 在应用侧合并拖动输入并预先算好几何，每帧同一槽最多提交一次。写回调在 SDK 调度线程同步执行，仅在回调内使用原生字节序的直接缓冲区，禁止留存、跨线程或等待。静态资源、无效资源和写入失败可返回 false。异常前部分写入可能已生效，失败时安排完整重写。更新成功只表明接受写入。读取位置或索引仍得到创建或整批替换时的快照。[RawMesh 限制、更新和快照](https://developer.picoxr.com/document/spatial-sdk/raw-mesh/)

**材质。** 先用不受光照影响的 `UnlitMaterial` 验证轮廓。观察体积感时用不透明、低金属度的 `PhysicallyBasedMaterial`，配置光照、深度测试与写入。API 的 `MeshResource.hasNormals` 说明构建时通常会补几何法线，指南仍要求受光材质显式提供法线。动态位置写入后没有自动重算法线的承诺。建议按一致绕序累加面叉积后归一化，跳过退化面。原格式无 UV、切线或贴图，纯色即可。[材质](https://developer.picoxr.com/document/spatial-sdk/material/) · [MeshModel 注意事项](https://developer.picoxr.com/document/spatial-sdk/mesh-model/)

## 拾取和摆姿如何保持一致

1. **整件或部位命中。** 程序射线 `scene.rayCast` 检测 `CollisionComponent`，用户手势另需 `InteractableComponent`。可先给可拖部位配球或胶囊代理，随姿势更新。静止时可用 `ShapeResource.createStaticMesh` 贴合表面。构造复杂网格碰撞体会同步建立加速结构，避免逐帧重建或用作动态刚体。[实体交互](https://developer.picoxr.com/document/spatial-sdk/interact-with-entities/) · [碰撞形状限制](https://developer.picoxr.com/document/spatial-sdk/add-collisions-and-external-forces/)
2. **精确到当前表面。** `CollisionCastResult` 提供实体、位置、法线、距离等，`shapeIndex` 和 `materialIndex` 分别指碰撞形状和子网格，均非三角面编号。射线文档明确 GPU 骨骼或混合形状变形与 CPU 静态碰撞面可错位，也未承诺动态顶点写入会更新碰撞体。需要面编号时，建议把射线变到局部坐标，在应用持有的最近成功提交的顶点上求最近交点，保存面编号和重心坐标。见随附 SDK → Physics → Raycast 及 API Reference → `com.pico.spatial.core.ecs.simulation.CollisionCastResult`。
3. **关节编辑。** 公开网格只给出已变形表面。要自然地弯肘，须另建关节、影响权重和约束，或自做表面变形求解。若采用骨骼路线，可另备带蒙皮的模型，或声明 `bones(count)`、`JOINT_INDICES: USHORT4`、`JOINT_WEIGHTS: FLOAT4`，提交前 `setSkeleton`。在蒙皮实体上挂 `SkeletonPoseComponent`，主线程读写关节。若内置动画覆盖手调结果，可在 `AnimationEvents.PostSystemUpdate` 更新。绑定姿势和关节定位须另验，固定拓扑本身无法提供这些数据。[RawMesh 骨骼绑定](https://developer.picoxr.com/document/spatial-sdk/raw-mesh/) · [程序化骨骼动画](https://developer.picoxr.com/document/spatial-sdk/procedural-skeletal-animation/)

## 退出与验证

- **释放。** 构建器、描述符和未提交的 RawMesh 用 `use` 或 `close()`。创建或替换一旦开始，无论成功与否都消耗 RawMesh。切人或退出先取消任务和订阅、注销更新系统、丢弃迟到结果，再显式 `destroy()` 根实体。SpatialView 离开组合不会自动销毁实体。普通网格与材质按持有关系释放，未挂接或经 `toGlobal()` 持久化的资源由调用者 `close()`。清空应用侧数组与加速结构引用。[资源所有权](https://developer.picoxr.com/document/spatial-sdk/resource-overview/) · [实体生命周期](https://developer.picoxr.com/document/spatial-sdk/manage-entity-lifecycle/) · [RawMesh 清理](https://developer.picoxr.com/document/spatial-sdk/raw-mesh/)
- **实验接口。** 6.3 随附 [API Reference](https://developer.picoxr.com/spatial-api/index.html) 上述网格、射线和关节签名未见 `@ExperimentalSpatialApi`。若扩展使用 PICO 实验接口，须核实 Kotlin opt-in 与应用清单 `pico.spatial.use_experimental_api=1`，该标记会阻止 PICO Store 上架。[实验接口限制](https://developer.picoxr.com/document/spatial-sdk/notes-for-experimental-api/) · [升级说明](https://developer.picoxr.com/document/spatial-sdk/upgrade-sdk/)
- **已核对。** 在内存生成 18,437 边双锥，含两个极点。按上述小端布局往返，点面数、字节数、最大索引与预期一致，转轴后每面仍向外。该几何仅与原格式同规模，面表摘要不同，不能当作有效 MHR 输入。
- **真机验收。** 先用非对称小模型核对方向、单面剔除、立体感和命中，再用同规模合成网格对比整批替换、整槽更新和稀疏写。记录求解、写入及帧时间分布，检查姿势极值处裁剪、法线与命中误差。反复切换、关闭、重进后观察内存是否趋稳。若连续更新超预算，可先移动代理，松手后更新完整网格。
