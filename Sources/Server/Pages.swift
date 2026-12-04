import Foundation

/// Server-rendered pages (no client JS). Turkish or English by `Accept-Language`.
enum Pages {
    enum Language: String, Sendable { case en, tr }

    enum Kind: Sendable {
        /// Unknown, expired or revoked link; or no valid session.
        case linkInvalid
        /// Tailscale identity missing or not allowed.
        case forbidden
    }

    /// Picks `tr` when Turkish is preferred over English, else `en`. Honours q-values.
    static func language(acceptLanguage: String?) -> Language {
        guard let header = acceptLanguage, !header.isEmpty else { return .en }
        var ranked: [(tag: String, q: Double, order: Int)] = []
        for (i, item) in header.split(separator: ",").enumerated() {
            let parts = item.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let tag = parts.first?.lowercased(), !tag.isEmpty else { continue }
            var q = 1.0
            for p in parts.dropFirst() where p.hasPrefix("q=") {
                q = Double(p.dropFirst(2)) ?? 0
            }
            ranked.append((tag, q, i))
        }
        ranked.sort { $0.q != $1.q ? $0.q > $1.q : $0.order < $1.order }
        for entry in ranked where entry.q > 0 {
            let primary = entry.tag.split(separator: "-").first.map(String.init) ?? entry.tag
            if primary == "tr" { return .tr }
            if primary == "en" { return .en }
        }
        return .en
    }

    struct Strings {
        let title: String
        let heading: String
        let body: String
        let hint: String
    }

    static func strings(_ kind: Kind, _ lang: Language) -> Strings {
        switch (kind, lang) {
        case (.linkInvalid, .en):
            Strings(
                title: "Link invalid or expired",
                heading: "This link is invalid or has expired",
                body: "The Kumanda link you opened is unknown, has expired or was revoked.",
                hint: "Ask for a new link from the Mac: Kumanda menu → Create Link, or run kumanda link.")
        case (.linkInvalid, .tr):
            Strings(
                title: "Bağlantı geçersiz veya süresi dolmuş",
                heading: "Bu bağlantı geçersiz ya da süresi dolmuş",
                body: "Açtığınız Kumanda bağlantısı tanınmıyor, süresi dolmuş ya da iptal edilmiş.",
                hint: "Mac'ten yeni bir bağlantı isteyin: Kumanda menüsü → Link oluştur ya da kumanda link komutu.")
        case (.forbidden, .en):
            Strings(
                title: "Access denied",
                heading: "Access denied",
                body: "This Tailscale account is not allowed to use Kumanda on this Mac.",
                hint: "Open the link from a device signed in to an allowed Tailscale account.")
        case (.forbidden, .tr):
            Strings(
                title: "Erişim reddedildi",
                heading: "Erişim reddedildi",
                body: "Bu Tailscale hesabının bu Mac'te Kumanda'yı kullanma izni yok.",
                hint: "Bağlantıyı izin verilen bir Tailscale hesabıyla oturum açmış bir cihazdan açın.")
        }
    }

    /// The 403 page. With `retryOnce`, the page reloads itself once via a same-origin meta refresh: a link
    /// opened from another site arrives through a cross-site redirect chain, which withholds the
    /// `SameSite=Strict` session cookie on the first `GET /`.
    static func forbiddenHTML(_ kind: Kind, acceptLanguage: String?, retryOnce: Bool = false) -> String {
        let lang = language(acceptLanguage: acceptLanguage)
        let s = strings(kind, lang)
        let refresh = retryOnce ? "\n<meta http-equiv=\"refresh\" content=\"0\">" : ""
        return """
        <!doctype html>
        <html lang="\(lang.rawValue)">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="dark light">
        <meta name="referrer" content="no-referrer">\(refresh)
        <title>Kumanda · \(escape(s.title))</title>
        <style>
        :root { --bg: #0d0e10; --fg: #e8e8ea; --muted: #a2a5ad; --card: #17191d; --line: #2c2f36; --accent: #e5484d; }
        @media (prefers-color-scheme: light) { :root { --bg: #f4f5f7; --fg: #15171a; --muted: #5b5f68; --card: #fff; --line: #dfe1e6; } }
        * { box-sizing: border-box; }
        body { margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 16px;
               background: var(--bg); color: var(--fg);
               font: 16px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
        main { max-width: 480px; width: 100%; padding: 24px; border-radius: 14px;
               background: var(--card); border: 1px solid var(--line); }
        .code { color: var(--accent); font-weight: 600; font-size: 13px; letter-spacing: .04em; }
        h1 { font-size: 20px; margin: 6px 0 10px; }
        p { margin: 0 0 10px; }
        .hint { color: var(--muted); font-size: 14px; margin: 0; }
        </style>
        </head>
        <body>
        <main>
        <div class="code">403 · Kumanda</div>
        <h1>\(escape(s.heading))</h1>
        <p>\(escape(s.body))</p>
        <p class="hint">\(escape(s.hint))</p>
        </main>
        </body>
        </html>

        """
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
