#!/bin/bash
# Removes the UserDefaults plists that earlier `swift test` runs left in ~/Library/Preferences.
# Dry run by default: prints each match and the count. Pass --delete to remove them.
# Matches only a known test prefix followed by a full uppercase UUID, plus a few fixed names.
set -euo pipefail

prefs_dir="$HOME/Library/Preferences"
delete=0
while [ $# -gt 0 ]; do
  case "$1" in
    --prefs-dir) [ $# -ge 2 ] || { echo "--prefs-dir needs a folder" >&2; exit 2; }; prefs_dir="$2"; shift 2 ;;
    --delete) delete=1; shift ;;
    -h|--help) sed -n '2,4p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -d "$prefs_dir" ] || { echo "no such folder: $prefs_dir" >&2; exit 2; }

prefixes=(
  ironpet-sidebar-test- ironpet-sidebar-layout- ironpet-chat-agent- ironpet-agents- ironpet-test- ironpet-tests-
  ironpet-tracking- ironpet-heartbeat- ironpet-dashboard-order- ironpet-dashboard-prune- ironpet-agent-settings-
  ironpet-dictation- ironpet.test.ondevice. ironpet.test.supertonic. ironpet.test.whisper. ironpet.test.onboardingvoice.
  ironpet.test.modelspage. ironpet.test.real. inbox-review-mode- phone-device-name- VoiceButtonModeTests- slash- voice-settings-
  keep- picker- notif-
)
fixed=(MacAccentTests.picked.plist MacAccentTests.multicolour.plist InboxGroupingModeTests.plist ironpet-time-tests.plist)
uuid='[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}'

regex='^('
for p in "${prefixes[@]}"; do regex+="${p//./\\.}|"; done
regex="${regex%|})${uuid}\\.plist\$"

count=0
while IFS= read -r name; do
  match=0
  if [[ "$name" =~ $regex ]]; then match=1; fi
  for f in "${fixed[@]}"; do [ "$name" = "$f" ] && match=1; done
  [ "$match" = 1 ] || continue
  echo "$prefs_dir/$name"
  if [ "$delete" = 1 ]; then rm -f -- "$prefs_dir/$name"; fi
  count=$((count + 1))
done < <(ls -1 "$prefs_dir")

if [ "$delete" = 1 ]; then echo "deleted $count files"; else echo "$count files match (dry run, pass --delete to remove them)"; fi
