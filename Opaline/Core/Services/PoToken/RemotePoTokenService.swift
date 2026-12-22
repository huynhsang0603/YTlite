import Foundation
import UIKit
import WebKit

protocol PoTokenProvider: AnyObject {
    func fetchSessionToken(
        identifier: String,
        client: String,
        completion: @escaping (Result<String, Error>) -> Void
    )
    func invalidateToken(identifier: String)
}

final class RemotePoTokenService: NSObject, PoTokenProvider, WKNavigationDelegate {
    enum ProviderError: Error {
        case notReady
        case badResponse
    }

    static let shared = RemotePoTokenService()

    private let reqKey = "O43z0dpjhgX20SCx4KAo"
    private let apiKey = "AIzaSyDyT5W0Jh49F30Pqqtyfdf7pDLFKLJoAnw"
    private let solverURL = "https://raw.githubusercontent.com/huynhsang0603/YTlite/refs/heads/main/solver/challenge_solver.html"

    private var webView: WKWebView?
    private var isBooting = false
    private var isReady = false
    private var renewAt: Date?
    private var waiters: [(String, (Result<String, Error>) -> Void)] = []
    private var cache: [String: (token: String, date: Date)] = [:]
    private let lock = NSLock()

    func fetchSessionToken(
        identifier: String,
        client: String,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let binding = resolveBinding(fallback: identifier)
        let key = "\(client)|\(binding)"
        if let hit = getCached(key) {
            AppLog.poToken("on-device cache hit for \(key)")
            completion(.success(hit))
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.enqueueMint(binding: binding, key: key, completion: completion)
        }
    }

    func invalidateToken(identifier: String) {
        lock.lock()
        cache = cache.filter { !$0.key.hasSuffix("|\(identifier)") }
        lock.unlock()
    }

    private func resolveBinding(fallback: String) -> String {
        if let channelId = UserDefaults.standard.string(forKey: "ownChannelId"), !channelId.isEmpty {
            return channelId
        }
        return fallback
    }

    private func getCached(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let item = cache[key], Date().timeIntervalSince(item.date) < 1800 else { return nil }
        return item.token
    }

    private func storeCached(_ token: String, for key: String) {
        lock.lock()
        cache[key] = (token, Date())
        lock.unlock()
    }

    private func enqueueMint(binding: String, key: String, completion: @escaping (Result<String, Error>) -> Void) {
        if isReady, let exp = renewAt, exp > Date() {
            mintNow(binding: binding, key: key, completion: completion)
            return
        }
        waiters.append((binding, { [weak self] res in
            if case .success(let tok) = res { self?.storeCached(tok, for: key) }
            completion(res)
        }))
        if !isBooting {
            bootWebView()
        }
    }

    private func bootWebView() {
        isBooting = true
        isReady = false
        loadSolverHTML { [weak self] html in
            DispatchQueue.main.async {
                guard let self, let html else {
                    self?.failAllWaiters(ProviderError.notReady)
                    return
                }
                if self.webView == nil {
                    let wv = WKWebView(frame: CGRect(x: -500, y: -500, width: 100, height: 100))
                    wv.navigationDelegate = self
                    UIApplication.shared.windows.first?.addSubview(wv)
                    self.webView = wv
                }
                self.webView?.loadHTMLString(html, baseURL: URL(string: "https://youtube.com"))
            }
        }
    }

