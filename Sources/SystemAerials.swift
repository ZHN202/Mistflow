import Foundation

struct SystemAerials {
    private struct Catalog: Decodable {
        struct Movie: Decodable {
            let id: String
            let remoteURL: URL?

            enum CodingKeys: String, CodingKey {
                case id
                case remoteURL = "url-4K-SDR-240FPS"
            }
        }
        let assets: [Movie]
    }

    private enum MovieError: LocalizedError {
        case unknownAsset
        case incompleteDownload

        var errorDescription: String? {
            switch self {
            case .unknownAsset: return "在本机的系统航拍目录中找不到这段视频。"
            case .incompleteDownload: return "下载的航拍视频不完整。"
            }
        }
    }

    private let aerials = URL.applicationSupportDirectory.appendingPathComponent("com.apple.wallpaper/aerials")
    private let legacy = URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/Customer")
    private let cache = URL.cachesDirectory
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Mistflow")
        .appendingPathComponent("Aerials")

    func movieURL(for id: String) async throws -> URL {
        try Task.checkCancellation()
        guard let uuid = UUID(uuidString: id)?.uuidString else { throw MovieError.unknownAsset }
        let name = uuid + ".mov"
        let destination = cache.appendingPathComponent(name)
        var candidates = [
            aerials.appendingPathComponent("videos/" + name),
            legacy.appendingPathComponent("4KSDR240FPS/" + name),
            destination
        ]
        if uuid == "8C31B06F-91A4-4F7C-93ED-56146D7F48B9" {
            candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Tahiti Waves.mov"))
        }
        if let local = candidates.first(where: Self.isCompleteMovie) { return local }

        // macOS can create its final filename before a download has finished.
        // Give its own background download priority before fetching another copy.
        let systemFiles = candidates.prefix(2)
        if systemFiles.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            for _ in 0..<12 {
                try await Task.sleep(for: .seconds(1))
                if let local = systemFiles.first(where: Self.isCompleteMovie) { return local }
            }
        }

        let manifests = [aerials.appendingPathComponent("manifest/entries.json"), legacy.appendingPathComponent("entries.json")]
        var source: URL?
        for file in manifests {
            guard let data = try? Data(contentsOf: file),
                  let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
                  let movie = catalog.assets.first(where: { $0.id.uppercased() == uuid }),
                  let url = movie.remoteURL, Self.isAppleURL(url) else { continue }
            source = url
            break
        }
        guard let source else { throw MovieError.unknownAsset }

        try Task.checkCancellation()
        let (temp, response) = try await URLSession.shared.download(from: source, delegate: AppleRedirects())
        defer { try? FileManager.default.removeItem(at: temp) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard Self.isCompleteMovie(temp) else { throw MovieError.incompleteDownload }
        if let local = candidates.first(where: Self.isCompleteMovie) { return local }

        let files = FileManager.default
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: temp)
        } else {
            try files.moveItem(at: temp, to: destination)
        }
        return destination
    }

    // Read just the top-level QuickTime box headers, including the declared length
    // of the movie data. A partially written file can already have a readable header.
    private static func isCompleteMovie(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        do {
            let length = try handle.seekToEnd()
            var offset: UInt64 = 0
            var hasMovie = false, hasData = false
            while offset < length {
                try handle.seek(toOffset: offset)
                guard let header = try handle.read(upToCount: 8), header.count == 8 else { return false }
                var size = header.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                let type = String(decoding: header.suffix(4), as: UTF8.self)
                var headerSize: UInt64 = 8
                if size == 1 {
                    guard let extended = try handle.read(upToCount: 8), extended.count == 8 else { return false }
                    size = extended.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                    headerSize = 16
                } else if size == 0 {
                    size = length - offset
                }
                guard size >= headerSize, size <= length - offset else { return false }
                if type == "moov" && size > headerSize { hasMovie = true }
                if type == "mdat" && size > headerSize { hasData = true }
                offset += size
            }
            return hasMovie && hasData
        } catch { return false }
    }

    private static func isAppleURL(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "apple.com" || host.hasSuffix(".apple.com")
    }

    private final class AppleRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map(SystemAerials.isAppleURL) == true ? request : nil)
        }
    }
}
