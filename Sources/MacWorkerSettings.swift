#if LUMA2
import SwiftUI

struct MacWorkerSettings: View {
    @ObservedObject var worker = MacWorkerController.shared
    @State private var host = ""
    @State private var port = "7443"
    @State private var code = ""
    @State private var name = ProcessInfo.processInfo.hostName + " · 计算"

    private var address: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var label: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let state = worker.status
        VStack(alignment: .leading, spacing: 9) {
            if let node = state.node {
                Text(node).font(.headline).lineLimit(1).truncationMode(.middle)
                HStack {
                    if state.running {
                        Button("暂停接单") { worker.pause() }
                    } else {
                        Button("开启空闲接单") { worker.enable() }
                    }
                    Button("忘记节点凭据") { worker.pause(forget: true) }
                    Spacer()
                    if state.completed > 0 { Text("本次已完成 \(state.completed) 项").font(.caption) }
                }
                if !state.models.isEmpty { Text(state.models).font(.callout) }
                if !state.warning.isEmpty { Text(state.warning).foregroundStyle(.orange).font(.caption) }
            } else if !state.loading {
                HStack {
                    TextField("NAS 设备服务地址", text: $host)
                    TextField("端口", text: $port).frame(width: 75)
                }
                TextField("计算节点名称", text: $name)
                SecureField("管理员提供的一次性计算节点配对码", text: $code)
                Button("配对并开启空闲接单") {
                    worker.pair(host: address, port: UInt16(port) ?? 0, code: code, name: label)
                    code = ""
                }.disabled(address.isEmpty || (UInt16(port) ?? 0) == 0 || label.isEmpty || code.isEmpty)
            }
            Text(state.loading ? "正在处理…" : state.message).font(.callout).textSelection(.enabled)
            Spacer(minLength: 0)
            Text("接收 NAS 已授权的 JPG、PNG 原片及元数据。SAM、Gemma 和人脸任务也支持单页 TIFF。结果传回 NAS，不保存原片，人脸仅生成候选。用电池时暂停。选片时让出自动任务，同一图库停止选片满 2 分钟后恢复自动派单。仅使用本机已安装的模型。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("节点配对只保存在本机当前用户的独立目录中，与图库和命令行节点分开。不要与命令行节点同时运行。")
                .font(.caption).foregroundStyle(.secondary)
        }.disabled(state.loading).onAppear { worker.inspect() }
    }
}
#endif
