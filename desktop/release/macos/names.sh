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
# The programs next to it. The desktop app finds both by these file names (shell-core/src/bundled_server.rs).
SERVER_EXECUTABLE="IronPetHost"
FRONT_EXECUTABLE="ironpet-front"
# The code-signing identifiers of the nested programs. The server's own Keychain item trusts its identifier and the team, so the
# identifier must not change between releases.
SERVER_IDENTIFIER="ai.ironpet.desktop.server"
FRONT_IDENTIFIER="ai.ironpet.desktop.front"
# The desktop app updates itself with Sparkle from its own feed. The Swift app's feed is appcast.xml and its archive IronPet-<version>.zip,
# and neither changes: the desktop app reads another URL and takes only archives that start with UPDATE_ARCHIVE_PREFIX. The public key
# in Info.plist is the Swift app's (IRONPET_SPARKLE_PUBLIC_KEY); no key of its own exists.
UPDATE_FEED_NAME="appcast-desktop.xml"
UPDATE_FEED_URL="https://github.com/irtazahashmi/ironpet/releases/latest/download/$UPDATE_FEED_NAME"
UPDATE_ARCHIVE_PREFIX="$APP_FILE_PREFIX-"
# The server links FluidAudio and WhisperKit for on-device speech, so it is as large as the Swift app's executable (limit 90 MB).
SERVER_MAX_MB=90
