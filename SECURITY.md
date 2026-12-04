# Security policy

## Supported versions

Only the latest release on [GitHub Releases](https://github.com/ozanhakantunca/kumanda/releases) receives security fixes.

## Reporting a vulnerability

Please report privately, not in a public issue: open the repository's **Security** tab and choose
[**Report a vulnerability**](https://github.com/ozanhakantunca/kumanda/security/advisories/new).

Include the Kumanda and macOS versions, what you observed, steps that reproduce it, and what an
attacker could gain.

## Scope

Kumanda shows your screen and injects mouse and keyboard input, so it holds Screen Recording and
Accessibility permissions. In scope:

- anything that lets someone without a valid link see the screen or send input, including token
  guessing, link reuse after expiry or revocation, and the server listening on anything other than
  `127.0.0.1`;
- anything that lets another process or user abuse the app's permissions or control it (for
  example through the command-line socket or the link store);
- leaking tokens through logs, URLs or files;
- tampering with the release DMG or build pipeline.

Not in scope: a link that its owner shared with someone else, access by other devices on the
user's own tailnet that the tailnet's access rules allow, and the lack of Apple notarization (the
app is signed with a self-signed certificate, as documented in the README).

## What to expect

Kumanda is maintained by one person. You should get an acknowledgement within about a week, and a
fix or a clear explanation as soon as possible. Reporters are credited in the release notes unless
they prefer otherwise.
