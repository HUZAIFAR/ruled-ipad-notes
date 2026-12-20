#!/bin/bash
# Installs Ruled Live on this Mac so it starts at login and keeps running.
# Re-run it after updating ruled_live.py. Undo with uninstall.sh.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
label="app.ruled.live"
domain="gui/$(id -u)"
support="$HOME/Library/Application Support/RuledLive"
agent="$HOME/Library/LaunchAgents/$label.plist"
log="$HOME/Library/Logs/RuledLive.log"

# The script lives outside Desktop/Documents, which macOS keeps from background agents.
mkdir -p "$support" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
touch "$log" && chmod 600 "$log"
cp "$here/ruled_live.py" "$support/ruled_live.py"

xml_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}
support_xml="$(xml_escape "$support")"
log_xml="$(xml_escape "$log")"

cat > "$agent" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$label</string>
	<key>ProgramArguments</key>
	<array>
		<string>/usr/bin/python3</string>
		<string>$support_xml/ruled_live.py</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>StandardOutPath</key>
	<string>$log_xml</string>
	<key>StandardErrorPath</key>
	<string>$log_xml</string>
</dict>
</plist>
EOF
plutil -lint "$agent" >/dev/null

launchctl bootout "$domain/$label" 2>/dev/null || true
# bootout returns before the old copy has exited; bootstrap fails until it has.
for _ in $(seq 1 100); do
    launchctl print "$domain/$label" >/dev/null 2>&1 || break
    sleep 0.1
done
launchctl bootstrap "$domain" "$agent"
launchctl kickstart -k "$domain/$label"

# Install the ruled-live skill for Claude Code, Antigravity, and Codex so each agent
# jumps straight to ~/RuledLive/sessions.json and reads only the changed page delta.
install_skill() {
    local src="$1" dst="$2" label="$3"
    if [ -f "$src" ]; then
        mkdir -p "$dst"
        cp "$src" "$dst/SKILL.md"
        echo "Installed ruled-live skill for $label: $dst/SKILL.md"
    fi
}
install_skill "$here/claude-skill/SKILL.md" "$HOME/.claude/skills/ruled-live" "Claude Code"
install_skill "$here/skills/ruled-live/SKILL.md" "$HOME/.gemini/config/skills/ruled-live" "Antigravity"
install_skill "$here/skills/ruled-live/SKILL.md" "$HOME/.codex/skills/ruled-live" "Codex"

sleep 2
if launchctl print "$domain/$label" | grep -q "state = running"; then
    echo "Ruled Live is running and will start at login."
    echo "Pages arrive in ~/RuledLive. Log: $log"
else
    echo "Ruled Live didn't start. The end of its log:" >&2
    tail -n 20 "$log" >&2 || true
    exit 1
fi
