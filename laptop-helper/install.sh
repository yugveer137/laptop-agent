#!/bin/bash
# Sets up Laptop Agent's thinking helper on this Mac.
#
# Run it once on each Mac that should build games with Claude:
#
#     bash laptop-helper/install.sh
#
# What it does, all of it on this Mac only:
#   1. Checks that the Claude program is here and logged in.
#   2. Makes a certificate for "localhost" and asks the Mac to trust it, so
#      the Laptop Agent web link is allowed to talk to the helper. The Mac
#      asks for your password or Touch ID for this.
#   3. Starts the helper, and sets it to start again whenever you log in.
#
# To take it off again:  bash laptop-helper/install.sh remove

set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
KEPT="$HOME/Library/Application Support/LaptopAgent"
PLIST="$HOME/Library/LaunchAgents/com.laptopagent.page.plist"
NAME="com.laptopagent.page"
CLAUDE="$HOME/.local/bin/claude"

if [ "$1" = "remove" ]; then
  launchctl bootout "gui/$(id -u)/$NAME" 2>/dev/null || true
  rm -f "$PLIST"
  if [ -f "$KEPT/localhost-cert.pem" ]; then
    security remove-trusted-cert "$KEPT/localhost-cert.pem" 2>/dev/null || true
    security delete-certificate -c localhost -t "$HOME/Library/Keychains/login.keychain-db" 2>/dev/null || true
  fi
  rm -rf "$KEPT"
  echo "Removed. The web link works as a plain page again."
  exit 0
fi

echo "1. Looking for Claude..."
if [ ! -x "$CLAUDE" ]; then
  echo "   Claude is not on this Mac yet. Install Claude Code first, then run this again."
  echo "   See https://claude.com/claude-code"
  exit 1
fi
if ! (cd /tmp && "$CLAUDE" -p --tools "" --no-session-persistence "Reply with the word READY." 2>/dev/null | grep -q READY); then
  echo "   Claude is here but did not answer. Log in with:  claude auth login"
  echo "   Then run this again."
  exit 1
fi
echo "   Claude answered."

echo "2. The certificate for localhost..."
mkdir -p "$KEPT"
chmod 700 "$KEPT"
if [ ! -f "$KEPT/localhost-key.pem" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 800 \
    -keyout "$KEPT/localhost-key.pem" -out "$KEPT/localhost-cert.pem" \
    -subj "/CN=localhost/O=Laptop Agent helper on this Mac" \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" \
    -addext "extendedKeyUsage=serverAuth" \
    -addext "keyUsage=digitalSignature,keyEncipherment" 2>/dev/null
  chmod 600 "$KEPT/localhost-key.pem"
  echo "   Your Mac will now ask you to allow it."
  security add-trusted-cert -r trustRoot -p ssl -k "$HOME/Library/Keychains/login.keychain-db" "$KEPT/localhost-cert.pem"
fi
echo "   Ready."

echo "3. Starting the helper..."
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$NAME</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>$HERE/server.py</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/$NAME" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
sleep 2
if curl -s -m 5 -H "Origin: https://yugveer137.github.io" https://localhost:8792/claude | grep -q '"ready": true'; then
  echo "   The helper is running."
  echo
  echo "Done. Open https://yugveer137.github.io/laptop-agent/ and ask for any game."
else
  echo "   The helper did not answer. Run this again, or ask for help."
  exit 1
fi
