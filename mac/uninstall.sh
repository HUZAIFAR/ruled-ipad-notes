#!/bin/bash
# Stops Ruled Live and removes it from login, with its keys, code and certificate.
# Received pages in ~/RuledLive are kept.
set -uo pipefail

label="app.ruled.live"
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$label.plist"
rm -rf "$HOME/Library/Application Support/RuledLive"
echo "Ruled Live is stopped and won't start at login. Your pages are still in ~/RuledLive."
echo "Its keys and certificate are gone: after installing it again, choose Forget This Mac on the iPad and connect with the new code."
