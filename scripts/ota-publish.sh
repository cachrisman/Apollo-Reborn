#!/bin/bash
set -euo pipefail

# Publish an already-injected Apollo IPA (e.g. packages/<name>.ipa from
# build-ipa.sh) for over-the-air install on your own devices over Tailscale.
#
# Why: iOS installs apps from a web page via an itms-services:// manifest link,
# which needs an HTTPS URL with a trusted certificate. `tailscale serve` provides
# exactly that (a real cert for this machine's MagicDNS name), so a phone on the
# tailnet can tap a link instead of cabling in for every test build.
#
# Pipeline: rebrand-ipa.sh (bundle id) -> resign-ipa-codesign.sh (your dev
# identity + profile) -> <out-dir>/<name>.ipa + <name>.plist manifest, plus an
# index.html listing every manifest in the out dir.
#
# Notes / limits:
#   - The page is TAILNET-ONLY. This script never uses `tailscale funnel`.
#   - The phone needs Tailscale connected to open the page and download the IPA.
#   - The phone's UDID must be in the development provisioning profile, or the
#     install fails.
#   - App Groups cannot be provisioned: group.com.christianselig.apollo is owned
#     by Apollo's original team, so Apple refuses it for other teams. The app
#     runs without a working App Group (see rebrand-ipa.sh for the consequences).
#   - --profile must be a wildcard (TEAMID.*) development profile: the same profile
#     signs the app and every extension, so an explicit App ID profile won't do.
#   - Tailscale on macOS cannot serve a folder directly, so --serve runs a small
#     loopback-only python http.server over <out-dir> and points
#     `tailscale serve` at it under the /ota path. --stop undoes both.
#   - --version overrides CFBundleShortVersionString (like Sideloadly) so it shows
#     in Apollo's About screen; Apollo Reborn's update checker reads only the
#     leading digits of each dot component, so '4.0.1-build7' compares equal to
#     4.0.1 (src/ApolloUpdateManifest.m ApolloUpdateVersionComponents).

usage() {
    echo "Usage: $0 --ipa <input.ipa> --identity <signing-identity> --profile <p.mobileprovision> --bundle-id <id> [options]"
    echo "       $0 --stop [--out-dir <dir>] [--port <n>]"
    echo ""
    echo "  --ipa <file>          injected Apollo IPA to publish (required)"
    echo "  --identity <id>       codesign identity, as resign-ipa-codesign.sh takes (required)"
    echo "  --profile <file>      development .mobileprovision (required)"
    echo "  --bundle-id <id>      bundle id to install as (required), e.g. com.example.ApolloReborn"
    echo "  --name <name>         file/manifest name; default: derived from the IPA basename"
    echo "  --version <string>    override CFBundleShortVersionString (e.g. 4.0.1-build7); --name then"
    echo "                        defaults to <ipa basename>-<version>"
    echo "  --title <title>      title shown on the install page; default: the name"
    echo "  --out-dir <dir>       default: \$HOME/.apollo-ota"
    echo "  --base-url <url>      default: https://<Tailscale MagicDNS name>/ota"
    echo "  --serve               start the local server (if needed) and 'tailscale serve' /ota"
    echo "  --port <n>            local server port for --serve (default: 8765)"
    echo "  --stop                stop the server and remove the /ota tailscale serve mapping"
}

IPA=""; IDENTITY=""; PROFILE=""; BUNDLE_ID=""
NAME=""; VERSION_OVERRIDE=""; TITLE=""; OUT_DIR="$HOME/.apollo-ota"; BASE_URL=""
SERVE=0; STOP=0; PORT=8765

