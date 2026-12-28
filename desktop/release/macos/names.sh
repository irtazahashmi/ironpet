# shellcheck shell=bash disable=SC2034
# The names of the macOS desktop app. This file is the one place that holds the display name: Info.plist, the scripts, the workflows
# and the release notes read it, so a rename edits this file and the docs text (test_sign_mac.sh fails when a doc still shows an old name).
# Source it; it sets variables and prints nothing.
APP_NAME="IronPet Desktop"
APP_BUNDLE_ID="ai.ironpet.desktop"
# The part of every download's file name: IronPet-Desktop-<version>-macos-arm64.dmg
APP_FILE_PREFIX="${APP_NAME// /-}"
# The program inside the bundle.
APP_EXECUTABLE="ironpet"
