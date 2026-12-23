import AppKit
import WebKit

// A fresh WebKit session per probe, without a window, shared data store or installed CA.
@main @MainActor final class OutageBrowser: NSObject, WKNavigationDelegate {
    let port: UInt16
    let root: SecCertificate
    var failure: Error?
    var loaded = false

    init(port: UInt16, root: SecCertificate) {
        self.port = port
        self.root = root
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1", space.port == Int(port),
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [root] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil)
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { failure = error }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }

    func visit() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
        view.navigationDelegate = self
        view.load(URLRequest(url: URL(string: "https://127.0.0.1:\(port)/")!))
        var submitted = false
        for _ in 0..<150 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if let failure {
                guard !submitted, (failure as? URLError)?.code == .cannotConnectToHost else { throw failure }
                print("refused")
                return
            }
            guard loaded else { continue }
            if !submitted {
                loaded = false
                submitted = true
                _ = try await view.evaluateJavaScript("""
                    document.querySelector('input[type=password]').value = 'password-for-test';
                    document.querySelector('form[action="/login"]').requestSubmit()
                    """)
                continue
            }
            let labels = try await view.evaluateJavaScript("""
                [...document.querySelectorAll('#frames button span')].map(label => label.textContent)
                """)
            if let names = labels as? [String], !names.isEmpty {
                for name in names { print(name) }
                return
            }
        }
        throw URLError(.timedOut)
    }

    static func main() async {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["HOME"], home.hasPrefix("/var/folders/"), home.contains("/luma48-test."),
              env["CFFIXED_USER_HOME"] == home, env["PGHOST"] == home,
              let port = UInt16(env["WEB_PORT"] ?? ""),
              let root = SecCertificateCreateWithData(nil, FileHandle.standardInput.readDataToEndOfFile() as CFData)
        else { exit(2) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let browser = OutageBrowser(port: port, root: root)
        do { try await browser.visit() }
        catch {
            FileHandle.standardError.write(Data("WebKit: \(error)\n".utf8))
            exit(1)
        }
    }
}
