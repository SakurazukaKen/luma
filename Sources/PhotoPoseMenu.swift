#if !LUMA2
import AppKit

// Keep this action separate from Main.act, which closes the current workspace.
final class PhotoPoseMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu(title: "白模识别方式")
    private let system = NSMenuItem(title: "系统识别", action: nil, keyEquivalent: "")
    private let guided = NSMenuItem(title: "三维姿态（实验，优先 SAM 原生网格）", action: nil, keyEquivalent: "")
    private let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let busy: () -> Bool
    private let notice: (String) -> Void

    init(busy: @escaping () -> Bool, notice: @escaping (String) -> Void) {
        self.busy = busy
        self.notice = notice
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        for item in [system, guided] {
            item.target = self
            item.action = #selector(choose(_:))
            menu.addItem(item)
        }
        status.isEnabled = false
        menu.addItem(status)
    }

    // These options have no shortcuts. Skip file checks while browsing with the keyboard.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent,
                              target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool { false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let running = busy()
        let forced = RTMPose.processRuntime
        let useGuidance = forced?.guided ?? RTMPose.useLocalGuidance
        system.state = !useGuidance && forced == nil ? .on : .off
        guided.state = useGuidance ? .on : .off
        system.isEnabled = !running && forced == nil
        guided.isEnabled = system.isEnabled && RTMPose.localFilesPresent
        if let forced {
            status.title = forced.guided ? "启动配置已指定三维姿态" : "启动配置已指定二维姿态（RTMPose）"
        } else if running {
            status.title = "正在识别，停止或完成后可切换"
        } else if !guided.isEnabled {
            status.title = "三维姿态 v4 模型或运行环境未安装完整"
        } else if !RTMPose.localSurfaceFilesPresent {
            status.title = RTMPose.requiresLocalSurface
                ? "MHR 未安装完整，手动选择三维姿态可用普通白模"
                : "MHR 未安装完整，三维姿态仅可用普通白模"
        } else {
            status.title = useGuidance ? "单人自动预览原生网格，多人请选人" : "选择三维姿态可优先预览原生网格"
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        menuNeedsUpdate(menu)
        guard sender.isEnabled else { return notice(status.title) }
        RTMPose.useLocalGuidance = sender === guided
        notice(sender === guided ? "下次转白模将使用三维姿态（实验）" : "下次转白模将使用系统识别")
    }
}
#endif
