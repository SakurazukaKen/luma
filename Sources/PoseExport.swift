import AppKit
import UniformTypeIdentifiers
import WebKit

extension WKScriptMessage {
    @MainActor func fromPosePage(_ page: URL) -> Bool {
        guard frameInfo.isMainFrame, let url = frameInfo.request.url, url.isFileURL else { return false }
        return url.standardizedFileURL == page.standardizedFileURL
    }
}

final class PoseExport: NSObject, WKScriptMessageHandlerWithReply {
    typealias Destination = @MainActor (WKWebView, String, @escaping (URL?) -> Void) -> Void
    typealias Authorization = @MainActor (@escaping (Bool) -> Void) -> Void
    private let authorize: Authorization
    private let page: URL
    private let destination: Destination

    init(page: URL, destination: @escaping Destination = PoseExport.choose,
         authorize: @escaping Authorization = { $0(true) }) {
        self.authorize = authorize
        self.page = page
        self.destination = destination
    }

    static func choose(_ view: WKWebView, name: String, done: @escaping (URL?) -> Void) {
        guard let window = view.window else { done(nil); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [name.hasSuffix(".json") ? .json : .png]
        panel.nameFieldStringValue = name
        panel.beginSheetModal(for: window) { response in
            done(response == .OK ? panel.url : nil)
        }
    }

    private func file(_ body: [String:String]) -> (name:String, data:Data)? {
        guard let kind = body["kind"], let text = body["payload"] else { return nil }
        switch kind {
        case "json":
            let data = Data(text.utf8)
            guard data.count < 65536, let json = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
                  json["joints"] is [String:Any] else { return nil }
            return ("Luma-pose.json",data)
        case "png","transparent","views":
            guard text.utf8.count < 24_000_000, let data = Data(base64Encoded:text),
                  data.starts(with:[137,80,78,71,13,10,26,10]) else { return nil }
            return (kind == "png" ? "Luma-pose.png" : "Luma-pose-\(kind).png",data)
        default: return nil
        }
    }

    @MainActor func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let view = message.webView, message.fromPosePage(page),
              let body = message.body as? [String:String], let output = file(body) else {
            replyHandler(nil,"白模数据无效")
            return
        }
        destination(view,output.name) { [authorize] url in
            guard let url else { replyHandler(false,nil); return }
            authorize { allowed in
                guard allowed else { return replyHandler(nil,"授权或画面已变化") }
                do {
                    #if LUMA_PREVIEW
                    try output.data.write(to: url, options: .withoutOverwriting)
                    #else
                    try output.data.write(to: url, options:.atomic)
                    #endif
                    replyHandler(true,nil)
                } catch {
                    replyHandler(nil,"无法写入文件")
                }
            }
        }
    }
}
