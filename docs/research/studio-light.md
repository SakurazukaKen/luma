# 一张实拍人像能为重新布光提供哪些可靠线索？

[一张实拍人像能为重新布光提供哪些可靠线索？](https://github.com/SakurazukaKen/luma/issues/230)

研究范围限定 Mac 上的单人静帧，输入为一张普通照片、估计的人体网格与相机。目标是在模拟摄影棚里给三维人体白模布光，供用户修正或重新布灯。

**最有用的起点是画面中哪一侧更亮、阴影朝哪边落、暗部还剩多少层次。** 当几处同材质区域和可解释的投影相互印证时，可拟合主光大致方向与相对补光。软硬需要额外的投影边缘证据。即使几何已知，均匀凸漫反射表面也会丢掉一部分入射光的方向信息，无法保证还原实际灯数、灯位或功率。[Ramamoorthi 与 Hanrahan 的逆光照分析](https://www.graphics.stanford.edu/papers/invlamb/) [Sato 等的阴影实验，§1–3](https://research.nii.ac.jp/~imarik/resources/papers/CVPR99-IlluminationFromShadow.pdf)

一个直接的反例见下文合成实验。左右各偏 30° 的两盏灯，在可见球面上可以用一盏正面灯拟合到 0.0024 的亮度均方根误差，现场却没有正面灯。

## 从画面读到什么

下表右侧是将论文条件用于本题时的推断。像素和边缘可直接观测，表面法线、材质分区、遮挡关系和光源都要估计。

| 可见线索 | 可以尝试的估计 | 证据不足或容易误判的情况 |
| --- | --- | --- |
| 同一块哑光表面随朝向变化的亮暗，鼻影、下巴在颈部的投影 | 用相机坐标下不同朝向的法线拟合来光方向，再检查候选方向能否投出相似的影子。记录从人物指向光源的方向，避免与光线传播方向相反。 | 正面可见的法线范围窄、头部转角不准、发型遮脸或衣褶缺失时，多个方向都可能成立。影子在画面里的连线还缺少深度。[Sato 等，式 2–4](https://research.nii.ac.jp/~imarik/resources/papers/CVPR99-IlluminationFromShadow.pdf) [Hou 等，§3.4](https://openaccess.thecvf.com/content/CVPR2021/papers/Hou_Towards_High_Fidelity_Face_Relighting_With_Realistic_Shadows_CVPR_2021_paper.pdf) |
| 同一投影从亮到暗的过渡宽度 | 已知遮挡物与受影面间距，且边缘清楚时，比较较硬、较软几种候选。平行平面近似下，半影宽度约为两面间距乘以灯宽再除以灯至遮挡物的距离。 | 大灯放远、小灯放近可有相同半影。接触阴影很窄也可能来自大灯。失焦、发丝、接收面倾斜都会干扰测量。缺少投影就保留软硬未知。[Fernando，半影推导第 2–3 页](https://developer.download.nvidia.com/shaderlibrary/docs/shadow_PCSS.pdf) |
| 同材质、朝向接近的受光区与阴影区亮度 | 在线性响应、主光完全被挡、其余照明近似相同的条件下，暗区与亮区之比可估计该处剩余照明占比。 | 补灯、天空、墙面反射都可能照亮暗部。阴影均值依赖反射率，不能直接换算为环境照度或灯的功率比。Hou 等在训练图上用已知光向构造阴影遮罩，本题还须验证光向。[Hou 等，§3.4–3.5](https://openaccess.thecvf.com/content/CVPR2021/papers/Hou_Towards_High_Fidelity_Face_Relighting_With_Realistic_Shadows_CVPR_2021_paper.pdf) |
| 多组投影、不同方向的轮廓亮边、明亮背景 | 几何能解释两组不同方向的投影时，可比较双灯与单灯拟合。逆光下若只有发梢亮、脸部很暗，至多提出后侧来光候选。 | 背景可能单独受光或经过合成。过曝背景与暗部噪声都不能给出可靠光比。缺少阴影也可能是多灯互补或阴影落在画外。[LeGendre 等的人像实验](https://augmentedperception.github.io/facelight/) [Nestmeyer 等，§6.3、§7](https://openaccess.thecvf.com/content_CVPR_2020/papers/Nestmeyer_Learning_Physics-Guided_Face_Relighting_Under_Directional_Light_CVPR_2020_paper.pdf) |
| 同一材质两侧的色偏，反光衣物上的亮斑 | 多处同方向的相对冷暖差可作试灯提示。已知反射特性、视线和法线时，高光另有方向信息。 | 白平衡、调色、妆容、染色织物与彩光相互混淆。亮片、缎面或金属的亮斑随视角和材质变化，不能当作正对主光的漫反射面。单通道过曝时放弃该处的颜色估计。[Afifi 与 Brown，§1](https://openaccess.thecvf.com/content_CVPR_2020/papers/Afifi_Deep_White-Balance_Editing_CVPR_2020_paper.pdf) [Ramamoorthi 与 Hanrahan 的反射分析](https://graphics.stanford.edu/papers/convtheory/) |

## 怎样在 Mac 上拟合并允许修正

1. **对齐同一画面版本。** 按估计相机将白模投回所选拍摄主体。优先取轮廓内、法线方向有差异、近似同材质的区域。单独保留可解释的投影作检查，削弱高光、纯黑、过曝、背景与错位衣发的影响。网格只给出近似法线和可见性。[Hou 等，§3.4](https://openaccess.thecvf.com/content/CVPR2021/papers/Hou_Towards_High_Fidelity_Face_Relighting_With_Realistic_Shadows_CVPR_2021_paper.pdf)
2. **比较同材质内部的明暗，避免逐像素追平白模和原片。** 简化到单通道，可写成 `Y ≈ g × ρ × (A + K × V × max(0, n·l))`。其中 g 是曝光等造成的增益，ρ 是局部漫反射率，A 是均匀补光近似，K 是主光强度，V 是对主光的可见性，n 和 l 分别是单位法线与来光方向。即使几何完全正确，反射率减半、照明加倍也能给出相同亮度。白模与皮肤、深色衣物的反射率不同，换造型还会改变投影。按色彩描述解码到线性工作空间也不会自动撤销相机的局部调色与高光裁剪。只有近似线性、未剪裁、材质和几何可比时才比较数值比例，其余情况只比较亮暗次序与影子位置。[Sato 等，§2](https://research.nii.ac.jp/~imarik/resources/papers/CVPR99-IlluminationFromShadow.pdf) [Afifi 与 Brown](https://openaccess.thecvf.com/content_CVPR_2020/papers/Afifi_Deep_White-Balance_Editing_CVPR_2020_paper.pdf)
3. **先求一个简单解。** 可枚举少量方向，对单一材质区求非负的常数项和方向项，再用其他区域验证。按区域分别消去尺度，避免把深色衣物解释成暗部。对少数入选方向再计算网格遮挡和面光源采样。多换几组区域、略改相机与姿势重算，若方向大幅漂移、主光项接近零或多个解同样好，就将相关参数标为未知。可保留原估计与手动布光两份状态，让用户改方向、补光、软硬或重新布灯。这里是待验证的工程方案。Apple 的 [Accelerate](https://developer.apple.com/accelerate/) 提供线性最小二乘，非负约束需另行处理。[Metal 官方示例](https://developer.apple.com/documentation/metal/rendering-a-scene-with-deferred-lighting-in-swift) 演示从光源视角生成阴影图。尚未测量 Mac 上的耗时、内存或真实人像精度。
4. **复杂光照可另作比较。** 0 至 2 阶共九个球谐系数，适合近似远处光照下平滑的漫反射明暗，无法直接指定每盏灯或表示锐利投影。学习模型还可根据人像和背景推测环境贴图。LeGendre 等用 70 位受试者的受控采集和大量环境光训练，细节含有学习推断。项目页的手机演示不能证明相同模型已可在 Mac 上部署，也不能证明推测的灯具真实存在。[球谐近似原文](https://graphics.stanford.edu/papers/envmap/) [LeGendre 等项目与对照](https://augmentedperception.github.io/facelight/)

## 已做的合成对照

以下为本次按上述简化模型计算的数值实验。只检验明暗拟合的歧义，不含人像、投射阴影或噪声。

取整数 i、j 满足 `i² + j² ≤ 81`，得到 253 个单位球面法线 `n = (x, y, √(1−x²−y²))`，其中 `x=i/10, y=j/10`。坐标正向依次为画面右、上、朝向相机。方位角 a、仰角 e 对应 `l = (sin(a)cos(e), sin(e), cos(a)cos(e))`。令 `D(a,e) = max(0,n·l)`，基准亮度 `Y = 0.15 + 0.75 D(45°,30°)`。以 5° 步长遍历方位角 [−180°,180°) 和仰角 [−90°,90°]，对每个方向最小二乘拟合 `A + K D(a,e)`，约束 A、K 非负，取全部样本均方根误差最小者。

| 合成输入 | 拟合方位角、仰角 | A、K | 亮度均方根误差 |
| --- | --- | --- | --- |
| 基准单灯 | 45°、30° | 0.150、0.750 | < 0.0001 |
| 仅把 x > 0 的亮度乘 0.35，模拟材质变化 | −5°、35° | 0.059、0.405 | 0.1130 |
| 仅把 Y 改为 Y 的 1/2.2 次方，模拟忽略非线性编码 | 40°、30° | 0.433、0.543 | 0.0182 |
| 双灯，亮度为 0.15 + 0.375 × [D(−30°,0°) + D(30°,0°)] | 0°、0° | 0.153、0.646 | 0.0024 |
| 恒定亮度 0.30 | 任意方向均可 | 0.300、0 | 0 |

材质变化把拟合方向推到了另一侧。非线性编码使补光估计接近原来的三倍。双灯例子中只要两盏灯都照到某处，左右分量就会相消，正面单灯足以解释该处亮度。因此低误差只能说明当前可见面上的明暗接近。

## 后续怎样验证单人静帧

- **建立已知灯光的对照。** 用独立的渲染器固定相机与姿势，保存线性图、显示图、各灯单独贡献与阴影遮罩。逐次改变侧光、逆光、光源尺寸和距离、补光比例、双色双灯、均匀无影环境、反光衣物、刘海遮挡、亮背景与曝光裁剪。保留灯宽与距离同比变化的成对样本。[Blender 灯光手册](https://docs.blender.org/manual/en/latest/render/lights/light_object.html) [半影近似](https://developer.download.nvidia.com/shaderlibrary/docs/shadow_PCSS.pdf)
- **分开评估方向和观感。** 先传入真实网格和相机，再换近似白模并扰动姿势与取景。已知单主光时记录方向夹角、同材质亮暗比误差、投影边缘偏移和半影宽度误差。多灯或无主光时单列误报与放弃估计的比例。将估计光与真实光分别打在同一白模和未参与拟合的灰球上，比较归一化亮度与阴影，再换姿势复查。这样可发现只对当前画面成立的解。[LeGendre 等的换主体和材质球对照](https://augmentedperception.github.io/facelight/) [Sato 等的再渲染验证](https://research.nii.ac.jp/~imarik/resources/papers/CVPR99-IlluminationFromShadow.pdf)

上述人像验证尚未执行。球面实验的误差不能当作真实照片的精度或验收阈值。
