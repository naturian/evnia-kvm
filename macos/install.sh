#!/bin/bash
# Builds evnia-kvm into ~/Applications/evnia-kvm and starts it at login.
# Usage: ./install.sh [dp|hdmi1|hdmi2]   (input of the computer on "USB Up", default: as before, else dp)
# With SIGN_ID="name of a code signing certificate" the permission also survives updates of the listener.
set -euo pipefail
label="io.github.naturian.evnia-kvm"
plist="$HOME/Library/LaunchAgents/$label.plist"
input="${1:-}"
if [ -z "$input" ] && [ -f "$plist" ]; then
  input="$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$plist" 2>/dev/null)" || input=""
fi
input="${input:-dp}"
case "$input" in dp|hdmi1|hdmi2) ;; *) echo "usage: $0 [dp|hdmi1|hdmi2]" >&2; exit 64;; esac

here="$(cd "$(dirname "$0")" && pwd)"
dir="$HOME/Applications/evnia-kvm"

mkdir -p "$dir" "$HOME/Library/LaunchAgents"
clang -fobjc-arc -framework Foundation -framework IOKit -framework CoreDisplay \
  -framework ApplicationServices -framework Carbon -framework AppKit \
  "$here/evnia-kvm.m" "$here/glide.m" -o "$dir/evnia-kvm-do.new"
mv -f "$dir/evnia-kvm-do.new" "$dir/evnia-kvm-do"

# macOS ties the Accessibility permission to the exact file, so keep an existing listener.
# Use FORCE=1 ./install.sh to replace it, and grant the permission again afterwards.
if [ ! -e "$dir/evnia-kvm" ] || [ -n "${FORCE:-}${SIGN_ID:-}" ]; then
  cp "$dir/evnia-kvm-do" "$dir/evnia-kvm.new"
  codesign --force -s "${SIGN_ID:--}" --identifier evnia-kvm "$dir/evnia-kvm.new"
  mv -f "$dir/evnia-kvm.new" "$dir/evnia-kvm"
else
  echo "Kept the existing evnia-kvm. New keys or the shared mouse need FORCE=1 and a new permission."
fi
[ ! -f "$dir/evnia-mouse.key" ] || chmod 600 "$dir/evnia-mouse.key"

cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$dir/evnia-kvm</string><string>listen</string><string>$input</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$dir/evnia-kvm.log</string>
  <key>StandardErrorPath</key><string>$dir/evnia-kvm.log</string>
</dict></plist>
PLIST

launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 || break; sleep 0.5; done
launchctl bootstrap "gui/$(id -u)" "$plist"
watch="$label-watch"
watch_plist="$HOME/Library/LaunchAgents/$watch.plist"
cat > "$watch_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$watch</string>
  <key>ProgramArguments</key><array><string>$dir/evnia-kvm-do</string><string>watch</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardOutPath</key><string>$dir/watch.log</string>
  <key>StandardErrorPath</key><string>$dir/watch.log</string>
</dict></plist>
PLIST
launchctl bootout "gui/$(id -u)/$watch" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "gui/$(id -u)/$watch" >/dev/null 2>&1 || break; sleep 0.5; done
launchctl bootstrap "gui/$(id -u)" "$watch_plist"

echo "Installed. If this is the first time, add $dir/evnia-kvm under System Settings > Privacy & Security > Accessibility."
