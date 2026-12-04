# Architecture

Kumanda is one SwiftPM package that builds one binary. Started by LaunchServices it is the menu bar
app; started with arguments it is the `kumanda` command line client.

```
 viewing device (browser)                        Mac
 ────────────────────────                        ───────────────────────────────────────────────
 index.html + app.js        HTTPS / WSS          tailscale serve :7443  (tailnet only, valid cert,
 WebCodecs VideoDecoder  ◄──────────────────────►   adds Tailscale-User-Login)
 canvas, touch.js                                        │ http://127.0.0.1:47800
                                                         ▼
                                                 KumandaServer (Hummingbird)
                                                   ├─ links → session cookie → /ws
                                                   ├─ VideoSource ◄─ ScreenCaptureKit → VideoToolbox H.264
                                                   └─ InputSink   ─► CGEvent (mouse, keys, text)
                                                 ControlPlane ◄── Unix socket ── `kumanda` CLI
```

## Targets

| Target | Path | Contents |
|---|---|---|
| `KumandaCore` | `Sources/Core` | Pure logic, Foundation only: links and tokens, settings, TTLs, key code map, CLI parsing and rendering, the control protocol, the wire protocol, Tailscale JSON parsing, H.264/AVCC helpers. |
| `KumandaSystem` | `Sources/System` | macOS integration: display geometry, ScreenCaptureKit capture, VideoToolbox encoder, video fan-out, CGEvent input, permissions, the Tailscale CLI bridge. |
| `KumandaServer` | `Sources/Server` | HTTP and WebSocket server (Hummingbird 2), sessions, the viewer hub, and the embedded web client in `Sources/Server/Web`. |
| `Kumanda` | `Sources/App` | Menu bar app, onboarding, link window, `ControlPlane`, streaming runtime, CLI client and socket server. |

Logic that can be tested without a screen lives in `KumandaCore`. Tests use Swift Testing.

## Links and sessions

- `kumanda link` or **Create Link** asks `ControlPlane` for a link. It checks the permissions and that
  `tailscale serve` points at Kumanda, then creates a 128-bit random token. Only its SHA-256 hash and
  an 8-character public id are stored, in `~/Library/Application Support/Kumanda/links.json` (mode 0600).
- The URL is `https://<MagicDNS name>:7443/l/<token>`. `GET /l/<token>` validates the token, creates a
  server-side session and sets `kumanda_session` (`HttpOnly; Secure; SameSite=Strict`, lifetime up to
  the link's expiry), then redirects to `/`.
- Every route except `/healthz` requires the `Tailscale-User-Login` header that `tailscale serve`
  adds (and strips from client requests), and the login must be allowed: `allowedLogins` from the
  config, or the tailnet owner.
- `/ws` also requires a valid session and an `Origin` equal to `https://<Host>`.
- Every 5 seconds, and immediately on revocation, sessions whose link is no longer valid are closed
  with code 4001.
- Tokens, cookies, session ids and input content are never logged.

## Video and input

- **Capture:** ScreenCaptureKit, NV12, up to 30 fps, cursor drawn in (`showsCursor`).
- **Encode:** VideoToolbox H.264 High profile, real time, no frame reordering, about 8 Mbps cap,
  keyframes on demand. One encoder feeds all viewers; a viewer that falls behind skips to the next
  keyframe.
- **Decode:** the browser's WebCodecs `VideoDecoder`, drawn to a canvas.
- **Input:** pointer, wheel and key events are posted with CGEvent. Keys travel as
  `KeyboardEvent.code` and are mapped to macOS virtual key codes; text is typed with
  `CGEventKeyboardSetUnicodeString`. Input from view-only sessions is dropped on the server. Held
  buttons and keys are released when a viewer disconnects.

## Wire protocol (`/ws`, binary messages)

The first byte is the message type.

| Byte | Direction | Name | Layout after the type byte |
|---|---|---|---|
| 0x01 | server → client | config | JSON `{"codec","width","height","description":"<base64 avcC>"}` |
| 0x02 | server → client | frame | `u8 flags` (bit 0: keyframe) · `u64 captureMicros` · AVCC payload |
| 0x10 | server → client | status | JSON `{"capture","expiresAt","input","mode","viewers"}`, every 2 s and on change |
| 0x42 | server → client | pong | `u64 clientT0` · `u64 serverMicros` |
| 0x20 | client → server | pointer | `u16 x` · `u16 y` · `u8 buttons` |
| 0x21 | client → server | wheel | `i16 dx` · `i16 dy` |
| 0x22 | client → server | key | `u8 flags` · `u8 modifiers` · `u8 len` · ASCII `KeyboardEvent.code` |
| 0x23 | client → server | text | UTF-8, at most 4096 bytes |
| 0x30 | client → server | keyframe request | empty; at most one per 250 ms |
| 0x31 | client → server | max width | `u16` (0 = native) |
| 0x40 | client → server | stats | JSON, debug log only |
| 0x41 | client → server | ping | `u64 clientT0` |

Integers are big-endian. Close codes: 4001 link expired or revoked (no retry), 4003 forbidden,
1001 server stopping.

## Command line and control socket

The CLI talks to the running app over a Unix socket at `$(getconf DARWIN_USER_TEMP_DIR)kumanda.sock`.
Each message is a 4-byte big-endian length followed by JSON; one request, one response. Both sides
check that the peer is the same user and the same signed Kumanda binary. If the app is not running,
the CLI starts it with `open -g` and waits up to 10 seconds.

## Opt-in tests

- `KUMANDA_LIVE_CAPTURE=1 swift test`: real ScreenCaptureKit capture (needs Screen Recording).
- `KUMANDA_BROWSER_SMOKE=1 swift test`: the server and the real web client in Playwright's
  `chrome-headless-shell`.
