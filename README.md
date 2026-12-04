<p align="center">
  <img src="Resources/AppIcon/Kumanda.png" width="128" alt="Kumanda icon">
</p>

<h1 align="center">Kumanda</h1>

<p align="center">
  See and control your Mac from any device on your Tailscale network by opening a link.
  <br>
  <a href="README.tr.md">Türkçe</a>
</p>

---

Kumanda ("remote control" in Turkish) is a free, open-source menu bar app for macOS. It streams the
Mac's screen to a browser and takes mouse, keyboard and touch input back. Create a link from the menu
bar, or let a script or an AI agent run `kumanda link`, then open it on a phone, tablet or computer on
the same tailnet. Nothing to install on the viewing device, no VNC client, no port forwarding, no account.

- **The cursor is always visible**, and touch works the way you expect: tap where you want to click.
- **Low latency**: hardware H.264 in the browser (WebCodecs), typically 10–20 ms on a local network.
- **Tailnet only**, with expiring and revocable links.

> **Status: 0.1.1.** Used every day on a headless Mac mini. Download the DMG from
> [Releases](https://github.com/ozanhakantunca/kumanda/releases/latest), or build from source with the
> steps below.

## Requirements

- macOS 14 Sonoma or later
- Xcode Command Line Tools with Swift 6.2 or later (Xcode 26): `xcode-select --install`
- [Tailscale](https://tailscale.com) on the Mac and on the viewing device, with **MagicDNS** and
  **HTTPS certificates** turned on for your tailnet (Tailscale admin console → DNS)
- A browser with WebCodecs on the viewing device: current Safari, Chrome, Edge or Firefox

## Install

### 1. Install

**From the DMG:** download `Kumanda-<version>.dmg` from
[Releases](https://github.com/ozanhakantunca/kumanda/releases/latest), check it against the `.sha256`
file next to it, and drag Kumanda to Applications. The app is self-signed, not notarized, so open it the
first time with right-click → **Open** (or System Settings → Privacy & Security → **Open Anyway**).
For the `kumanda` command:

```sh
mkdir -p ~/.local/bin
ln -s /Applications/Kumanda.app/Contents/MacOS/Kumanda ~/.local/bin/kumanda
```

Every release is signed with the same certificate, so the permissions stay when you update.

**From source:**

```sh
git clone https://github.com/ozanhakantunca/kumanda.git
cd kumanda
scripts/create-signing-cert.sh --export-p12 ~/kumanda-signing.p12   # once: creates the "Kumanda Self-Signed" identity
scripts/install.sh --with-cli       # builds, signs, installs /Applications/Kumanda.app and the `kumanda` command
```

`create-signing-cert.sh` asks for your login keychain password once, so that `codesign` can use the
new key without a prompt; the password is not stored. `--export-p12` saves a backup of the
certificate and its key (the export password is printed once). Keep both somewhere safe, and never
commit them.

Why a certificate? macOS ties the Screen Recording and Accessibility permissions to the app's code
signature. Signing every build with the same certificate keeps those permissions when you update.
Without it the build is signed ad hoc and macOS asks for both permissions again after every update.

`--with-cli` links `kumanda` into `/usr/local/bin` if it is writable, otherwise into `~/.local/bin`.
If the installer says that directory is not on your `PATH`, add it, for example in `~/.zshrc`:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

### 2. Grant the two permissions

Kumanda appears in the menu bar and opens a setup window on first launch (later: menu →
**Permissions…**, or `kumanda open`).

1. **Screen Recording**, to capture the screen. Turn on Kumanda in System Settings → Privacy &
   Security → Screen & System Audio Recording. If macOS offers **Quit & Reopen**, accept it.
2. **Accessibility**, to move the mouse and type for you. Turn on Kumanda in System Settings →
   Privacy & Security → Accessibility.

Kumanda never grants or changes these permissions itself.

### 3. Connect it to Tailscale

```sh
kumanda setup
```

This runs `tailscale serve` for port 7443, tailnet only (never Funnel), and touches no other serve
entry. The menu item **Set Up Tailscale…** does the same.

### 4. Start at login (recommended)

```sh
kumanda login-item on
```

or menu → **Open at Login**. Without it, links stop working after the Mac restarts until you open
Kumanda again.

### 5. Check

```sh
kumanda status        # exits 0 when everything is ready
```

## Use it

**From the menu bar:** **Create Link** → pick 30 minutes, 1 hour, 8 hours (default) or Permanent.
The link is copied to the clipboard and a window shows it with a QR code. Hold **Option** in that menu
for a view-only link.

**From the command line:**

```sh
kumanda link                       # control link, default lifetime (8 hours)
kumanda link --ttl 1h              # 30m | 1h | 8h | permanent
kumanda link --view-only           # can watch, cannot control
kumanda links                      # active links and their ids
kumanda revoke <id>                # or: kumanda revoke --all
```

`kumanda link` prints only the URL, which looks like `https://example-mac.tail0000.ts.net:7443/l/<token>`.
It starts the app if it is not running.

**On the viewing device**, open the link:

| On a phone or tablet | Does |
|---|---|
| Tap | Left click exactly there (tap twice for a double click) |
| Press and drag | Drag with the button held |
| Long press | Right click |
| Two-finger drag | Scroll on the Mac (pans instead when zoomed in) |
| Pinch | Zoom the view on your device only |

The toolbar has a keyboard button, Escape, Return, Tab, a Command key for the next key press, a
**Send text** field for long text and passwords, and **Fit** to reset the zoom. With a mouse and
keyboard, everything works as on the Mac itself.

The menu bar icon changes while someone is connected. Connections are logged, without tokens or
anything typed, to `~/Library/Logs/Kumanda/sessions.log`.

### For AI agents and scripts

Tell your agent something like: *"When I ask for a screen link, run `kumanda link` on the Mac and send
me the URL it prints."* From another machine: `ssh <user>@<mac> kumanda link`. Exit codes make
failures easy to handle:

| Code | Meaning |
|---|---|
| 0 | OK |
| 1 | Failed (message on stderr) |
| 2 | Kumanda could not be started |
| 3 | A macOS permission is missing (a person has to turn it on) |
| 4 | Tailscale is missing or not set up (`kumanda setup`) |
| 64 | Usage error |

Results go to stdout, messages to stderr. `--json` is available for `link`, `links` and `status`.

## Security

- The app listens on `127.0.0.1:47800` only. `tailscale serve` is the only way in, so only devices on
  your tailnet can reach it, over HTTPS with a valid certificate.
- A link carries a random 128-bit token. Kumanda stores only its SHA-256 hash. Opening the link swaps
  it for an `HttpOnly`, `Secure`, `SameSite=Strict` session cookie.
- Only your own Tailscale login is allowed by default (`allowedLogins` in
  `~/.config/kumanda/config.json` widens it). Expired or revoked links disconnect immediately.

See [SECURITY.md](SECURITY.md) to report a problem.

## Update

```sh
cd kumanda
git pull
scripts/install.sh --with-cli
```

The permissions stay, because the build is signed with the same certificate.

## Uninstall

```sh
scripts/uninstall.sh                 # quits Kumanda, removes its tailscale serve entry, the app and the CLI link
scripts/uninstall.sh --purge-config  # also removes settings, links and logs
```

`--reset-permissions` also clears the two permissions. The "Kumanda Self-Signed" certificate stays in
Keychain Access until you delete it.

## Troubleshooting

- **`kumanda: command not found`**: `~/.local/bin` is not on your `PATH` (see step 1), or call
  `~/.local/bin/kumanda` directly.
- **Exit code 3**: open `kumanda open` and turn on the missing permission.
- **Exit code 4**: run `kumanda setup`. If it says HTTPS is disabled, turn on HTTPS certificates in
  the Tailscale admin console.
- **"This app is damaged" or "cannot be opened"** for a copy someone else built: the app is
  self-signed and not notarized. Run `xattr -dr com.apple.quarantine /Applications/Kumanda.app`, or
  use System Settings → Privacy & Security → **Open Anyway**.
- **Logs**: `log stream --predicate 'subsystem == "io.github.ozanhakantunca.kumanda"'`.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Run the tests with `swift test`.

## License

GPL-3.0-only. See [LICENSE](LICENSE).
