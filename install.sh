#!/bin/bash
# Installs the lidwake CLI, its sudoers rule, a login-time safety LaunchAgent,
# and — if Xcode command line tools are present — the remote control server
# (lidwaked + web UI) and the LidWake menu bar app.
#   RELAY_URL=https://x.onrender.com bash install.sh   permanent, end-to-end encrypted link via your relay
#   PUBLIC=tailscale bash install.sh  stable https://<mac>.ts.net address via Tailscale Funnel
#   PUBLIC=cloudflare bash install.sh quick tunnel (no account; address changes on restart)
#   PUBLIC=off bash install.sh        web page on the local network only
#   REMOTE=0 bash install.sh          skips the remote control server
#   LIDWAKE_UPDATE=1 bash install.sh  quiet reinstall for updates (no browser, keeps your settings)
# Default: the relay (RELAY_URL, else DEFAULT_RELAY_URL in ./lidwake, the hosted one); Cloudflare if neither is set.
set -euo pipefail
cd "$(dirname "$0")"

USER_NAME=$(id -un)
UID_NUM=$(id -u)
BIN=/usr/local/bin
SHARE=/usr/local/share/lidwake
AGENTS="$HOME/Library/LaunchAgents"
APP="$HOME/Applications/LidWake.app"
STATE="$HOME/Library/Application Support/LidWake"
TARGET="$(uname -m)-apple-macos13.0"
UPDATE=${LIDWAKE_UPDATE:-0}
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

# Builds Swift into $BUILD; on failure says why and returns 1, so an install that's already
# there keeps working instead of being removed before a broken build.
swift_build() {  # swift_build OUTPUT SOURCES... (extra swiftc flags via SWIFT_FLAGS)
  local out=$1 log="$BUILD/swiftc.log"; shift
  if swiftc -O ${SWIFT_FLAGS:-} -target "$TARGET" -o "$out" "$@" 2>"$log"; then return 0; fi
  echo "! couldn't build $(basename "$out"):"
  grep -m5 'error:' "$log" | sed 's/^/    /'
  if grep -q "redefinition of module 'SwiftBridging'" "$log"; then
    echo "  Your Command Line Tools have a stale modulemap. Fix it, then re-run this script:"
    echo "    sudo rm /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap"
  fi
  return 1
}

load_agent() {  # load_agent LABEL PROGRAM ARGS... — (re)install a LaunchAgent
  local label=$1 plist="$AGENTS/$1.plist" keepalive=$2 args=""
  shift 2
  for a in "$@"; do args="$args<string>$a</string>"; done
  cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array>$args</array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><$keepalive/>
  <key>StandardErrorPath</key><string>$STATE/$label.log</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$UID_NUM" "$plist" 2>/dev/null || true
  launchctl bootstrap "gui/$UID_NUM" "$plist"
}

install_cloudflared() {  # for the zero-setup public tunnel
  local arch tmpd
  for c in cloudflared /opt/homebrew/bin/cloudflared /usr/local/bin/cloudflared; do
    command -v "$c" >/dev/null 2>&1 && return 0
  done
  echo "→ Installing cloudflared (Cloudflare's tunnel client)"
  if command -v brew >/dev/null 2>&1; then
    brew install cloudflared
  else
    arch=$(uname -m); [ "$arch" = x86_64 ] && arch=amd64
    tmpd=$(mktemp -d)
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-$arch.tgz" \
      | tar -xz -C "$tmpd" && sudo install -m 755 "$tmpd/cloudflared" "$BIN/cloudflared"
    local ok=$?
    rm -rf "$tmpd"
    return $ok
  fi
}

mkdir -p "$AGENTS" "$STATE"

echo "→ Installing CLI to $BIN/lidwake (you may be asked for your password)"
sudo mkdir -p "$BIN" "$SHARE"
sudo install -m 755 lidwake "$BIN/lidwake"

echo "→ Allowing $USER_NAME to toggle clamshell sleep without a password"
tmp=$(mktemp)
cat >"$tmp" <<EOF
# Installed by LidWake. Only these exact commands are allowed.
$USER_NAME ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1, /sbin/shutdown -h now
EOF
sudo visudo -cf "$tmp" >/dev/null
sudo install -m 440 -o root -g wheel "$tmp" /etc/sudoers.d/lidwake
rm -f "$tmp"

