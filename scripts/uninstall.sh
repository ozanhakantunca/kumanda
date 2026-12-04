#!/bin/bash
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
usage() {
    cat <<'HELP'
Usage: scripts/uninstall.sh [--prefix <dir>] [--purge-config] [--reset-permissions] [--no-serve-remove]

Quit Kumanda, drop its tailscale serve entry (best effort: runs
"<app>/Contents/MacOS/Kumanda" setup --remove; failures are ignored), and remove
Kumanda.app plus CLI symlinks pointing into a Kumanda.app.
--no-serve-remove skips the tailscale serve step.
Default locations: /Applications and ~/Applications. --prefix selects one.
KUMANDA_CLI_BIN_DIR selects an additional CLI directory to check.
Dangling kumanda CLI links left by dragging the app to the Trash are removed too.
--purge-config also removes ~/.config/kumanda, ~/Library/Application Support/Kumanda
(links) and ~/Library/Logs/Kumanda. Otherwise they are preserved.
--reset-permissions runs: tccutil reset All io.github.ozanhakantunca.kumanda
  (clears the Screen Recording and Accessibility grants; without it they stay in
  System Settings > Privacy & Security).
The "Open at Login" entry is not removed by this script; turn it off in the Kumanda
menu first, or remove it under System Settings > General > Login Items & Extensions.
The login keychain is never modified. You may manually remove the
"Kumanda Self-Signed" signing identity in Keychain Access if no longer needed.
--help shows this help.
HELP
}
prefix=
purge=false
reset_permissions=false
serve_remove=true
while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix)
            [ "$#" -ge 2 ] && [ -n "$2" ] || kumanda_die '--prefix requires a directory.'
            prefix=$2; shift 2 ;;
        --purge-config) purge=true; shift ;;
        --reset-permissions) reset_permissions=true; shift ;;
        --no-serve-remove) serve_remove=false; shift ;;
        -h|--help) usage; exit 0 ;;
        *) kumanda_die "Unknown argument: $1 (see --help)." ;;
    esac
done
kumanda_require_macos
if [ -n "$prefix" ]; then
    [ -d "$prefix" ] || kumanda_die "Installation directory not found: $prefix"
    prefixes=("$(cd "$prefix" && pwd)")
else
    prefixes=(/Applications "$HOME/Applications")
fi
# Verify the bundle identity before removing anything.
for directory in "${prefixes[@]}"; do
    app="$directory/Kumanda.app"
    if [ -e "$app" ] || [ -L "$app" ]; then
        [ ! -L "$app" ] || kumanda_die "Refusing to remove symlinked app: $app"
        identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
        [ "$identifier" = io.github.ozanhakantunca.kumanda ] || kumanda_die "Unexpected bundle identity: $app"
    fi
done
if [ "$serve_remove" = true ]; then
    # Best effort, while the app is still running: `setup --remove` only drops our own
    # tailscale serve entry (port 7443 -> 127.0.0.1:47800). Bounded wait; failures are ignored.
    for directory in "${prefixes[@]}"; do
        binary="$directory/Kumanda.app/Contents/MacOS/Kumanda"
        [ -x "$binary" ] || continue
        printf 'Removing the tailscale serve entry (best effort)...\n'
        "$binary" setup --remove >/dev/null 2>&1 &
        setup_pid=$!
        for ((attempt = 0; attempt < 150; attempt++)); do
            kill -0 "$setup_pid" 2>/dev/null || break
            sleep 0.2
        done
        if kill -0 "$setup_pid" 2>/dev/null; then kill "$setup_pid" 2>/dev/null || true; fi
        wait "$setup_pid" 2>/dev/null || true
        break
    done
fi
kumanda_quit
removed=()
for directory in "${prefixes[@]}"; do
    app="$directory/Kumanda.app"
    for bin_dir in /usr/local/bin "$HOME/.local/bin" "${KUMANDA_CLI_BIN_DIR:-/usr/local/bin}"; do
        link="$bin_dir/kumanda"
        if [ -L "$link" ]; then
            case "$(readlink "$link")" in
                */Kumanda.app/Contents/MacOS/Kumanda) rm "$link"; removed+=("$link") ;;
            esac
        fi
    done
    if [ -d "$app" ]; then
        rm -rf "$app"
        removed+=("$app")
    fi
done
# Links left dangling when the app was removed by hand (e.g. dragged to the Trash).
for bin_dir in /usr/local/bin "$HOME/.local/bin" "${KUMANDA_CLI_BIN_DIR:-/usr/local/bin}"; do
    link="$bin_dir/kumanda"
    if [ -L "$link" ] && [ ! -e "$link" ]; then
        case "$(readlink "$link")" in
            */Kumanda.app/Contents/MacOS/Kumanda) rm "$link"; removed+=("$link (dangling)") ;;
        esac
    fi
done
if [ "$purge" = true ]; then
    for dir in "$HOME/.config/kumanda" "$HOME/Library/Application Support/Kumanda" "$HOME/Library/Logs/Kumanda"; do
        rm -rf "$dir"
        removed+=("$dir")
    done
fi
reset_done=false
if [ "$reset_permissions" = true ]; then
    if tccutil reset All io.github.ozanhakantunca.kumanda >/dev/null 2>&1; then
        reset_done=true
    else
        printf 'Warning: tccutil could not reset the permissions.\n' >&2
    fi
fi

printf '\nRemoved:\n'
if [ "${#removed[@]}" -eq 0 ]; then printf '  (nothing found)\n'; else printf '  %s\n' "${removed[@]}"; fi
printf 'Left in place:\n'
[ "$purge" = true ] || printf '  Settings, links and logs: ~/.config/kumanda, ~/Library/Application Support/Kumanda, ~/Library/Logs/Kumanda (use --purge-config to remove)\n'
[ "$reset_done" = true ] ||
    printf '  Screen Recording / Accessibility grants (use --reset-permissions, or remove Kumanda in System Settings > Privacy & Security)\n'
printf '  Open at Login entry, if enabled: remove it in System Settings > General > Login Items & Extensions\n'
printf '  "Kumanda Self-Signed" signing identity (remove in Keychain Access if no longer needed)\n'