need_val() { [[ $# -ge 2 ]] || { echo "Error: $1 needs a value"; usage; exit 1; }; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --ipa) need_val "$@"; IPA="$2"; shift 2 ;;
        --identity) need_val "$@"; IDENTITY="$2"; shift 2 ;;
        --profile) need_val "$@"; PROFILE="$2"; shift 2 ;;
        --bundle-id) need_val "$@"; BUNDLE_ID="$2"; shift 2 ;;
        --name) need_val "$@"; NAME="$2"; shift 2 ;;
        --version) need_val "$@"; VERSION_OVERRIDE="$2"; shift 2 ;;
        --title) need_val "$@"; TITLE="$2"; shift 2 ;;
        --out-dir) need_val "$@"; OUT_DIR="$2"; shift 2 ;;
        --base-url) need_val "$@"; BASE_URL="$2"; shift 2 ;;
        --port) need_val "$@"; PORT="$2"; shift 2 ;;
        --serve) SERVE=1; shift ;;
        --stop) STOP=1; shift ;;
        *) echo "Unknown argument: $1"; usage; exit 1 ;;
    esac
done

case "$OUT_DIR" in /*) : ;; *) OUT_DIR="$PWD/$OUT_DIR" ;; esac
# The port goes into commands and a regex, so it must be a plain port number.
[[ "$PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || { echo "Error: --port must be a number from 1 to 65535"; exit 1; }
PORT=$((10#$PORT))
PIDFILE="$OUT_DIR/.server.pid"
PORTFILE="$OUT_DIR/.server.port"

# True when <pid> is alive and is this script's own http.server over $OUT_DIR
# (guards against a recycled pid or an unrelated process holding the port).
# With a second argument, the server must also be the one on that port.
is_our_server() {
    local pid="$1" port="${2:-}" cmd
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null || return 1
    cmd="$(ps -o command= -p "$pid" 2>/dev/null)" || return 1
    [[ "$cmd" == *http.server* && "$cmd" == *" --directory $OUT_DIR" ]] || return 1
    [[ -z "$port" || "$cmd" == *"http.server $port "* ]]
}

# --stop: tear down the server and the tailscale mapping, then exit.
if [[ $STOP -eq 1 ]]; then
    # Without a pid file there is nothing of ours to stop; leave tailscale alone
    # so a manually configured /ota route is never removed.
    if [[ ! -f "$PIDFILE" ]]; then
        echo "No server pid file at $PIDFILE; nothing of ours to stop"
        exit 0
    fi
    # The server may have been started with a custom --port; prefer the recorded one.
    stop_port="$PORT"
    if [[ -f "$PORTFILE" ]]; then
        recorded_port="$(cat "$PORTFILE" 2>/dev/null || true)"
        if [[ "$recorded_port" =~ ^[0-9]{1,5}$ ]]; then
            stop_port=$((10#$recorded_port))
        fi
    fi
    pid="$(cat "$PIDFILE")"
    if is_our_server "$pid" "$stop_port"; then
        kill "$pid" && echo "Stopped server (pid $pid)"
    else
        echo "pid file $PIDFILE is stale (pid '$pid' is not our http.server on port $stop_port); removing it"
    fi
    rm -f "$PIDFILE" "$PORTFILE"
    # Only remove the /ota route if it proxies to the port we served on.
    if tailscale serve status 2>/dev/null | grep -Eq "/ota[[:space:]]+proxy[[:space:]]+http://127\.0\.0\.1:$stop_port/?([[:space:]]|\$)"; then
        tailscale serve --https=443 --set-path /ota off || echo "Warning: could not remove tailscale serve /ota mapping"
    else
        echo "tailscale serve /ota route does not proxy to http://127.0.0.1:$stop_port; left it alone"
    fi
    exit 0
fi

[[ -n "$IPA" && -n "$IDENTITY" && -n "$PROFILE" ]] || { echo "Error: --ipa, --identity and --profile are required"; usage; exit 1; }
[[ -n "$BUNDLE_ID" ]] || { echo "Error: --bundle-id is required (an identifier your team owns, e.g. com.example.ApolloReborn)"; usage; exit 1; }
[[ -f "$IPA" ]] || { echo "Error: IPA not found: $IPA"; exit 1; }
[[ -f "$PROFILE" ]] || { echo "Error: profile not found: $PROFILE"; exit 1; }
case "$IPA" in /*) : ;; *) IPA="$PWD/$IPA" ;; esac
case "$PROFILE" in /*) : ;; *) PROFILE="$PWD/$PROFILE" ;; esac

# The embedded profile signs the app and every extension, so it must be a
# wildcard App ID profile (TEAMID.*).
profile_plist="$(mktemp)"
security cms -D -i "$PROFILE" > "$profile_plist" 2>/dev/null || { rm -f "$profile_plist"; echo "Error: could not decode profile: $PROFILE"; exit 1; }
app_id="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$profile_plist" 2>/dev/null || true)"
rm -f "$profile_plist"
if [[ ! "$app_id" =~ ^[A-Z0-9]{10}\.\*$ ]]; then
    echo "Error: a wildcard (TEAMID.*) development profile is required because the extensions are signed with the same profile."
    echo "       This profile's application-identifier is '${app_id:-<unreadable>}'; an explicit App ID profile (e.g. for Push) cannot cover the $BUNDLE_ID.<extension> ids."
    exit 1
fi

if [[ -z "$NAME" ]]; then
    NAME="$(basename "$IPA" .ipa)"
    [[ -z "$VERSION_OVERRIDE" ]] || NAME="$NAME-$VERSION_OVERRIDE"
    # Names end up in URLs: replace anything outside A-Za-z0-9._- .
    NAME="$(printf '%s' "$NAME" | LC_ALL=C sed 's/[^A-Za-z0-9._-]/-/g')"
elif [[ ! "$NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Error: --name may only contain A-Z a-z 0-9 . _ - (got '$NAME')"
    exit 1
fi
[[ -n "$TITLE" ]] || TITLE="$NAME"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for tool in unzip /usr/libexec/PlistBuddy python3; do
    command -v "$tool" >/dev/null 2>&1 || [[ -x "$tool" ]] || { echo "Error: missing tool: $tool"; exit 1; }
done

# Default base URL from this machine's MagicDNS name (trailing dot stripped).
if [[ -z "$BASE_URL" ]]; then
    command -v tailscale >/dev/null 2>&1 || { echo "Error: tailscale not found; pass --base-url"; exit 1; }
    dns="$(tailscale status --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"])')"
    dns="${dns%.}"
    [[ -n "$dns" ]] || { echo "Error: could not read Tailscale DNS name; pass --base-url"; exit 1; }
    BASE_URL="https://$dns/ota"
fi
BASE_URL="${BASE_URL%/}"

mkdir -p "$OUT_DIR"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT

# (a) rebrand, (b) re-sign.
"$SCRIPT_DIR/rebrand-ipa.sh" "$IPA" "$BUNDLE_ID" -o "$work/rebranded.ipa"
resign_input="$work/rebranded.ipa"

# Optional version override: stamp CFBundleShortVersionString into the app and
# every appex, then re-zip (symlinks preserved) as the resign input. CFBundleVersion
# is left untouched.
if [[ -n "$VERSION_OVERRIDE" ]]; then
    command -v zip >/dev/null 2>&1 || { echo "Error: missing tool: zip"; exit 1; }
    mkdir -p "$work/v"
    unzip -q -o "$work/rebranded.ipa" -d "$work/v"
    for plist in "$work"/v/Payload/*.app/Info.plist "$work"/v/Payload/*.app/PlugIns/*.appex/Info.plist; do
        [[ -f "$plist" ]] || continue
        /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION_OVERRIDE" "$plist" 2>/dev/null \
            || /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $VERSION_OVERRIDE" "$plist"
    done
    (cd "$work/v" && zip -qry "$work/versioned.ipa" Payload)
    resign_input="$work/versioned.ipa"
fi

"$SCRIPT_DIR/resign-ipa-codesign.sh" "$resign_input" "$IDENTITY" --profile "$PROFILE" -o "$OUT_DIR/$NAME.ipa"

# (c) version from the signed IPA.
mkdir -p "$work/x"
unzip -q -o "$OUT_DIR/$NAME.ipa" 'Payload/*.app/Info.plist' -d "$work/x"
info="$(find "$work/x/Payload" -maxdepth 2 -name Info.plist -print -quit)"
[[ -n "$info" ]] || { echo "Error: no Info.plist in signed IPA"; exit 1; }
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")"

# XML/HTML-escape for values interpolated into the manifest and index page.
esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

# (d) itms-services manifest.
cat > "$OUT_DIR/$NAME.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>items</key>
    <array>
        <dict>
            <key>assets</key>
            <array>
                <dict>
                    <key>kind</key>
                    <string>software-package</string>
                    <key>url</key>
                    <string>$(esc "$BASE_URL/$NAME.ipa")</string>
                </dict>
            </array>
            <key>metadata</key>
            <dict>
                <key>bundle-identifier</key>
                <string>$(esc "$BUNDLE_ID")</string>
                <key>bundle-version</key>
                <string>$(esc "$VERSION")</string>
                <key>kind</key>
                <string>software</string>
                <key>title</key>
                <string>$(esc "$TITLE")</string>
            </dict>
        </dict>
    </array>
</dict>
</plist>
EOF

# index.html: one install link per manifest in the out dir.
{
    cat <<'EOF'
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Apollo OTA</title>
</head>
<body>
<h1>Apollo OTA</h1>
<ul>
EOF
    for m in "$OUT_DIR"/*.plist; do
        [[ -e "$m" ]] || continue
        n="$(basename "$m" .plist)"
        printf '<li><a href="itms-services://?action=download-manifest&amp;url=%s/%s.plist">%s</a></li>\n' \
            "$(esc "$BASE_URL")" "$(esc "$n")" "$(esc "$n")"
    done
    echo '</ul>'
    echo '</body>'
    echo '</html>'
} > "$OUT_DIR/index.html"

# Serving: loopback http.server + tailnet-only `tailscale serve`.
if [[ $SERVE -eq 1 ]]; then
    # Never overwrite an /ota route we don't own: it must proxy to our port (or not exist).
    serve_status="$(tailscale serve status 2>/dev/null || true)"
    if grep -Eq "/ota([[:space:]]|\$)" <<< "$serve_status" \
        && ! grep -Eq "/ota[[:space:]]+proxy[[:space:]]+http://127\.0\.0\.1:$PORT/?([[:space:]]|\$)" <<< "$serve_status"; then
        echo "Error: a tailscale serve /ota route this script does not own already exists (it does not proxy to http://127.0.0.1:$PORT)."
        echo "Remove it by hand with: tailscale serve --https=443 --set-path /ota off"
        exit 1
    fi
    if (lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1); then
        # Reuse only our own server; never point tailscale serve at a foreign listener.
        existing_pid=""
        [[ ! -f "$PIDFILE" ]] || existing_pid="$(cat "$PIDFILE")"
        if is_our_server "$existing_pid" "$PORT"; then
            echo "Reusing our server on port $PORT (pid $existing_pid)"
            echo "$PORT" > "$PORTFILE"
        else
            echo "Error: another process listens on port $PORT; pick another --port"
            exit 1
        fi
    else
        nohup python3 -I -m http.server "$PORT" --bind 127.0.0.1 --directory "$OUT_DIR" >/dev/null 2>&1 &
        new_pid=$!
        echo "$new_pid" > "$PIDFILE"
        echo "$PORT" > "$PORTFILE"
        # Confirm the server really owns the port before pointing tailscale serve at it.
        owns_port=0
        for _ in {1..15}; do
            if is_our_server "$new_pid" "$PORT" \
                && lsof -nP -t -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | grep -qx "$new_pid"; then
                owns_port=1
                break
            fi
            sleep 0.2
        done
        if [[ $owns_port -ne 1 ]]; then
            kill -0 "$new_pid" 2>/dev/null && kill "$new_pid" 2>/dev/null
            rm -f "$PIDFILE" "$PORTFILE"
            echo "Error: server failed to start on port $PORT"
            exit 1
        fi
        echo "Started server on 127.0.0.1:$PORT (pid $new_pid)"
    fi
    tailscale serve --bg --set-path /ota "http://127.0.0.1:$PORT"
fi

echo "Published $NAME $VERSION"
echo "Page URL: $BASE_URL/"
