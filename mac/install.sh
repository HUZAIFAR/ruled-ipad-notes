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

# /usr/bin/python3 only works with Apple's Command Line Tools (or Xcode). Without
# them, starting it at login would ask to install them again and again.
if ! xcode-select -p >/dev/null 2>&1; then
    echo "Ruled Live needs Apple's Command Line Tools. Run this, then install.sh again:" >&2
    echo "    xcode-select --install" >&2
    exit 1
fi
if ! /usr/bin/python3 -c 'import sqlite3, ssl' >/dev/null 2>&1; then
    echo "/usr/bin/python3 doesn't work on this Mac. To see why, run: /usr/bin/python3 -c 'import ssl'" >&2
    exit 1
fi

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

# Install the ruled-live skill for each agent that's set up here (its own folder
# exists), so it reads ~/RuledLive/sessions.json and only the pages that changed.
# Antigravity keeps global skills in ~/.gemini/config/skills, but ~/.gemini alone
# can be the Gemini CLI, so look for ~/.gemini/antigravity. A SKILL.md that isn't
# Ruled Live's is left alone. uninstall.sh removes what this writes.
install_skill() {
    local src="$1" agent_home="$2" dst="$3" label="$4"
    [ -f "$src" ] || return 0
    if [ ! -d "$agent_home" ]; then
        echo "Skipped the ruled-live skill for $label: $agent_home not found."
        return 0
    fi
    if [ -f "$dst/SKILL.md" ] && ! grep -qx 'name: ruled-live' "$dst/SKILL.md"; then
        echo "Left $dst/SKILL.md alone: it isn't Ruled Live's." >&2
        return 0
    fi
    mkdir -p "$dst"
    cp "$src" "$dst/SKILL.md"
    echo "Installed the ruled-live skill for $label: $dst/SKILL.md"
}
codex_home="${CODEX_HOME:-$HOME/.codex}"
install_skill "$here/claude-skill/SKILL.md" "$HOME/.claude" "$HOME/.claude/skills/ruled-live" "Claude Code"
install_skill "$here/skills/ruled-live/SKILL.md" "$HOME/.gemini/antigravity" \
    "$HOME/.gemini/config/skills/ruled-live" "Antigravity"
install_skill "$here/skills/ruled-live/SKILL.md" "$codex_home" "$codex_home/skills/ruled-live" "Codex"

sleep 2
if launchctl print "$domain/$label" | grep -q "state = running"; then
    echo "Ruled Live is running and will start at login."
    echo "Pages arrive in ~/RuledLive. Log: $log"
else
    echo "Ruled Live didn't start. The end of its log:" >&2
    tail -n 20 "$log" >&2 || true
    exit 1
fi