    private func loadSolverHTML(completion: @escaping (String?) -> Void) {
        if let saved = UserDefaults.standard.string(forKey: "yt_po_solver_html"), saved.contains("mintPOToken") {
            completion(saved)
            return
        }
        guard let url = URL(string: solverURL) else { completion(nil); return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            if let data, let html = String(data: data, encoding: .utf8), html.contains("mintPOToken") {
                UserDefaults.standard.set(html, forKey: "yt_po_solver_html")
                completion(html)
            } else {
                completion(nil)
            }
        }.resume()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url?.absoluteString else {
            decisionHandler(.allow)
            return
        }
        if url.hasPrefix("status://") {
            let status = String(url.dropFirst("status://".count))
            if status == "scriptsLoaded" {
                fetchChallenge()
            } else if status == "vmReady" {
                webView.evaluateJavaScript("createPOSignalOutput()", completionHandler: nil)
            } else if status == "poReady" {
                isReady = true
                isBooting = false
                flushWaiters()
            }
            decisionHandler(.cancel)
            return
        }
        if url.hasPrefix("botguard-response://") {
            let encoded = String(url.dropFirst("botguard-response://".count))
            let answer = encoded.removingPercentEncoding ?? encoded
            fetchIntegrityToken(bgResponse: answer)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    private func fetchChallenge() {
        postAttestation(method: "Create", body: ["request_key": reqKey]) { [weak self] json in
            guard let self,
                  let scrambled = json?.values.first(where: { ($0 as? String)?.count ?? 0 > 100 }) as? String,
                  let parts = self.descramble(scrambled), parts.count >= 6,
                  let program = parts[4] as? String,
                  let globalName = parts[5] as? String else {
                DispatchQueue.main.async { self?.failAllWaiters(ProviderError.badResponse) }
                return
            }
            let script = (parts[1] as? [String])?.first(where: { !$0.isEmpty }) ?? (parts[1] as? String) ?? ""
            DispatchQueue.main.async {
                self.webView?.evaluateJavaScript(script) { _, _ in
                    let js = "runBotguardChallenge(\(self.jsonLit(program)), \(self.jsonLit(globalName)))"
                    self.webView?.evaluateJavaScript(js, completionHandler: nil)
                }
            }
        }
    }

    private func fetchIntegrityToken(bgResponse: String) {
        postAttestation(
            method: "GenerateIT",
            body: ["request_key": reqKey, "botguard_response": bgResponse]
        ) { [weak self] json in
            guard let self, let token = json?["integrityToken"] as? String, !token.isEmpty else {
                DispatchQueue.main.async { self?.failAllWaiters(ProviderError.badResponse) }
                return
            }
            let ttl = (json?["estimatedTtlSecs"] as? Double) ?? 3600
            DispatchQueue.main.async {
                self.renewAt = Date().addingTimeInterval(ttl * 0.8)
                self.webView?.evaluateJavaScript("processIntegrityToken(\(self.jsonLit(token)))", completionHandler: nil)
            }
        }
    }

    private func mintNow(binding: String, key: String, completion: @escaping (Result<String, Error>) -> Void) {
        let js = "mintPOToken(\(jsonLit(binding)))"
        webView?.evaluateJavaScript(js) { [weak self] val, _ in
            if let tok = val as? String, !tok.isEmpty {
                AppLog.poToken("on-device minted pot len=\(tok.count)")
                self?.storeCached(tok, for: key)
                completion(.success(tok))
            } else {
                completion(.failure(ProviderError.notReady))
            }
        }
    }

    private func flushWaiters() {
        let pending = waiters
        waiters.removeAll()
        for (binding, cb) in pending {
            mintNow(binding: binding, key: "TVHTML5|\(binding)", completion: cb)
        }
    }

    private func failAllWaiters(_ error: Error) {
        isBooting = false
        isReady = false
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.1(.failure(error)) }
    }

    private func descramble(_ scrambled: String) -> [Any]? {
        guard let raw = Data(base64Encoded: scrambled) else { return nil }
        let decoded = Data(raw.map { $0 &+ 97 })
        return (try? JSONSerialization.jsonObject(with: decoded)) as? [Any]
    }

    private func postAttestation(method: String, body: [String: Any], completion: @escaping ([String: Any]?) -> Void) {
        guard let url = URL(string: "https://www.youtube.com/api/jnn/v1/\(method)?noauth=1"),
              let payload = try? JSONSerialization.data(withJSONObject: body) else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpBody = payload
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("grpc-web-javascript/0.1", forHTTPHeaderField: "x-user-agent")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil)
                return
            }
            completion(json)
        }.resume()
    }

    private func jsonLit(_ str: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [str]),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else { return "\"\"" }
return String(arr.dropFirst().dropLast())
}
}
