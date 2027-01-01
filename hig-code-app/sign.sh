#!/bin/sh
# Signs an app with Hig Code's own steady signature:  sh sign.sh "Some.app"
#
# macOS remembers what an app may do (like Skydive using Notes) by its
# signature. A plain "ad hoc" one is different in every build, so each update
# would lose the person's yes. This one stays the same.
#
# The key is made on the Mac that builds Hig Code the first time, and stays
# there, in a keychain of its own. It is NOT in this project: whoever has it
# could make an app that Macs take for Hig Code. Keep a copy of the folder if
# this Mac is ever replaced. It is not an Apple developer account, so a Mac
# that downloads the app still asks its owner first.
set -e
KEPT="$HOME/Library/Application Support/HigCodeSigning"
CHAIN="$KEPT/signing.keychain-db"
if [ ! -f "$KEPT/fingerprint" ]; then
  mkdir -p "$KEPT"
  chmod 700 "$KEPT"
  umask 077
  room="$(mktemp -d)"
  trap 'rm -rf "$room"' EXIT
  cat > "$room/rules" <<'RULES'
[req]
distinguished_name = name
x509_extensions = uses
prompt = no
[name]
CN = Hig Code
[uses]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
RULES
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -keyout "$room/key" -out "$room/cert" -config "$room/rules" 2>/dev/null
  /usr/bin/openssl rand -hex 24 > "$KEPT/password"
  word="$(cat "$KEPT/password")"
  /usr/bin/openssl pkcs12 -export -inkey "$room/key" -in "$room/cert" -out "$room/both" -passout "file:$KEPT/password"
  rm -f "$CHAIN"
  security create-keychain -p "$word" "$CHAIN"
  security unlock-keychain -p "$word" "$CHAIN"
  security import "$room/both" -f pkcs12 -k "$CHAIN" -P "$word" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$word" "$CHAIN" >/dev/null
  /usr/bin/openssl x509 -in "$room/cert" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' > "$KEPT/fingerprint"
fi
security unlock-keychain -p "$(cat "$KEPT/password")" "$CHAIN"
codesign --force --keychain "$CHAIN" --sign "$(cat "$KEPT/fingerprint")" "$1"
codesign --verify --deep --strict "$1"
