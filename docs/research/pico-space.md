# 白模摆件在 PICO 上能留多久？

[PICO 手势、空间定位和应用生命周期能支持哪几种白模摆件？](https://github.com/SakurazukaKen/luma/issues/205) · 仅核对官方资料，尚未上机。以候选机型 [PICO Space Pro](https://www.picoxr.com/cn/products/pico-space-pro/specs) 为例，按 [PICO OS 6.3 和 Spatial Plugin 6.3.x](https://developer.picoxr.com/document/spatial-sdk/create-your-first-spatial-app/)、[Spatial SDK 6.3.4](https://developer.picoxr.com/document/spatial-sdk/upgrade-sdk/) 调研。旧款 OS 5 设备不在范围内，见[设备 FAQ](https://developer.picoxr.com/document/discover/faqs-for-project-swan-and-pico-os-6/)。下文英文篇名在 SDK 6.3 的 `documentation` 中可查，类型名对应 `api-reference`。

**建议先验证独立立体窗。** 用户可以把图库收起来，留一个仍在运行的 Luma 窗口看白模。如果希望重开后摆件还在同一张桌上，另做全空间模式。**退出 Luma 后仍由系统常驻展示或响应手势，暂无公开支持依据。** [PICO 设计指南](https://developer.picoxr.com/document/spatial-design/pico-design-guidelines/) 提到天气小组件，Spatial UI 的《Augment》按窗口定位。两者都未说明第三方可将可编辑实体交给系统在进程退出后托管。

## 显示、交互和恢复是三项独立能力

| 用户动作 | 共享空间 · Volumetric 立体窗 | 全空间 · Mixed Stage |
| --- | --- | --- |
| 打开摆件 | 可与图库、其他应用并存。窗口有边界，超出会裁切。可在窗内操作。 | 可透视房间、绕看、放大和操作。Luma 独占空间，其他应用窗口退到后台。 |
| 只收起图库 | 建议图库用 Planar，摆件另开具名立体窗。若摆件窗仍可见、可交互就能继续使用。系统最小化或关闭默认图库窗是否联动，待测。 | 可在 Stage 内隐藏图库界面并保留摆件。若图库另开窗口，需核查关闭时有无同时关闭 Stage。 |
| 切换应用、回 Home | 失焦仍可能可见。摆件窗最小化至 `ON_STOP` 后不可见，暂停交互。关闭会销毁该窗。 | 确认回 Home 后 Stage 不可见并停止逻辑。返回可恢复，关闭 Stage 则回到共享空间。 |
| 退出进程、冷启动、设备重启 | 不依赖后台显示。重开由 Luma 重建摆件和窗内布局，未查到窗口原地复现保证。 | 同样需要重建。回到原处可尝试按 UUID 加载锚点。重启后的命中率和误差待测。 |
| 换房间、再回来 | 可重新打开摆件窗，不能通过房间锚点固定到桌面。 | 新地点找不到原锚时允许另放并保留旧记录。回原处重新定位，不假设自动识别房间。 |

依据为[容器与空间状态](https://developer.picoxr.com/document/spatial-sdk/learn-about-spatial-containers-and-space-states/)、[打开和关闭窗口](https://developer.picoxr.com/document/spatial-sdk/open-or-close-window-containers/)、Spatial container 下的《Manage the lifecycle and state of a WindowContainer》《Manage the lifecycle and state of a Stage》《Open or close a Stage》及下述锚点文档。表中恢复策略为 Luma 建议。[Android 进程生命周期](https://developer.android.com/guide/components/activities/process-lifecycle)明确系统回收可能跳过销毁回调，建议用户确认摆放或编辑时即保存。

## 怎样找回桌上的摆件

1. **选位置。** [平面检测](https://developer.picoxr.com/document/spatial-sdk/plane-detection/)需要全空间和运行时授权 `com.picovr.permission.SPATIAL_DATA`。`PlaneTrackingManager` 可报告桌面、地面或未知平面。建议预览脚底或底座落点，用户确认后再保存。拒绝或识别失败时允许手动摆放。进不了 Stage 时回立体窗。
2. **存位置。** [空间锚点](https://developer.picoxr.com/document/spatial-sdk/spatial-anchor/)仅限全空间。用 `WorldTrackingManager.createAnchor` 成功后保存 UUID。锚在设备本地，仅创建应用能加载。Luma 另存摆件标识、编辑后的姿势、相对锚的位姿和展示比例，原始分析结果保持不变。锚点章节未列独立权限，API 有权限校验失败码，需单测拒权，不能承诺免授权。
3. **找位置。** 每次打开 Stage 都会重新对齐。按 UUID 调用 `loadAnchor`，核对返回的目标锚，按当前变换重建，监听 `UPDATED` 处理重新校准。建议放置后在 3 米内多角度观察，官方给出的检索半径上限是 5 米。未命中时提示回原处或另放，保留旧锚，避免直接套用上次的 Stage 坐标。见《Spatial anchor》Create / Load / Subscribe 及 `com.pico.spatial.sense.world` 的 `WorldAnchor`、`WorldTrackingResult.Error`。

## 怎样抓取和调整

- **整件移动。** 在可交互实体上配置碰撞形状和 `InteractableComponent`。近处用拇指、食指捏取拖动，远处用注视加捏合、手射线或可选手柄射线。双手捏同一目标可平移、旋转、缩放。建议给整件和关节编辑分设模式，避免拉手腕时整个人跟着走。见[空间手势](https://developer.picoxr.com/document/spatial-sdk/spatial-gestures/)及 Spatial Design → Input and interaction → Motion-based interaction / External devices。
- **精确接触。** 近场捏取可能在碰撞边界外触发，戳按适合点选。建议先用放大的关节控制点。若需逐指接触判定，需自行处理碰撞，读取[手部追踪](https://developer.picoxr.com/document/spatial-sdk/hand-tracking/)需全空间及运行时授权 `com.picovr.permission.HAND_TRACKING`。普通手势文档未要求读取手骨架。拒权时保留系统手势和按钮微调。
- **追踪中断。** SDK 提供手势取消回调。原始数据左右手可为空，捏合和瞄准数据还要检查 `isReady`。未见遮挡一定触发哪种回调的保证。建议取消、数据失效或退后台时停止拖动，保留上次确认值，重新捏取后重设起点。见 `com.pico.spatial.ui.foundation.gesture`、`com.pico.spatial.tracking.hand.HandTrackingData` 和《Use DataProvider》。

## 真机核对清单

- [ ] 记录机型、系统和 SDK 版本、进程标识、各容器生命周期和焦点。分别隐藏图库、最小化和关闭图库窗、切换其他应用、回 Home、关闭摆件窗。每步分别记录是否可见、能否点选、能否拖动。
- [ ] 关闭应用、确认进程结束、重启设备分别测试。先在未重开 Luma 时观察并尝试交互，记录是否触发重新启动。冷启动后核对姿势、比例、窗口重复情况与锚点返回值。
- [ ] 在 A 房间标记实物参照点，测试重居中、换朝向启动、去 B 房间再回 A。记录重定位耗时、位置和朝向误差、未命中次数，确认另放不会覆盖 A。
- [ ] 分别拒绝手部和空间数据权限。测试近捏、远射线、双手变换、单手遮挡、双手离开视野、重新捏取和切后台。确认不跳变、不误改姿势，仍可手动重放。
