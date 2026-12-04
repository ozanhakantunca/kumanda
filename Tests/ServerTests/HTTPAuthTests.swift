import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import KumandaCore
import Testing
@testable import KumandaServer

@Suite("HTTP routes and auth", .timeLimit(.minutes(1)))
struct HTTPAuthTests {
    // MARK: /l/:token

    @Test func validTokenSetsCookieAndRedirects() async throws {
        let f = Fixture()
        let expiry = Date().addingTimeInterval(1800)
        f.links.add(token: "good", linkID: "LINK0001", expiresAt: expiry)
        try await f.server.makeApplication().test(.router) { client in
            let r = try await client.execute(uri: "/l/good", method: .get, headers: headers())
            #expect(r.status == .seeOther)
            #expect(r.headers[.location] == "/")
            let setCookie = try #require(r.headers[.setCookie])
            let parts = setCookie.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            let value = try #require(parts.first?.split(separator: "=", maxSplits: 1).last)
            #expect(parts.first?.hasPrefix("kumanda_session=") == true)
            #expect(value.count == 22) // 128 bits, base64url, no padding
            #expect(!value.contains("+") && !value.contains("/") && !value.contains("="))
            #expect(parts.contains("Path=/"))
            #expect(parts.contains("HttpOnly"))
            #expect(parts.contains("Secure"))
            #expect(parts.contains("SameSite=Strict"))
            let maxAge = try #require(parts.first { $0.hasPrefix("Max-Age=") }.flatMap { Int($0.dropFirst(8)) })
            #expect((1790...1800).contains(maxAge))
        }
    }

    @Test func permanentLinkCookieLastsOneYear() async throws {
        let f = Fixture()
        f.links.add(token: "perm", linkID: "LINKPERM", expiresAt: nil)
        try await f.server.makeApplication().test(.router) { client in
            let r = try await client.execute(uri: "/l/perm", method: .get, headers: headers())
            #expect(r.status == .seeOther)
            #expect(r.headers[.setCookie]?.contains("Max-Age=31536000") == true)
        }
    }

    @Test func twoVisitsCreateDistinctSessions() async throws {
        let f = Fixture()
        f.links.add(token: "good", linkID: "L1")
        try await f.server.makeApplication().test(.router) { client in
            let a = try await openLink(client, token: "good")
            let b = try await openLink(client, token: "good")
            #expect(a != b)
            #expect(f.server.sessions.count == 2)
        }
    }

    @Test func noToken() async throws {
        let f = Fixture()
        try await f.server.makeApplication().test(.router) { client in
            for uri in ["/l", "/l/"] {
                let r = try await client.execute(uri: uri, method: .get, headers: headers())
                #expect(r.status == .forbidden, "\(uri)")
                #expect(r.headers[.setCookie] == nil)
            }
        }
    }

    @Test func unknownExpiredAndRevokedTokens() async throws {
        let f = Fixture()
        f.links.add(token: "tokExpired7Q", linkID: "LEXP", expiresAt: Date().addingTimeInterval(-1))
        f.links.add(token: "tokRevoked7Q", linkID: "LREV")
        f.links.revoke(linkID: "LREV")
        try await f.server.makeApplication().test(.router) { client in
            for token in ["tokUnknown7Q", "tokExpired7Q", "tokRevoked7Q"] {
                let r = try await client.execute(uri: "/l/\(token)", method: .get, headers: headers())
                #expect(r.status == .forbidden, "\(token)")
                #expect(r.headers[.setCookie] == nil)
                #expect(r.headers[.contentType] == "text/html; charset=utf-8")
                #expect(r.headers[HTTPField.Name("X-Kumanda-Reason")!] == "link-invalid")
                let body = String(buffer: r.body)
                #expect(body.contains("This link is invalid or has expired"))
                #expect(!body.contains(token)) // never echoes the token
            }
            #expect(f.server.sessions.count == 0)
        }
    }

    @Test func forbiddenPageIsTurkishByAcceptLanguage() async throws {
        let f = Fixture()
        try await f.server.makeApplication().test(.router) { client in
            let tr = try await client.execute(uri: "/l/nope", method: .get,
                                              headers: headers(extra: [(.acceptLanguage, "tr-TR,tr;q=0.9,en;q=0.8")]))
            #expect(tr.status == .forbidden)
            let body = String(buffer: tr.body)
            #expect(body.contains("<html lang=\"tr\">"))
            #expect(body.contains("Bu bağlantı geçersiz ya da süresi dolmuş"))

            let en = try await client.execute(uri: "/l/nope", method: .get,
                                              headers: headers(extra: [(.acceptLanguage, "en-US,tr;q=0.5")]))
            #expect(String(buffer: en.body).contains("<html lang=\"en\">"))
        }
    }

