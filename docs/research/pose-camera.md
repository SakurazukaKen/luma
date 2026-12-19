# 机位与人物姿态的可测范围

对应 [#5](https://github.com/SakurazukaKen/luma/issues/5)。建议先按照片信息和画面内人物分布研究评分偏好，几何推断单独试验。下表是设计建议，尚无本库实测。

| 指标 | 提取和使用边界 |
|---|---|
| 焦距 | 分列记录镜头毫米数与 35 mm 等效值，按[术语表](../../GLOSSARY.md)优先 RAW，缺失才取 JPG，保留来源和冲突。零值视为未知。两者均不能说明后期裁切后的视场。[EXIF 字段](https://exiftool.org/TagNames/EXIF.html) |
| 构图与景别 | 在按方向显示的 JPG 上，逐人计算检测框中心 (x/W, y/H)、框高/H、到四边的相对距离及多人框并集面积占比。给定框后可精确计算，框本身有误差。全身、半身、特写结合可见关节和触边情况估计，遮挡可能被误判为裁切。记录文件和裁切版本，避免套用到不同构图的 RAW。[检测输出](https://docs.pytorch.org/vision/main/models/generated/torchvision.models.detection.keypointrcnn_resnet50_fpn.html) |
| 姿势与朝向 | 用肩肘腕、髋膝踝算二维夹角，按躯干长度归一化。举手、坐立按人估计。鼻耳位置辅助判断头部左右，肩髋辅助判断躯干正侧背。分开标注，透视缩短、背身或关键点不足时允许未知。多人保留各自结果，无法关联目标人物时不归因。[Vision 多人姿态及局限](https://developer.apple.com/videos/play/wwdc2020/10653/) |
| 相机角度 | [GeoCalib](https://github.com/cvg/GeoCalib) 估计相对重力的横滚、俯仰及视场，保留不确定度。像素焦距不填入镜头毫米数字段。纯背景、浅景深和偏心裁切单独验证。重力方向不能确定水平航向，光轴上仰也不能证明相机低于人物。无尺度或额外参照时不报告实际机高、物距或绕人物的精确角度。 |

## 离线候选

- M5 Pro 优先试 [Apple Vision 二维多人姿态](https://developer.apple.com/videos/play/wwdc2020/10653/)，随系统调用，按 [Apple SDK 协议](https://developer.apple.com/support/terms/) 核对发布条件。倒立、弯腰单测。由关节包围框计算的占比应与检测框占比分列。
- NAS 的 i5 CPU 可先跑小批 [TorchVision Keypoint R-CNN COCO_V1](https://docs.pytorch.org/vision/main/models/generated/torchvision.models.detection.keypointrcnn_resnet50_fpn.html)，有 NVIDIA 时再测 CUDA。[代码 BSD-3-Clause，预训练权重需单独核查](https://github.com/pytorch/vision#pre-trained-model-license)。[GeoCalib](https://github.com/cvg/GeoCalib#license) 示例支持 CPU 和 CUDA，代码 Apache-2.0，两套官方权重 CC BY 4.0，保留署名。Mac 可测 CPU，暂不承诺 MPS 加速。
- 预置模型后断网测试，NAS 调度，索引保留模型版本、逐人置信度及缺失原因。GPU 离线时继续查询已有结果。

## 验证方案

建议先抽 300 个照片组，覆盖单人、多人、遮挡、不同景别和裁切。连拍按场次隔离调参与验收集。双人独立标框、可见关节及类别，分歧复核。另拍已知镜头、标定视场和倾角仪读数的对照组。

1. 核对焦距字段一致率、缺失率及 RAW/JPG 冲突率。几何量按角度绝对误差中位数、P90 和拒答率报告。
2. 按框交并比一对一匹配，统计漏人、误检、错配、中心和框高误差。报告可见关节在人工框高 5% 内的比例，朝向、景别和姿势按类报告精确率、召回率及未知率。
3. 固定输入尺寸，按设备测热启动后每千张耗时、峰值内存和索引增量。按拍摄场次和人物分层复查评分趋势，比较纳入和剔除低置信度结果时的差异。上线阈值待实测确定。
