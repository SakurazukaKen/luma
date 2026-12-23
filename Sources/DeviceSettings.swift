import SwiftUI

struct DeviceSettings: View {
    let database: URL
    #if LUMA_PREVIEW
    @State private var host = MacDevice.previewHost
    #else
    @State private var host = ""
    #endif
    @State private var port = "7443"
    @State private var code = ""
    @State private var name = ProcessInfo.processInfo.hostName
    @State private var saved: MacDevice?
    @State private var message = ""
    @State private var busy = false
    #if LUMA2
    @State private var showWorker = false
    #endif

    private func reload(forget: Bool = false) {
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { () throws -> MacDevice? in
                if forget { try MacDevice.forget() }
                return try MacDevice.saved()
            }
            RunLoop.main.perform(inModes: [.modalPanel, .default]) {
                switch result {
                case .success(let current):
                    saved = current
                    if forget { message = "已移除本机凭据，请在服务端撤销原设备。" }
                case .failure(let error): message = error.localizedDescription
                }
                busy = false
            }
        }
    }

    private func connect() {
        let existing = saved
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = UInt16(port) ?? 0
        let invitation = code
        let label = name
        busy = true
        message = "正在验证服务身份…"
        code = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let result: String
            do {
                if let existing {
                    let status = try existing.call("status")
                    result = "验证通过，设备 ID 为 " + (status["id"] as? String ?? "")
                } else {
                    try SharedLibrary(database).prepare()
                    let device = try MacDevice.pair(host: address, port: number, code: invitation, name: label)
                    try device.save()
                    #if LUMA2
                    result = "已配对。打开「图库 → 同步本机评分…」同步星级。「同步本机 AI 结果…」和「共享图库…」可单独设置。"
                    #else
                    result = "已配对，凭据已存入本机钥匙串。请使用「图库 → 共享图库」同步。"
                    #endif
                }
            } catch {
                result = error.localizedDescription
            }
            RunLoop.main.perform(inModes: [.modalPanel, .default]) {
                message = result
                busy = false
                reload()
            }
        }
    }

    var body: some View {
        #if LUMA2
        VStack(spacing: 10) {
            Picker("设备用途", selection: $showWorker) {
                Text("共享图库").tag(false)
                Text("空闲计算节点").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                ZStack(alignment: .topLeading) {
                    library.modifier(SettingsPage(selected: !showWorker))
                    MacWorkerSettings().modifier(SettingsPage(selected: showWorker))
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(12)
        #else
        library.padding()
        #endif
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Luma 设备直连（可选）").bold()
            if let saved {
                Text("\(saved.name) · \(saved.host):\(String(saved.port))")
                HStack {
                    Button("检查授权") { connect() }
                    Button("忘记本机凭据") { reload(forget: true) }
                }
            } else {
                #if LUMA_PREVIEW
                Text("试用服务  " + host + ":" + port)
                #else
                HStack {
                    TextField("服务器 IP 或主机名", text: $host)
                    TextField("端口", text: $port).frame(width: 75)
                }
                #endif
                TextField("设备名称", text: $name)
                SecureField("来自可信管理员的一次性 Mac 配对码", text: $code)
                #if LUMA2
                Text("首次连接前将自动备份本机评分库。图库配对仅保存在本机当前用户的独立目录中。").font(.caption)
                #else
                Text("首次连接前将自动备份本机评分库。").font(.caption)
                #endif
                Button("立即配对") { connect() }
                    .disabled(host.isEmpty || (UInt16(port) ?? 0) == 0 || code.isEmpty || name.isEmpty)
            }
            Text(message).textSelection(.enabled).font(.callout)
            Spacer()
            Text("设备操作立即生效，独立于图库设置。撤销授权请在 NAS 管理终端执行。")
                .font(.caption).foregroundStyle(.secondary)
        }.disabled(busy).onAppear { reload() }
    }
}

#if LUMA_PREVIEW
extension Browser {
    func pairPreview() {
        guard root == LibrarySettings.demo, db.directory.path == support.path else {
            toast("请先返回内置示例，再配对设备")
            return
        }
        guard sharedSync == nil, scanning == nil else { toast("请等待当前任务结束"); return }
        let invitation: PreviewInvitation
        do {
            let directory = Bundle.main.bundleURL.deletingLastPathComponent()
            guard try MacDevice.saved() == nil, let file = try PreviewInvitation.read(in: directory) else {
                settings(tab: 4)
                return
            }
            invitation = file
        } catch {
            alert("无法读取试用邀请", "请确认交接目录和文件的权限及指纹，或在设置的「设备」页手动配对。")
            return
        }
        let flag = StopFlag()
        sharedSync = flag
        job = "正在验证试用服务身份…"
        needsDisplay = true
        let database = db.url
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try SharedLibrary(database).prepare()
                let device = try MacDevice.pair(host: MacDevice.previewHost, port: 7443,
                                                code: invitation.code, name: applicationName)
                try device.save()
                return (try? invitation.consume()) != nil
            }
            DispatchQueue.main.async { [self] in
                guard sharedSync === flag else { return }
                sharedSync = nil
                job = ""
                switch result {
                case .success(true): toast("已配对 · 点「共享图库」同步示例")
                case .success(false): alert("已配对", "邀请文件移除失败。请移除一次性邀请后，点「共享图库」同步示例。")
                case .failure(let error): alert("试用服务配对失败", error.localizedDescription)
                }
                needsDisplay = true
            }
        }
    }
}
#endif