    @Test func acceptLanguageParsing() {
        #expect(Pages.language(acceptLanguage: nil) == .en)
        #expect(Pages.language(acceptLanguage: "") == .en)
        #expect(Pages.language(acceptLanguage: "tr") == .tr)
        #expect(Pages.language(acceptLanguage: "TR-tr") == .tr)
        #expect(Pages.language(acceptLanguage: "de-DE,tr;q=0.8,en;q=0.5") == .tr)
        #expect(Pages.language(acceptLanguage: "en;q=0.4,tr;q=0.9") == .tr)
        #expect(Pages.language(acceptLanguage: "tr;q=0,en") == .en)
        #expect(Pages.language(acceptLanguage: "fr-FR,de") == .en)
        #expect(Pages.language(acceptLanguage: "en-GB,tr") == .en)
    }

    // MARK: Tailscale identity

    @Test func missingOrDisallowedLoginIsForbiddenEverywhere() async throws {
        let f = Fixture()
        f.links.add(token: "good", linkID: "L1")
        try await f.server.makeApplication().test(.router) { client in
            for login in [nil, "intruder@example.com", ""] as [String?] {
                for uri in ["/l/good", "/", "/app.js", "/style.css", "/ws", "/nonexistent"] {
                    let r = try await client.execute(uri: uri, method: .get, headers: headers(login: login))
                    #expect(r.status == .forbidden, "\(uri) login=\(login ?? "nil")")
                    #expect(r.headers[.setCookie] == nil)
                    #expect(r.headers[HTTPField.Name("X-Kumanda-Reason")!] == "forbidden")
                }
            }
            #expect(f.server.sessions.count == 0)
        }
    }

    @Test func loginComparisonIsCaseInsensitive() async throws {
        let f = Fixture(allowed: ["User@Example.com"])
        f.links.add(token: "good", linkID: "L1")
        try await f.server.makeApplication().test(.router) { client in
            let r = try await client.execute(uri: "/l/good", method: .get, headers: headers(login: "user@EXAMPLE.com"))
            #expect(r.status == .seeOther)
        }
    }

    @Test func identityNotRequiredLetsRequestsThrough() async throws {
        let f = Fixture(requireIdentity: false, allowed: [])
        f.links.add(token: "good", linkID: "L1")
        try await f.server.makeApplication().test(.router) { client in
            let r = try await client.execute(uri: "/l/good", method: .get, headers: headers(login: nil))
            #expect(r.status == .seeOther)
            let cookie = try #require(cookiePair(from: r.headers[.setCookie]))
            let index = try await client.execute(uri: "/", method: .get, headers: headers(login: nil, cookie: cookie))
            #expect(index.status == .ok)
        }
    }

    @Test func updateAllowedLoginsAppliesToNewRequests() async throws {
        let f = Fixture(allowed: [])
        f.links.add(token: "good", linkID: "L1")
        try await f.server.makeApplication().test(.router) { client in
            let before = try await client.execute(uri: "/l/good", method: .get, headers: headers())
            #expect(before.status == .forbidden)
            f.server.updateAllowedLogins([Fixture.login])
            let allowed = try await client.execute(uri: "/l/good", method: .get, headers: headers())
            #expect(allowed.status == .seeOther)
            f.server.updateAllowedLogins(["someone@example.com"])
            let after = try await client.execute(uri: "/l/good", method: .get, headers: headers())
            #expect(after.status == .forbidden)
        }
    }

    // MARK: / and assets

    @Test func indexRequiresAValidSession() async throws {
        let f = Fixture()
        f.links.add(token: "good", linkID: "L1")
        try await f.server.makeApplication().test(.router) { client in
            let none = try await client.execute(uri: "/", method: .get, headers: headers())
            #expect(none.status == .forbidden)
            #expect(!String(buffer: none.body).contains("http-equiv=\"refresh\""))

            let bogus = try await client.execute(uri: "/", method: .get, headers: headers(cookie: "kumanda_session=AAAAAAAAAAAAAAAAAAAAAA"))
            #expect(bogus.status == .forbidden)

            let cookie = try await openLink(client, token: "good")
            let ok = try await client.execute(uri: "/", method: .get, headers: headers(cookie: "other=1; \(cookie)"))
            #expect(ok.status == .ok)
            #expect(ok.headers[.contentType] == "text/html; charset=utf-8")
            #expect(ok.headers[.cacheControl] == "no-store")
            let csp = try #require(ok.headers[.contentSecurityPolicy])
            #expect(csp.contains("script-src 'self'"))
            #expect(csp.contains("frame-ancestors 'none'"))
            #expect(String(buffer: ok.body).contains("app.js"))

            // The link is revoked: the same cookie no longer opens the page.
            f.links.revoke(linkID: "L1")
            let revoked = try await client.execute(uri: "/", method: .get, headers: headers(cookie: cookie))
            #expect(revoked.status == .forbidden)
        }
    }

