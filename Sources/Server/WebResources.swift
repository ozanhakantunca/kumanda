import Foundation

/// The embedded web client (`Sources/Server/Web`), loaded once into memory.
struct WebResources: Sendable {
    struct File: Sendable {
        let data: Data
        let contentType: String
    }

    /// Published path → file. `/` maps to `index.html`.
    let files: [String: File]

    var index: File? { files["/"] }

    static let bundleName = "Kumanda_KumandaServer.bundle"

    /// `Bundle.main.resourceURL/Kumanda_KumandaServer.bundle/Web` first (inside Kumanda.app, where the
    /// generated `Bundle.module` accessor would crash), then next to the executable (`swift run`),
    /// then `Bundle.module` (tests).
    static func locateWebDirectory() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent(bundleName).appendingPathComponent("Web"))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent(bundleName).appendingPathComponent("Web"))
        for url in candidates where fm.fileExists(atPath: url.appendingPathComponent("index.html").path) {
            return url
        }
        let module = Bundle.module.resourceURL?.appendingPathComponent("Web")
        if let module, fm.fileExists(atPath: module.appendingPathComponent("index.html").path) {
            return module
        }
        return nil
    }

    static func load(from directory: URL?) -> WebResources? {
        guard let directory else { return nil }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return nil }
        var files: [String: File] = [:]
        for name in names where !name.hasPrefix(".") {
            guard let type = contentType(forFileName: name),
                  let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { continue }
            let path = name == "index.html" ? "/" : "/\(name)"
            files[path] = File(data: data, contentType: type)
        }
        guard files["/"] != nil else { return nil }
        return WebResources(files: files)
    }

    static func contentType(forFileName name: String) -> String? {
        switch (name as NSString).pathExtension.lowercased() {
        case "html": "text/html; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "ico": "image/x-icon"
        case "json", "webmanifest": "application/json"
        default: nil
        }
    }
}
