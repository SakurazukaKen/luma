import AppKit

#if !LUMA_TESTING
#error("Use check_choice.sh for isolated preferences and a disposable home")
#endif

@main struct PhotoPoseChoiceTest {
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        // Foundation may return /tmp for a home rooted at /private/tmp.
        guard let path = env["CFFIXED_USER_HOME"], env["HOME"] == path,
              path.hasPrefix("/private/tmp/luma-pose-choice."),
              [support.path, "/private" + support.path].contains(path + "/Library/Application Support/" + applicationFolder),
              CommandLine.arguments.count == 2 else { exit(2) }
        func expect(_ ok: Bool, _ message: String) {
            if !ok { print("FAIL · " + message); exit(1) }
        }
        let access = AnalysisAccess(folders: [])
        func expectMissing(_ resource: String) {
            do {
                _ = try RTMPose.samRuntime(access: access)
                expect(false, "缺少 " + resource + " 时转换必须报错")
            } catch {
                let message = error.localizedDescription
                expect(message.contains("失败") && message.contains(resource) && message.contains("未安装完整") &&
                       !message.contains("系统识别"), "只提示失败和缺失的 " + resource + " 资源")
            }
        }
        let test = CommandLine.arguments[1]
        if test == "invalid" {
            do {
                _ = try RTMPose.samRuntime(access: access)
                expect(false, "无效 v4 路径不能回退到 v3")
            } catch { expect(error.localizedDescription.contains("绝对路径"), "保留路径校验") }
            print("PASS · 无效启动配置被拒绝")
            return
        }
        let local = support.deletingLastPathComponent().appendingPathComponent("LumaModels/pose-v4/mac")
        if test == "v3" {
            let selected = try RTMPose.samRuntime(access: access)
            expect(selected.path == local.path, "旧的二维启动配置不能绕开本机 SAM")
            print("PASS · 旧启动配置仍使用本机 v4 与 MHR")
            return
        }
        let root = test == "v4" ? dir(path).deletingLastPathComponent().appendingPathComponent("v4") : local
        let marker = root.appendingPathComponent("enabled-v4")
        expectMissing("v4")
        expect(!fm.fileExists(atPath: root.path), "选择运行时不创建模型目录")
        try fm.createDirectory(at: root.appendingPathComponent(".venv/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("model"), withIntermediateDirectories: true)
        // Inert placeholders exercise only file metadata. No interpreter or weights are installed.
        for name in [".venv/bin/python", "model/yolox.onnx", "model/rtmpose-m.onnx",
                     "model/sam-3d-body-vith-body.onnx", "model/LICENSE-SAM.txt"] {
            try Data([0]).write(to: root.appendingPathComponent(name))
        }
        let license = root.appendingPathComponent("model/LICENSE-SAM.txt")
        if test == "local" {
            let modelTree = root.deletingLastPathComponent().deletingLastPathComponent()
            let moved = modelTree.deletingLastPathComponent().appendingPathComponent("OtherModels")
            try fm.moveItem(at: modelTree, to: moved)
            try fm.createSymbolicLink(at: modelTree, withDestinationURL: moved)
            expectMissing("v4")
            try fm.removeItem(at: modelTree)
            try fm.moveItem(at: moved, to: modelTree)
        }
        try fm.createSymbolicLink(at: marker, withDestinationURL: license)
        expectMissing("MHR")
        try fm.removeItem(at: marker)
        let mhr = root.appendingPathComponent("model/mhr")
        try fm.createDirectory(at: mhr, withIntermediateDirectories: false)
        for name in ["rig.npz", "lod1.npz", "LICENSE.txt"] {
            try Data([1]).write(to: mhr.appendingPathComponent(name))
        }
        let selected = try RTMPose.samRuntime(access: access)
        expect(selected.path == root.path, "完整安装时使用指定目录的 SAM")
        expect(prefs.object(forKey: "photoPoseUseSAM3D") == nil && !fm.fileExists(atPath: marker.path),
               "自动选择不写入偏好或创建启用标记")
        prefs.set(false, forKey: "photoPoseUseSAM3D")
        expect(try RTMPose.samRuntime(access: access).path == root.path && prefs.object(forKey: "photoPoseUseSAM3D") as? Bool == false,
               "旧系统识别偏好不能改变 SAM 转换或被覆盖")
        let rig = mhr.appendingPathComponent("rig.npz")
        try fm.removeItem(at: license)
        try fm.createSymbolicLink(at: license, withDestinationURL: rig)
        expectMissing("v4")
        try fm.removeItem(at: license)
        try Data([0]).write(to: license)
        try fm.removeItem(at: rig)
        try fm.createSymbolicLink(at: rig, withDestinationURL: license)
        expectMissing("MHR")
        try Data().write(to: marker)
        prefs.set(true, forKey: "photoPoseUseSAM3D")
        expectMissing("MHR")
        expect(fm.fileExists(atPath: marker.path) && prefs.bool(forKey: "photoPoseUseSAM3D"),
               "旧标记和三维姿态偏好不能绕过 MHR 检查，失败也不改用户设置")
        try fm.removeItem(at: rig)
        try Data([1]).write(to: rig)
        print("PASS · SAM 运行时忽略旧偏好和启用标记，拒绝缺失或链接的模型资源", test)
    }
}
