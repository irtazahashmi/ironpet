#!/bin/bash
# Waits for the simulator named in IOS_DESTINATION (for example "platform=iOS Simulator,name=iPhone 17,OS=26.5"),
# creates it when its runtime is installed but the device is missing, boots it, and writes SIM_UDID to $GITHUB_ENV.
# On a fresh CI runner the runtime can take minutes to show up in simctl. Exits 1 after SIM_WAIT_TIMEOUT seconds (default 600).
set -euo pipefail

dest="${IOS_DESTINATION:?IOS_DESTINATION is not set}"
timeout="${SIM_WAIT_TIMEOUT:-600}"
interval="${SIM_WAIT_INTERVAL:-5}"

name="" os=""
IFS=, read -ra parts <<< "$dest"
for part in "${parts[@]}"; do
  case "$part" in
    name=*) name="${part#name=}" ;;
    OS=*) os="${part#OS=}" ;;
  esac
done
if [ -z "$name" ] || [ -z "$os" ]; then
  echo "error: cannot read name and OS from IOS_DESTINATION='$dest'" >&2
  exit 1
fi

# Prints the UDID of the available device with this name on this OS, or nothing.
find_udid() {
  xcrun simctl list devices available -j | python3 -c '
import json, sys
name, os_version = sys.argv[1:3]
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if runtime.rsplit(".", 1)[-1] != "iOS-" + os_version.replace(".", "-"):
        continue
    for d in devices:
        if d["name"] == name and d.get("isAvailable", True):
            print(d["udid"]); sys.exit(0)
' "$name" "$os"
}

# Prints "<device type id> <runtime id>" when the runtime for this OS and the device type for this name both exist.
find_create_args() {
  local runtimes types
  runtimes=$(xcrun simctl list runtimes available -j)
  types=$(xcrun simctl list devicetypes -j)
  python3 -c '
import json, sys
name, os_version = sys.argv[1:3]
runtimes = json.loads(sys.argv[3])["runtimes"]
types = json.loads(sys.argv[4])["devicetypes"]
runtime = next((r["identifier"] for r in runtimes
                if r.get("platform", "iOS") == "iOS" and r.get("isAvailable", True) and r["version"] == os_version), None)
dtype = next((t["identifier"] for t in types if t["name"] == name), None)
if runtime and dtype:
    print(dtype, runtime)
' "$name" "$os" "$runtimes" "$types"
}

start=$SECONDS
deadline=$((SECONDS + timeout))
udid=""
while :; do
  # simctl can fail while CoreSimulator is still starting, so a failed lookup counts as "not yet".
  udid=$(find_udid || true)
  if [ -z "$udid" ]; then
    args=$(find_create_args || true)
    if [ -n "$args" ]; then
      echo "Runtime iOS $os is installed but there is no $name device, creating it"
      # shellcheck disable=SC2086
      udid=$(xcrun simctl create "$name" $args || true)
    fi
  fi
  [ -n "$udid" ] && break
  if [ "$SECONDS" -ge "$deadline" ]; then
    {
      echo "error: no $name simulator on iOS $os after ${timeout}s"
      echo "Available runtimes:"
      xcrun simctl list runtimes available
      echo "Available devices:"
      xcrun simctl list devices available
    } >&2
    exit 1
  fi
  echo "Waiting for $name on iOS $os ($((deadline - SECONDS))s left)"
  sleep "$interval"
done

echo "Found $name on iOS $os: $udid, $((SECONDS - start)) s after the script started"
boot_start=$SECONDS
xcrun simctl bootstatus "$udid" -b
echo "simctl bootstatus -b: $((SECONDS - boot_start)) s, boot script total: $((SECONDS - start)) s"
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "SIM_UDID=$udid" >> "$GITHUB_ENV"
fi
