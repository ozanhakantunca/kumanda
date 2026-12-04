import Foundation
import KumandaCore
import Testing
@testable import KumandaServer

// Headless-browser smoke test of the real web client against a live KumandaServer fed with canned H.264.
// Opt-in (needs ffmpeg, node and Playwright's chrome-headless-shell):
//
//   KUMANDA_BROWSER_SMOKE=1 swift test --scratch-path .build-e --filter BrowserSmoke
//
// Uses chrome-headless-shell with a fresh temporary profile (never the user's Google Chrome.app).

private let smokeEnabled = ProcessInfo.processInfo.environment["KUMANDA_BROWSER_SMOKE"] == "1"

@Suite("Browser smoke", .enabled(if: smokeEnabled), .timeLimit(.minutes(2)))
struct BrowserSmokeTests {
    @Test func linkCookieRedirectDecodeInputAndFinalScreen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kumanda-smoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let clip = try CannedClip.make(in: dir)
        let video = CannedVideoSource(clip: clip)
        let links = FakeLinkAuthority()
        links.add(token: "smokeTokenAAAAAAAAAAAA", linkID: "SMOKE001", expiresAt: Date().addingTimeInterval(600))
        links.add(token: "smokeTokenBBBBBBBBBBBB", linkID: "SMOKE002", expiresAt: Date().addingTimeInterval(600))
        links.add(token: "smokeTokenCCCCCCCCCCCC", linkID: "SMOKE003", mode: .viewOnly, expiresAt: nil)
        let input = FakeInputSink()
        input.isAvailable = false // shows the Accessibility badge; the fake still records what arrives
        var config = ServerConfiguration(allowedLogins: [])
        config.port = 0
        config.requireTailscaleIdentity = false // the browser cannot add Tailscale-User-Login
        let server = KumandaServer(configuration: config, links: links, video: video, input: input, events: { _ in })
        try await server.start()
        let port = try #require(server.boundPort)

        let script = dir.appendingPathComponent("smoke.mjs")
        try Self.script.write(to: script, atomically: true, encoding: .utf8)
        let node = Process()
        node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        node.arguments = ["node", script.path, "http://127.0.0.1:\(port)", "smokeTokenAAAAAAAAAAAA", "smokeTokenBBBBBBBBBBBB", "smokeTokenCCCCCCCCCCCC"]
        let out = Pipe()
        node.standardOutput = out
        node.standardError = FileHandle.standardError
        try node.run()

        // The script prints READY once frames decode; then the link is revoked and it expects the final screen.
        var output = ""
        for try await line in out.fileHandleForReading.bytes.lines {
            output += line + "\n"
            if line == "READY" {
                server.closeSessions(linkID: "SMOKE001")
                links.revoke(linkID: "SMOKE001")
            }
        }
        node.waitUntilExit()
        await server.stop()
        video.stop()

