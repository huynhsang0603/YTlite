import Foundation

// MARK: - Remote n/sig solving (iOS 12/13 fallback)

    private func sharedSolverContext() -> JSContext? {
        updateSolverScriptsIfNeeded()
        if let context = solverContext {
            return context
        }
        guard let context = JSContext() else {
            return nil
        }
        context.exceptionHandler = { _, value in
            AppLog.player("hlsResolve: JS exception \(value?.toString() ?? "")")
        }
        context.evaluateScript(WebViewHLSSolverJS.lib)
        context.evaluateScript(Self.solverBridge)
        context.evaluateScript(WebViewHLSSolverJS.core)
        context.evaluateScript(Self.solverWrapper)
        solverContext = context
        return context
    }

    private func updateSolverScriptsIfNeeded() {
        let lastUpdateKey = "yt_solver_last_update"
        let now = Date().timeIntervalSince1970
        // Kiểm tra cập nhật mỗi 6 tiếng (21600 giây) để tránh tải lại liên tục
        if now - UserDefaults.standard.double(forKey: lastUpdateKey) < 21600 {
            return
        }
        UserDefaults.standard.set(now, forKey: lastUpdateKey)

        let libURL = URL(string: "https://raw.githubusercontent.com/huynhsang0603/YTlite/refs/heads/main/solver/yt.solver.lib.min.js")!
        let coreURL = URL(string: "https://raw.githubusercontent.com/huynhsang0603/YTlite/refs/heads/main/solver/yt.solver.core.min.js")!

        let group = DispatchGroup()
        var newLib: String?
        var newCore: String?

        group.enter()
        URLSession.shared.dataTask(with: libURL) { data, _, _ in
            if let data, let text = String(data: data, encoding: .utf8), text.contains("meriyah") {
                newLib = text
            }
            group.leave()
        }.resume()

        group.enter()
        URLSession.shared.dataTask(with: coreURL) { data, _, _ in
            if let data, let text = String(data: data, encoding: .utf8), text.contains("jsc") {
                newCore = text
            }
            group.leave()
        }.resume()

        group.notify(queue: solverQueue) { [weak self] in
            guard let newLib, let newCore else { return }
            let oldLib = UserDefaults.standard.string(forKey: "yt_solver_lib_js")
            let oldCore = UserDefaults.standard.string(forKey: "yt_solver_core_js")
            if newLib != oldLib || newCore != oldCore {
                UserDefaults.standard.set(newLib, forKey: "yt_solver_lib_js")
                UserDefaults.standard.set(newCore, forKey: "yt_solver_core_js")
                // Xóa context cũ để lần giải mã tiếp theo nạp ngay bản JS mới tải về
                self?.solverContext = nil
                AppLog.player("hlsResolve: updated solver scripts from GitHub")
            }
        }
    }


extension HLSStreamResolver {
    static func parseRemoteSolved(data: Data?, unsolved: String) -> String? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data)
              as? [String: Any],
              let solved = json["solved"] as? [String: Any],
              let value = solved[unsolved] as? String,
              !value.isEmpty else {
            return nil
        }
        return value
    }

    /// POSTs the player-JS path and the unsolved challenge to the configured
    /// solver service, which runs the EJS solver on a modern engine and
    /// returns the solved value. No video id or user data is sent. Yields nil
    /// when no endpoint is set.
    static func logRemoteOutcome(
        kind: ChallengeKind,
        solved: String?,
        data: Data?,
        since: Date
    ) {
        let ms = Int(Date().timeIntervalSince(since) * 1_000)
        AppLog.player(
            "hlsResolve: remote \(kind.rawValue)"
                + " \(solved == nil ? "failed" : "solved") in \(ms)ms"
        )
        // A failure here is the server's answer, not ours: an empty `solved`
        // means it could not read the transform out of that player build. Say
        // what it replied, or the next 403 costs another evening.
        guard solved == nil else {
            return
        }
        let reply = data.flatMap { String(data: $0, encoding: .utf8) } ?? "no body"
        AppLog.player("hlsResolve: solver said \(reply.prefix(200))")
    }

    func solveRemote(
        kind: ChallengeKind,
        unsolved: String,
        jsPath: String?,
        completion: @escaping (String?) -> Void
    ) {
        guard let endpoint = AppURLs.NSolver.endpoint, let jsPath else {
            AppLog.player("hlsResolve: no remote solver configured")
            completion(nil)
            return
        }
        guard let body = try? JSONSerialization.data(
            withJSONObject: ["jsUrl": jsPath, kind.rawValue: [unsolved]]
        ) else {
            completion(nil)
            return
        }
        let request = HTTPRequest(
            method: .post,
            url: endpoint,
            headers: [HTTPHeader.contentType: HTTPHeaderValue.contentTypeJSON],
            body: body,
            // A warm solver answers in 200 ms and a cold container in eight.
            // Past that it is down, and the session default — a full minute —
            // is a minute of black screen before the fallback source gets its
            // turn. Failing is the faster answer.
            timeout: 8,
            isPlayback: true
        )
        AppLog.player(
            "hlsResolve: remote solving \(kind.rawValue) via \(endpoint.host ?? "")"
        )
        PlaybackProgress.step("player.status.solving")
        // Timed: this round trip is the price iOS 12 pays for not being able
        // to run the challenge locally, and a cold server makes it the whole
        // start-up cost — the log is what tells the two apart.
        let t0 = Date()
        transport.send(request, cancellationToken: nil) { result in
            let data = try? result.get().data
            let solved = Self.parseRemoteSolved(data: data, unsolved: unsolved)
            Self.logRemoteOutcome(kind: kind, solved: solved, data: data, since: t0)
            completion(solved)
        }
    }
}
