#!/bin/bash
# Sets up Laptop Agent's helper on this Mac, so Laptop Agent can send games to
# Hig Code and have an AI on this Mac write them: Ollama or Claude.
#
# Hig Code Terminal runs this when "Set up" is pressed. From a copy of the
# project's folder it can also be run by hand:
#
#     bash laptop-helper/install.sh
#
# What it does, all of it on this Mac only:
#   1. Checks that there is an AI here: Ollama with an AI downloaded in it, or
#      the Claude program, logged in. One of the two is enough.
#   2. Makes a certificate for "localhost" and asks the Mac to trust it, so
#      the Laptop Agent web link is allowed to talk to the helper. The Mac
#      asks for your password or Touch ID for this.
#   3. Starts the helper, and sets it to start again whenever you log in.
#
# To take it off again:  bash laptop-helper/install.sh remove

HERE="$(cd "$(dirname "$0")" && pwd)"
KEPT="$HOME/Library/Application Support/LaptopAgent"
PLIST="$HOME/Library/LaunchAgents/com.laptopagent.page.plist"
NAME="com.laptopagent.page"
CERT="$KEPT/localhost-cert.pem"
KEY="$KEPT/localhost-key.pem"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
WEB="https://yugveer137.github.io"

stop() { echo; echo "Not finished: $1"; [ -n "$2" ] && echo "$2"; echo; exit 1; }
trusted() { security verify-cert -c "$CERT" -p ssl -n localhost -L -q >/dev/null 2>&1; }
answers() { curl -s -m 5 -H "Origin: $WEB" https://localhost:8792/claude 2>/dev/null | grep -q '"hig"'; }

if [ "$1" = "remove" ]; then
  launchctl bootout "gui/$(id -u)/$NAME" 2>/dev/null
  rm -f "$PLIST"
  if [ -f "$CERT" ]; then
    # Only this one certificate, found by its fingerprint.
    print=$(/usr/bin/openssl x509 -in "$CERT" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')
    security remove-trusted-cert "$CERT" 2>/dev/null
    [ -n "$print" ] && security delete-certificate -Z "$print" "$KEYCHAIN" >/dev/null 2>&1
  fi
  rm -f "$CERT" "$KEY"
  rm -rf "$KEPT/helper" "$KEPT/jobs" "$KEPT/sky"
  rmdir "$KEPT" 2>/dev/null
  echo "Removed. Laptop Agent works as a plain web page on this Mac again."
  exit 0
fi

# Hig Code runs this each time it opens. If Hig Code was updated, the helper it
# set up before is swapped for the newer one. A Mac that runs the helper from
# the project's folder, or that is making a game right now, is left alone.
if [ "$1" = "refresh" ]; then
  APP="$KEPT/helper/app"
  [ "$(plutil -extract ProgramArguments.1 raw "$PLIST" 2>/dev/null)" = "$APP/server.py" ] || exit 0
  [ -z "$(find "$KEPT/jobs" -mindepth 1 -maxdepth 1 -mmin -15 2>/dev/null)" ] || exit 0
  for file in server.py job.py frame.html; do
    [ ! -f "$HERE/$file" ] || cmp -s "$HERE/$file" "$APP/$file" || newer=yes
  done
  [ -n "$newer" ] || exit 0
  for file in server.py job.py frame.html; do
    [ ! -f "$HERE/$file" ] || cp "$HERE/$file" "$APP/$file" || exit 1
  done
  launchctl kickstart -k "gui/$(id -u)/$NAME"
  exit
fi

echo "Setting up Laptop Agent on this Mac"
echo
echo "1. Looking for an AI on this Mac..."
# The helper is a Python program. Macs get Python with Apple's own free tools.
if ! xcode-select -p >/dev/null 2>&1; then
  xcode-select --install >/dev/null 2>&1
  stop "this Mac needs Apple's free Command Line Tools first." \
       "Your Mac is asking about them in a box now. Press Install, wait until it is done, then press Set up again."
fi
ask() { (cd "$HERE" && /usr/bin/python3 -B -c "import job; print($1)"); }
found=""
if [ "$(ask 'job.has_ollama()')" = "True" ]; then
  echo "   Ollama is here. Laptop Agent will use it."
  found=yes
fi
CLAUDE="$(ask 'job.find_claude()')"
if [ -n "$CLAUDE" ]; then
  export PATH="$(dirname "$CLAUDE"):$PATH"
  if (cd /tmp && "$CLAUDE" -p --tools "" --strict-mcp-config --no-session-persistence "Reply with the word READY." </dev/null 2>/dev/null | grep -q READY); then
    echo "   Claude answered."
    found=yes
  elif [ -z "$found" ]; then
    stop "Claude is here but did not answer." \
         "Log in by typing  claude auth login  here. Then press Set up again."
  fi
fi
if [ -z "$found" ]; then
  if [ -n "$(ask 'job.ollama_app()')" ]; then
    stop "Ollama is here but has no AI in it yet." \
         "Open Terminal and type  ollama pull qwen2.5-coder:7b  (about 5 GB). Then press Set up again."
  fi
  stop "there is no AI on this Mac yet. You need one of these:" \
       "  Ollama: free, from https://ollama.com  Then type  ollama pull qwen2.5-coder:7b  (about 5 GB).
  Claude Code: from https://claude.com/claude-code  Log in with your own account.
Then press Set up again."
fi

echo "2. The certificate for this Mac..."
mkdir -p "$KEPT" && chmod 700 "$KEPT" || stop "a folder could not be made."
if [ ! -f "$KEY" ] || [ ! -f "$CERT" ]; then
  rules="$(mktemp)"
  cat > "$rules" <<'RULES'
[req]
distinguished_name = name
x509_extensions = uses
prompt = no
[name]
CN = localhost
O = Laptop Agent helper on this Mac
[uses]
basicConstraints = critical,CA:TRUE
subjectAltName = DNS:localhost,IP:127.0.0.1
extendedKeyUsage = serverAuth
keyUsage = digitalSignature,keyEncipherment
RULES
  (umask 077 && /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 800 \
    -keyout "$KEY" -out "$CERT" -config "$rules" 2>/dev/null)
  made=$?
  rm -f "$rules"
  [ "$made" = 0 ] || { rm -f "$KEY" "$CERT"; stop "the certificate could not be made."; }
fi
if ! trusted; then
  echo "   Your Mac will now ask for your password or Touch ID. That is your Mac asking, not this app."
  security add-trusted-cert -r trustRoot -p ssl -k "$KEYCHAIN" "$CERT" ||
    stop "your Mac was not told to trust it." "Press Set up again if you want to."
fi
echo "   Ready."

echo "3. Starting the helper..."
RUN="$HERE/server.py"
case "$HERE" in
  *.app/Contents/Resources)
    # From the app: the helper gets a place of its own, so it keeps working
    # when the app is moved. A Mac that already runs it from the project's
    # folder keeps that one.
    old="$(plutil -extract ProgramArguments.1 raw "$PLIST" 2>/dev/null)"
    if [ -f "$old" ] && [ "$old" != "$KEPT/helper/app/server.py" ]; then
      RUN="$old"
    else
      # A newer helper than the one that is running has to be started again.
      for file in server.py job.py frame.html; do
        cmp -s "$HERE/$file" "$KEPT/helper/app/$file" || newer=yes
      done
      mkdir -p "$KEPT/helper/app" && cp "$HERE/server.py" "$HERE/job.py" "$HERE/frame.html" "$KEPT/helper/app/" ||
        stop "the helper could not be copied."
      RUN="$KEPT/helper/app/server.py"
    fi ;;
esac
if [ "$RUN" = "$old" ] && [ -z "$newer" ] && answers; then
  echo "   It is already running."
else
  mkdir -p "$HOME/Library/LaunchAgents"
  safe="$(printf '%s' "$RUN" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$NAME</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>$safe</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
  launchctl bootout "gui/$(id -u)/$NAME" 2>/dev/null && sleep 1
  launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || { sleep 2; launchctl bootstrap "gui/$(id -u)" "$PLIST"; }
  for try in 1 2 3 4 5 6 7 8 9 10; do answers && break; sleep 1; done
  answers || stop "the helper did not answer." "Press Set up again."
  echo "   It is running."
fi

echo
echo "Done. Open $WEB/laptop-agent/ and ask for any game."
echo "Hig Code will open a window and write the code."
if [ ! -d "$HOME/Applications/Hig Code Terminal.app" ] && [ ! -d "/Applications/Hig Code Terminal.app" ]; then
  echo
  echo "One more thing: drag Hig Code Terminal into your Applications folder."
  echo "Until then the games still get made, but you won't see the code being written."
fi
echo
