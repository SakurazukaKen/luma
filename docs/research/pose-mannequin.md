# 单张 Cos 照片驱动三维人体白模

[#19](https://github.com/SakurazukaKen/luma/issues/19) 建议先做逐人、可旋转的白色实体人体。只在内部使用关键点和骨骼。白模表达姿势，固定体型，不还原真人身材、服装或绝对距离。以下为选型建议，尚未实机测试。

## 本地路线与许可

- 首选 [MediaPipe Pose Landmarker Python](https://github.com/google-ai-edge/mediapipe/blob/master/mediapipe/tasks/python/vision/pose_landmarker.py) 的单图模式。设置 num_poses 上限，逐人取得图像和世界坐标。按[官方环境说明](https://ai.google.dev/edge/mediapipe/solutions/setup_python)，Windows x64 与 Apple Silicon 都可先跑 CPU。Windows 4080 SUPER 批量任务另测 WebGPU/D3D12，Mac M5 Pro 离线增量另测 Metal。平台支持不能保证指定版本的姿态任务有加速，失败回退 CPU。
- 备选 [Web JS](https://ai.google.dev/edge/mediapipe/solutions/vision/pose_landmarker/web_js) 在浏览器单图推理。需把 WASM、脚本和模型交给每个客户端，并把同步调用移到 Worker。首期 Web 读取 NAS 保存的结果，避免移动端重复分析。
- Python 接口源码为 Apache 2.0。[模型包](https://ai.google.dev/edge/mediapipe/solutions/vision/pose_landmarker)须逐版本核实权重使用和再分发条款。未确认前不随应用分发，只从用户有权使用的本地文件导入。锁定运行库、权重版本和校验值，离线安装包备齐依赖，运行时禁用远程下载。
- 自制一份固定比例、中性体型的低面数蒙皮人体，含头、躯干、手脚与完整四肢，导出 GLB。[SMPL](https://smpl.is.tue.mpg.de/modellicense.html) 有用途限制，另需拟合参数，首期不用。[Three.js](https://github.com/mrdoob/three.js/blob/dev/LICENSE) 保留 MIT 声明，用 [SkinnedMesh](https://threejs.org/docs/pages/SkinnedMesh.html) 驱动网格。Web 自托管资源，Mac 在 [WKWebView](https://developer.apple.com/documentation/webkit/wkwebview) 加载同一套本地查看器，免维护两套关节变换。

## 从照片到白模

1. 统一照片方向，按画面版本保存逐人框、二维点、三维点、可见度和模型版本。用框和已有逐人区域匹配，有冲突时让用户点选，禁止按输出顺序绑定身份。多人分开查看，不推断彼此前后距离。
2. 以髋中心为原点，用双肩、双髋和躯干建立朝向，按父子关节方向求局部旋转，固定骨长并限制关节角。用肘膝弯曲平面约束扭转，接近伸直时保留默认扭转。投影回原图核查可见点偏差。
3. 单图投影相近的姿势仍可能前后相反。交叉肢体、宽袖和道具遮挡时标记深度不确定，裁切或低可信肢段隐藏并注明缺失。躯干无法定位或人物混合时显示“无法可靠估计”，不展示骨架，未知部位不参与偏好统计。

## 建议验收

用自有照片各选 10 张清晰全身、背侧身、遮挡、裁切和多人样本。两台机器分别断外网推理，记录每组逐人漏检、左右错误、深度误判、弃权率和每张耗时中位数及 P95。人工核对清晰全身至少 9 张主要肢体方向正确，困难样本不得把缺失部位标为已确认。Mac 断开 NAS 后可分析本机新图，Web 仅连局域网即可查看已分析照片。相同结果在两端可选人、旋转、缩放和复位，左右一致，全程无外部请求。门槛待实测校准。
