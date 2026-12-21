import AppKit

struct UpdateRelease: Decodable {
    let version: String
    let releaseURL: String

    enum Failure: Error { case invalidResponse }

    static func httpsURL(_ value: String) -> URL? {
        guard let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
            let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil
        else { return nil }
        return parts.url
    }

    // 发布渠道只列正式版，版本号使用与 CFBundleShortVersionString 相同的三段数字格式。
    static func available(in data: Data, installed: String) throws -> UpdateRelease? {
        let release = try JSONDecoder().decode(Self.self, from: data)
        func versionParts(_ version: String) throws -> [Int] {
            let parts = version.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { part in
                part.utf8.allSatisfy { (48...57).contains($0) } ? Int(part) : nil
            }
            guard parts.count == 3, numbers.count == 3 else { throw Failure.invalidResponse }
            return numbers
        }
        guard httpsURL(release.releaseURL) != nil else { throw Failure.invalidResponse }
        let current = try versionParts(installed)
        let latest = try versionParts(release.version)
        return current.lexicographicallyPrecedes(latest) ? release : nil
    }

    static func fetch(from url: URL, installed: String) async throws -> UpdateRelease? {
        guard httpsURL(url.absoluteString) != nil else { throw Failure.invalidResponse }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: HTTPSRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        let limit = 32 * 1024
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            response.expectedContentLength <= limit
        else { throw Failure.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw Failure.invalidResponse }
            data.append(byte)
        }
        return try available(in: data, installed: installed)
    }
}

private final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let allowed = request.url.flatMap { UpdateRelease.httpsURL($0.absoluteString) } != nil
        completionHandler(allowed ? request : nil)
    }
}

@MainActor final class UpdateCheck {
    enum Outcome: Equatable {
        case unconfigured, invalidConfiguration, noUpdate, failed
        case available(version: String, page: URL)
    }

    static func outcome(
        feed: String?, installed: String, fetch: (URL, String) async throws -> UpdateRelease? = UpdateRelease.fetch
    ) async -> Outcome {
        guard let feed, !feed.isEmpty else { return .unconfigured }
        guard let url = UpdateRelease.httpsURL(feed) else { return .invalidConfiguration }
        do {
            guard let release = try await fetch(url, installed) else { return .noUpdate }
            guard let page = UpdateRelease.httpsURL(release.releaseURL) else { return .failed }
            return .available(version: release.version, page: page)
        } catch {
            return .failed
        }
    }

    private(set) var running = false

    func check() async {
        guard !running else { return }
        running = true
        defer { running = false }

        let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let buildVersion = installed.isEmpty ? "未知" : installed
        let result = await Self.outcome(
            feed: Bundle.main.object(forInfoDictionaryKey: "ClipicUpdateFeedURL") as? String,
            installed: installed)
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.addButton(withTitle: "好")
        var page: URL?
        switch result {
        case .available(let version, let releasePage):
            alert.messageText = "有新版本可用"
            alert.informativeText = "Clipic \(version) 已发布。当前版本为 \(buildVersion)。可打开发布页手动安装。"
            alert.buttons[0].title = "打开发布页"
            alert.addButton(withTitle: "稍后")
            page = releasePage
        case .noUpdate:
            alert.messageText = "未发现更新"
            alert.informativeText = "当前版本为 Clipic \(buildVersion)。"
        case .unconfigured:
            alert.messageText = "此构建尚未配置更新渠道"
            alert.informativeText = "当前版本为 Clipic \(buildVersion)。若是从源码运行，请重新构建以使用本地改动。"
        case .invalidConfiguration:
            alert.messageText = "更新渠道配置无效"
            alert.informativeText = "更新地址必须是有效的 HTTPS 地址。"
        case .failed:
            alert.messageText = "暂时无法检查更新"
            alert.informativeText = "无法取得有效的发布信息。请稍后再试。"
        }
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn, let page { NSWorkspace.shared.open(page) }
    }
}