    @Test func crossSiteArrivalRetriesOnceWithMetaRefresh() async throws {
        let f = Fixture()
        try await f.server.makeApplication().test(.router) { client in
            let sec = HTTPField.Name("Sec-Fetch-Site")!
            let cross = try await client.execute(uri: "/", method: .get, headers: headers(extra: [(sec, "cross-site")]))
            #expect(cross.status == .forbidden)
            #expect(String(buffer: cross.body).contains("<meta http-equiv=\"refresh\" content=\"0\">"))
            let same = try await client.execute(uri: "/", method: .get, headers: headers(extra: [(sec, "same-origin")]))
            #expect(!String(buffer: same.body).contains("http-equiv=\"refresh\""))
        }
    }

    @Test func closeSessionsForgetsBrowserSessions() async throws {
        let f = Fixture()
        f.links.add(token: "good", linkID: "L1")
        f.links.add(token: "other", linkID: "L2")
        try await f.server.makeApplication().test(.router) { client in
            let c1 = try await openLink(client, token: "good")
            let c2 = try await openLink(client, token: "other")
            f.server.closeSessions(linkID: "l1") // ids match case-insensitively, like LinkStore.revoke(id:)
            #expect(try await client.execute(uri: "/", method: .get, headers: headers(cookie: c1)).status == .forbidden)
            #expect(try await client.execute(uri: "/", method: .get, headers: headers(cookie: c2)).status == .ok)
            f.server.closeAllSessions()
            #expect(try await client.execute(uri: "/", method: .get, headers: headers(cookie: c2)).status == .forbidden)
        }
    }

    @Test func staticAssetsAreServedWithIdentity() async throws {
        let f = Fixture()
        try await f.server.makeApplication().test(.router) { client in
            for (uri, type) in [("/app.js", "text/javascript"), ("/touch.js", "text/javascript"),
                                ("/i18n.js", "text/javascript"), ("/style.css", "text/css")] {
                let r = try await client.execute(uri: uri, method: .get, headers: headers())
                #expect(r.status == .ok, "\(uri)")
                #expect(r.headers[.contentType]?.hasPrefix(type) == true, "\(uri)")
                #expect(r.headers[HTTPField.Name("X-Content-Type-Options")!] == "nosniff")
                #expect(r.body.readableBytes > 0)
            }
            #expect(try await client.execute(uri: "/index.html", method: .get, headers: headers()).status == .notFound)
            #expect(try await client.execute(uri: "/debug/stats", method: .get, headers: headers()).status == .notFound)
        }
    }

    // MARK: /healthz

    @Test func healthzNeedsNoAuthAndSaysNothing() async throws {
        let f = Fixture()
        try await f.server.makeApplication().test(.router) { client in
            let r = try await client.execute(uri: "/healthz", method: .get, headers: [:])
            #expect(r.status == .ok)
            #expect(String(buffer: r.body) == "ok")
            #expect(r.headers[.setCookie] == nil)
        }
    }

    // MARK: Units

    @Test func cookieHeaderParsing() {
        #expect(SessionStore.cookieValue(fromHeaders: ["a=1; kumanda_session=XYZ; b=2"]) == "XYZ")
        #expect(SessionStore.cookieValue(fromHeaders: ["a=1", "kumanda_session=Q"]) == "Q")
        #expect(SessionStore.cookieValue(fromHeaders: ["kumanda_session="]) == nil)
        #expect(SessionStore.cookieValue(fromHeaders: ["xkumanda_session=1"]) == nil)
        #expect(SessionStore.cookieValue(fromHeaders: []) == nil)
    }

    @Test func sessionStoreEvictsOldestBeyondCapacity() {
        let store = SessionStore(capacity: 3)
        let grant = LinkGrant(linkID: "L", mode: .control, expiresAt: nil)
        let base = Date()
        let first = store.create(for: grant, now: base).cookieValue
        for i in 1...3 { _ = store.create(for: grant, now: base.addingTimeInterval(Double(i))) }
        #expect(store.count == 3)
        #expect(store.lookup(cookieValue: first) == nil)
    }

    @Test func sessionExpiresWithItsLink() {
        let store = SessionStore()
        let now = Date()
        let s = store.create(for: LinkGrant(linkID: "L", mode: .viewOnly, expiresAt: now.addingTimeInterval(10)), now: now)
        #expect(store.lookup(cookieValue: s.cookieValue, now: now.addingTimeInterval(5))?.mode == .viewOnly)
        #expect(store.lookup(cookieValue: s.cookieValue, now: now.addingTimeInterval(11)) == nil)
    }

    @Test func loopbackHosts() {
        for h in ["127.0.0.1", "127.1.2.3", "localhost", "::1", "LOCALHOST"] { #expect(Loopback.isLoopbackHost(h), "\(h)") }
        for h in ["0.0.0.0", "100.64.0.1", "192.168.1.2", "example-mac.tail0000.ts.net", "", "128.0.0.1"] {
            #expect(!Loopback.isLoopbackHost(h), "\(h)")
        }
        #expect(Loopback.hostName(fromAuthority: "localhost:8080") == "localhost")
        #expect(Loopback.hostName(fromAuthority: "[::1]:8080") == "[::1]")
        #expect(Loopback.hostName(fromAuthority: "example-mac.tail0000.ts.net") == "example-mac.tail0000.ts.net")
    }
}