        print(output)
        #expect(node.terminationStatus == 0, "smoke script failed:\n\(output)")
        #expect(output.contains("PASS cross-site arrival"))
        #expect(output.contains("PASS cookie"))
        #expect(output.contains("PASS decode"))
        #expect(output.contains("PASS touch"))
        #expect(output.contains("PASS final"))
        #expect(output.contains("PASS view-only"))
        // The click made in the page reached the input sink as a left-button press and release.
        let pointers = input.events.compactMap { e -> (x: UInt16, y: UInt16, b: UInt8)? in
            if case .pointer(let x, let y, let b) = e { (x, y, b) } else { nil }
        }
        let presses = pointers.filter { $0.b == 1 }
        #expect(presses.count == 2, "mouse click + touch tap")
        #expect(pointers.last?.b == 0)
        // the mouse click hit the centre, the tap a quarter of the way in (normalized 0...65535)
        if presses.count == 2 {
            #expect(abs(Int(presses[0].x) - 32768) < 400 && abs(Int(presses[0].y) - 32768) < 400)
            #expect(abs(Int(presses[1].x) - 16384) < 400 && abs(Int(presses[1].y) - 16384) < 400)
        }
    }

    static let script = #"""
    import { spawn } from 'node:child_process';
    import { existsSync, mkdtempSync, readdirSync, rmSync } from 'node:fs';
    import { homedir, tmpdir } from 'node:os';
    import { join } from 'node:path';

    const [BASE, TOKEN, TOKEN2, TOKEN3] = process.argv.slice(2);
    const badges = `[...document.querySelectorAll('#badges .badge')].map((b) => b.textContent)`;
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    function findBrowser() {
      if (process.env.CHK_BROWSER) return process.env.CHK_BROWSER;
      const root = join(homedir(), 'Library/Caches/ms-playwright');
      const dirs = existsSync(root) ? readdirSync(root).filter((d) => d.startsWith('chromium_headless_shell-'))
        .sort((a, b) => +b.split('-')[1] - +a.split('-')[1]) : [];
      for (const d of dirs) for (const arch of ['chrome-headless-shell-mac-arm64', 'chrome-headless-shell-mac-x64']) {
        const p = join(root, d, arch, 'chrome-headless-shell');
        if (existsSync(p)) return p;
      }
      throw new Error('chrome-headless-shell not found');
    }
    const dir = mkdtempSync(join(tmpdir(), 'kumanda-smoke-profile-'));
    const port = 9300 + Math.floor(Math.random() * 400);
    const browser = spawn(findBrowser(), [
      `--user-data-dir=${dir}`, `--remote-debugging-port=${port}`, '--use-mock-keychain', '--password-store=basic',
      '--no-first-run', '--no-default-browser-check', 'about:blank',
    ], { stdio: 'ignore' });
    const cleanup = () => { try { browser.kill('SIGKILL'); } catch {} try { rmSync(dir, { recursive: true, force: true }); } catch {} };
    process.on('exit', cleanup);
    const fail = (msg) => { console.log(`FAIL ${msg}`); process.exit(1); };
    setTimeout(() => fail('timeout'), 60000).unref();

    let target;
    for (let i = 0; i < 60 && !target; i++) {
      try { target = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find((t) => t.type === 'page'); } catch {}
      if (!target) await sleep(250);
    }
    if (!target) fail('no browser target');
    const ws = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
    let nextId = 0; const pending = {}; const events = [];
    ws.onmessage = (m) => { const d = JSON.parse(m.data); if (d.id && pending[d.id]) { pending[d.id](d); delete pending[d.id]; } else if (d.method) events.push(d); };
    const cdp = (method, params = {}) => new Promise((r) => { const id = ++nextId; pending[id] = r; ws.send(JSON.stringify({ id, method, params })); });
    const evaluate = async (expr) => (await cdp('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result?.result?.value;
    const until = async (expr, ms = 15000) => { const end = Date.now() + ms; while (Date.now() < end) { if (await evaluate(expr)) return true; await sleep(100); } return false; };

    await cdp('Network.enable');
    await cdp('Page.enable');
    const ua = await evaluate('navigator.userAgent');
    await cdp('Emulation.setUserAgentOverride', { userAgent: ua, acceptLanguage: 'tr-TR,tr' });
    // 0. Arriving from another site (localhost and 127.0.0.1 are different sites): the SameSite=Strict cookie is
    //    withheld on the redirected GET /, the 403 page's one-shot meta refresh brings it along.
    await cdp('Page.navigate', { url: `${BASE.replace('127.0.0.1', 'localhost')}/healthz` });
    if (!(await until(`document.readyState === 'complete' && location.hostname === 'localhost'`))) fail('no cross-site start page');
    events.length = 0;
    await evaluate(`location.href = '${BASE}/l/${TOKEN2}'`);
    if (!(await until(`location.pathname === '/' && !!window.__kumanda && window.__kumanda.status !== null`))) {
      fail(`cross-site arrival did not open the client (at ${await evaluate('location.href')})`);
    }
    const bounced = events.some((e) => e.method === 'Network.responseReceived' && e.params.response.status === 403 && new URL(e.params.response.url).pathname === '/');
    console.log(`PASS cross-site arrival (strict cookie withheld first: ${bounced})`);
    await cdp('Network.clearBrowserCookies');

    events.length = 0;
    await cdp('Page.navigate', { url: `${BASE}/l/${TOKEN}` });
    if (!(await until(`location.pathname === '/' && !!window.__kumanda`))) fail(`no redirect to / (at ${await evaluate('location.href')})`);

    // 1. /l/<token> answered 303 with the session cookie, then / loaded.
    const linkResp = events.find((e) => e.method === 'Network.responseReceivedExtraInfo' && /^HTTP\/1\.1 303/.test(e.params.headersText || ''))
      ?? events.find((e) => e.method === 'Network.requestWillBeSent' && e.params.redirectResponse?.status === 303);
    const { cookies } = (await cdp('Network.getCookies', { urls: [`${BASE}/`] })).result;
    const c = cookies.find((x) => x.name === 'kumanda_session');
    if (!linkResp) fail('no 303 seen for /l/<token>');
    if (!c || !c.httpOnly || !c.secure || c.sameSite !== 'Strict' || c.path !== '/') fail(`cookie flags ${JSON.stringify(c)}`);
    console.log('PASS cookie');

    // 2. The page decodes frames.
    if (!(await until(`window.__kumanda.decoded > 3`))) fail(`no decoded frames: ${JSON.stringify(await evaluate('JSON.stringify(window.__kumanda)'))}`);
    const st = await evaluate(`({ w: __kumanda.width, h: __kumanda.height, codec: __kumanda.codec, mode: __kumanda.status && __kumanda.status.mode,
      errors: __kumanda.decodeErrors, lang: document.documentElement.lang, conn: __kumanda.conn,
      overlayHidden: document.getElementById('conn').classList.contains('off'), toolbar: getComputedStyle(document.getElementById('toolbar')).display,
      hud: getComputedStyle(document.getElementById('hud')).display, kbdTitle: document.querySelector('[data-act=kbd]').title,
      badges: ${badges} })`);
    if (!st.badges.includes('Kontrol kullanılamıyor: Erişilebilirlik izni eksik')) fail(`accessibility badge ${JSON.stringify(st)}`);
    if (st.errors) fail(`decode errors ${JSON.stringify(st)}`);
    if (st.mode !== 'control' || st.toolbar === 'none' || !st.overlayHidden || st.hud !== 'none') fail(`ui state ${JSON.stringify(st)}`);
    if (st.lang !== 'tr' || st.kbdTitle !== 'Klavye') fail(`turkish ui ${JSON.stringify(st)}`);
    console.log(`PASS decode ${JSON.stringify(st)}`);

    // 3. A click on the canvas reaches the Mac side.
    const r = await evaluate(`(() => { const b = document.getElementById('screen').getBoundingClientRect(); return [b.left + b.width / 2, b.top + b.height / 2]; })()`);
    await cdp('Input.dispatchMouseEvent', { type: 'mouseMoved', x: r[0], y: r[1] });
    await cdp('Input.dispatchMouseEvent', { type: 'mousePressed', x: r[0], y: r[1], button: 'left', buttons: 1, clickCount: 1 });
    await cdp('Input.dispatchMouseEvent', { type: 'mouseReleased', x: r[0], y: r[1], button: 'left', buttons: 0, clickCount: 1 });
    await sleep(300);

    // 4. Phone: a direct-touch tap clicks where touched (touch.js, ported unchanged from the spike).
    await cdp('Emulation.setDeviceMetricsOverride', { width: 412, height: 915, deviceScaleFactor: 2.625, mobile: true });
    await cdp('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 5 });
    await sleep(300);
    const p = await evaluate(`(() => { const b = document.getElementById('screen').getBoundingClientRect(); return [b.left + b.width / 4, b.top + b.height / 4, document.documentElement.scrollWidth <= innerWidth]; })()`);
    if (!p[2]) fail('horizontal overflow at phone width');
    await cdp('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [{ x: p[0], y: p[1], id: 0 }] });
    await sleep(60);
    await cdp('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
    await sleep(300);
    console.log('PASS touch');
    console.log('READY');

    // 5. Revoked: close code 4001 -> final screen, no reconnect.
    if (!(await until(`window.__kumanda.conn === 'final:expired' && !document.getElementById('final').hidden`))) {
      fail(`no final screen: ${await evaluate('window.__kumanda.conn')} close=${await evaluate('window.__kumanda.closeCode')}`);
    }
    const title = await evaluate(`document.getElementById('final-title').textContent`);
    await sleep(1500);
    const reconnects = await evaluate('window.__kumanda.reconnects');
    if (reconnects !== 0) fail(`reconnected after 4001 (${reconnects})`);
    console.log(`PASS final ${JSON.stringify(title)}`);

    // 6. View-only link: badge, no input UI, no Accessibility badge.
    await cdp('Network.clearBrowserCookies');
    await cdp('Emulation.clearDeviceMetricsOverride');
    await cdp('Page.navigate', { url: `${BASE}/l/${TOKEN3}` });
    if (!(await until(`location.pathname === '/' && window.__kumanda && window.__kumanda.decoded > 0`))) fail('view-only page did not decode');
    const vo = await evaluate(`({ body: document.body.className, toolbar: getComputedStyle(document.getElementById('toolbar')).display, badges: ${badges} })`);
    if (!vo.body.includes('view-only') || vo.toolbar !== 'none' || !vo.badges.includes('Yalnızca izleme') || vo.badges.some((b) => b.startsWith('Kontrol'))) {
      fail(`view-only ui ${JSON.stringify(vo)}`);
    }
    const r2 = await evaluate(`(() => { const b = document.getElementById('screen').getBoundingClientRect(); return [b.left + 5, b.top + 5]; })()`);
    await cdp('Input.dispatchMouseEvent', { type: 'mousePressed', x: r2[0], y: r2[1], button: 'left', buttons: 1, clickCount: 1 });
    await cdp('Input.dispatchMouseEvent', { type: 'mouseReleased', x: r2[0], y: r2[1], button: 'left', buttons: 0, clickCount: 1 });
    await sleep(300);
    console.log(`PASS view-only ${JSON.stringify(vo)}`);
    ws.close();
    cleanup();
    process.exit(0);
    """#
}

// MARK: - Canned H.264

/// A short H.264 clip (ffmpeg testsrc, High profile, no B-frames, one IDR at the start) as AVCC access units.
struct CannedClip {
    let config: StreamConfig
    let frames: [(data: Data, key: Bool)]

    static func make(in dir: URL) throws -> CannedClip {
        let out = dir.appendingPathComponent("clip.h264")
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        ffmpeg.arguments = [
            "ffmpeg", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=640x360:rate=30",
            "-frames:v", "90", "-pix_fmt", "yuv420p", "-c:v", "libx264", "-profile:v", "high", "-tune", "zerolatency",
            "-bf", "0", "-g", "1000", "-x264-params", "aud=1:keyint=1000:scenecut=0", "-f", "h264", out.path,
        ]
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        guard ffmpeg.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        return try parse(Data(contentsOf: out), width: 640, height: 360)
    }

    static func parse(_ annexB: Data, width: Int, height: Int) throws -> CannedClip {
        let bytes = [UInt8](annexB)
        var nals: [[UInt8]] = []
        var i = 0, start = -1
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                if start >= 0 {
                    var end = i
                    while end > start, bytes[end - 1] == 0 { end -= 1 }
                    nals.append(Array(bytes[start..<end]))
                }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0, start < bytes.count { nals.append(Array(bytes[start...])) }

        var sps: [UInt8]?, pps: [UInt8]?
        var frames: [(Data, Bool)] = []
        var au: [[UInt8]] = []
        func flush() {
            let slices = au.filter { [1, 5].contains($0[0] & 0x1F) }
            guard !slices.isEmpty else { au = []; return }
            var d = Data()
            for n in au where (n[0] & 0x1F) != 9 {
                d.append(contentsOf: withUnsafeBytes(of: UInt32(n.count).bigEndian, Array.init))
                d.append(contentsOf: n)
            }
            frames.append((d, au.contains { $0[0] & 0x1F == 5 }))
            au = []
        }
        for n in nals where !n.isEmpty {
            let type = n[0] & 0x1F
            if type == 9 { flush() }
            if type == 7 { sps = n }
            if type == 8 { pps = n }
            au.append(n)
        }
        flush()
        guard let sps, let pps, sps.count >= 4, frames.first?.1 == true else { throw CocoaError(.fileReadCorruptFile) }
        var avcC: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1, UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)]
        avcC += sps
        avcC += [1, UInt8(pps.count >> 8), UInt8(pps.count & 0xFF)]
        avcC += pps
        let codec = String(format: "avc1.%02x%02x%02x", sps[1], sps[2], sps[3])
        return CannedClip(config: StreamConfig(codec: codec, width: width, height: height, description: Data(avcC)),
                          frames: frames.map { (data: $0.0, key: $0.1) })
    }
}

/// Plays the clip at 30 fps in a loop while subscribed; a keyframe request restarts it at the IDR.
final class CannedVideoSource: VideoSource, @unchecked Sendable {
    private let clip: CannedClip
    private let queue = DispatchQueue(label: "canned.video")
    private let lock = NSLock()
    private var handlers: [Int: @Sendable (VideoEvent) -> Void] = [:]
    private var nextID = 0
    private var index = 0
    private var timer: DispatchSourceTimer?

    init(clip: CannedClip) { self.clip = clip }

    func subscribe(_ handler: @escaping @Sendable (VideoEvent) -> Void) -> VideoSubscription {
        let id: Int = lock.withLock {
            nextID += 1
            handlers[nextID] = handler
            index = 0
            return nextID
        }
        queue.async { [clip] in
            handler(.state(.capturing))
            handler(.config(clip.config))
        }
        startTimer()
        return FakeSubscription { [weak self] in
            guard let self else { return }
            let empty = self.lock.withLock { self.handlers[id] = nil; return self.handlers.isEmpty }
            if empty { self.stop() }
        }
    }

    private func startTimer() {
        lock.withLock {
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + .milliseconds(33), repeating: .milliseconds(33))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    func stop() {
        lock.withLock {
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        let (hs, frame): ([@Sendable (VideoEvent) -> Void], (data: Data, key: Bool)) = lock.withLock {
            let f = clip.frames[index]
            index = (index + 1) % clip.frames.count
            return (Array(handlers.values), f)
        }
        let micros = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        for h in hs { h(.frame(EncodedFrame(data: frame.data, isKeyframe: frame.key, captureMicros: micros))) }
    }

    func requestKeyframe() { lock.withLock { index = 0 } }
    func setMaxWidth(_ width: Int?) {}
    var state: CaptureState { .capturing }
}