echo "→ Installing login safety check (re-enables sleep if a session died)"
load_agent com.lidwake.recover false "$BIN/lidwake" recover

if ! command -v swiftc >/dev/null 2>&1; then
  echo "! swiftc not found — skipped the remote server and menu bar app."
  echo "  Run 'xcode-select --install' and re-run this script to get them. The CLI works without them."
else
  if [ "${REMOTE:-1}" != 0 ]; then
    echo "→ Building remote control server (lidwaked)"
    if swift_build "$BUILD/lidwaked" remote/main.swift; then
      sudo install -m 755 "$BUILD/lidwaked" "$BIN/lidwaked"
    elif [ -x "$BIN/lidwaked" ]; then echo "  keeping the lidwaked that's already installed"
    fi
    sudo install -m 644 remote/index.html "$SHARE/index.html"
    "$BIN/lidwake" remote --url >/dev/null   # creates the access token
    [ -x "$BIN/lidwaked" ] && load_agent com.lidwake.remote true "$BIN/lidwaked"

    # On a reinstall, keep the mode and relay you chose (e.g. tailscale) unless told otherwise.
    current_mode=$(sed -n 's/^PUBLIC=//p' "$STATE/config" 2>/dev/null | tail -1)
    current_relay=$(sed -n 's/^RELAY_URL=//p' "$STATE/config" 2>/dev/null | tail -1)
    relay_url=${RELAY_URL:-${current_relay:-$(sed -n 's/^DEFAULT_RELAY_URL="\(.*\)"$/\1/p' lidwake)}}
    if [ -n "${PUBLIC:-}" ]; then public_mode=$PUBLIC
    elif [ -n "$current_mode" ]; then public_mode=$current_mode
    elif [ -n "$relay_url" ]; then public_mode=relay
    else public_mode=cloudflare
    fi
    if [ "$public_mode" = cloudflare ] && ! install_cloudflared; then
      echo "! couldn't install cloudflared — internet access stays off (LAN still works)"
      public_mode=off
    fi
    echo "→ Internet access: $public_mode"
    "$BIN/lidwake" remote --public "$public_mode" ${relay_url:+"$relay_url"} >/dev/null \
      || echo "! couldn't enable '$public_mode' — retry later with: lidwake remote --public $public_mode $relay_url"
  fi

  echo "→ Building menu bar app to $APP"
  NEW_APP="$BUILD/LidWake.app"
  mkdir -p "$NEW_APP/Contents/MacOS"
  if SWIFT_FLAGS=-parse-as-library swift_build "$NEW_APP/Contents/MacOS/LidWake" app/*.swift; then
    cp app/Info.plist "$NEW_APP/Contents/Info.plist"
    codesign --force --sign - "$NEW_APP" >/dev/null 2>&1 || true
    pkill -x LidWake 2>/dev/null || true
    rm -rf "$APP"
    mkdir -p "$(dirname "$APP")"
    mv "$NEW_APP" "$APP"
    open "$APP"
    echo "   LidWake is in your menu bar (cup icon). Add it to Login Items if you like."
  elif [ -d "$APP" ]; then
    echo "  keeping the menu bar app that's already installed"
  fi
fi

# Which version is installed, for `lidwake version` and for updaters like Handoff.
version=$(git rev-parse HEAD 2>/dev/null || echo unknown)
echo "$version" >"$BUILD/version" && sudo install -m 644 "$BUILD/version" "$SHARE/version"

if [ "$UPDATE" = 1 ]; then echo "LidWake updated to ${version:0:7}."; exit 0; fi

echo
echo "Done. Try:  lidwake start --for 30m -b   then close the lid."
echo "Claude Code:  lidwake claude-hook --install"
[ -x "$BIN/lidwaked" ] && { echo; "$BIN/lidwake" remote; }
if [ -x "$BIN/lidwaked" ] && [ "$(sed -n 's/^PUBLIC=//p' "$STATE/config" 2>/dev/null | tail -1)" = relay ]; then
  echo
  echo "→ Opening the remote page. Sign in or create an account there to add this Mac to it;"
  echo "  after that, signing in on any device takes you straight to this Mac."
  "$BIN/lidwake" remote --open >/dev/null 2>&1 || true
fi
true
