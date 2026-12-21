#!/bin/bash
# Stops Ruled Live and removes it from login, with its keys, code, certificate,
# log and the ruled-live skills install.sh wrote.
# Received pages in ~/RuledLive are kept.
set -uo pipefail

label="app.ruled.live"
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$label.plist"
rm -rf "$HOME/Library/Application Support/RuledLive"
rm -f "$HOME/Library/Logs/RuledLive.log"  # it has note titles, device names and addresses

# The ruled-live skills install.sh wrote: only a SKILL.md named ruled-live.
codex_home="${CODEX_HOME:-$HOME/.codex}"
for dir in "$HOME/.claude/skills/ruled-live" "$HOME/.gemini/config/skills/ruled-live" \
           "$codex_home/skills/ruled-live"; do
    if [ -f "$dir/SKILL.md" ] && grep -qx 'name: ruled-live' "$dir/SKILL.md"; then
        rm -f "$dir/SKILL.md"
        rmdir "$dir" 2>/dev/null || true
        echo "Removed the ruled-live skill: $dir/SKILL.md"
    fi
done
echo "Ruled Live is stopped and won't start at login. Your pages are still in ~/RuledLive."
echo "Its keys and certificate are gone: after installing it again, choose Forget This Mac on the iPad and connect with the new code."
