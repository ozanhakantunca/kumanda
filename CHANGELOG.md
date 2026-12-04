# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.1.1] - 2026-12-04

First signed release: a DMG is attached to the GitHub release.

### Fixed

- Reading the output of `tailscale` can no longer stall when the machine is busy.
- Viewers get the "server stopping" close code when Kumanda quits.

## [0.1.0] - 2026-12-04

First working version.

### Added

- Screen streaming to the browser: ScreenCaptureKit capture with the cursor drawn in, hardware H.264 encoding, WebCodecs decoding over a WebSocket.
- Remote control: mouse, scroll, keyboard (by physical key code), Unicode text and a **Send text** field for long text and passwords.
- Phone and tablet client with direct touch: tap to click, drag, long press for right click, two-finger scroll, pinch to zoom locally, and a toolbar for Escape, Return, Tab and Command.
- Links that expire after 30 minutes, 1 hour, 8 hours (default) or never, view-only links, and revocation that disconnects viewers immediately.
- Access through `tailscale serve` only: loopback listener, Tailscale identity check, hashed tokens, `HttpOnly`/`Secure`/`SameSite=Strict` session cookie, WebSocket origin check.
- Menu bar app: Create Link with a QR code window, Revoke All Links, Set Up Tailscale, Permissions, Open at Login, and an icon that changes while someone is watching.
- `kumanda` command line for people and agents: `link`, `links`, `revoke`, `status`, `setup`, `open`, `login-item`, with stable exit codes and `--json` output.
- First-run window for the Screen Recording and Accessibility permissions and the Tailscale setup.
- Connection log at `~/Library/Logs/Kumanda/sessions.log` (no tokens, no typed input).
- English and Turkish interface.
- Build, self-signed signing, DMG, install and uninstall scripts.
