#!/bin/zsh
# Build once. Reset restarts only the crew's app, retaining its identity and phone pairing.
set -euo pipefail
cd "${0:A:h:h:h}"
derived="${REMINDER_DERIVED_DATA:-${TMPDIR:-/tmp}/FlowcyReminderBuild}"
app="$derived/Build/Products/Debug/RxCode.app"
bundle=app.rxlab.flowcy.code.recording

case "${1:-open}" in
  build)
    xcodebuild -project RxCode.xcodeproj -scheme RxCode -configuration Debug \
      -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
      -xcconfig scripts/recording/Recording.xcconfig ONLY_ACTIVE_ARCH=YES build
    exit ;;
  open|reset|control) ;;
  *) print -u2 'Usage: reminder-take.sh build | open | reset | control'; exit 2 ;;
esac

if [[ ! -d "$app" || "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" != "$bundle" ]]; then
  print -u2 'Build the recording app first with reminder-take.sh build.'
  exit 1
fi
args=()
if [[ "${1:-open}" != open ]]; then
  # NSRunningApplication identifies the process even if the product path or name changed.
  /usr/bin/swift - "$bundle" <<'SWIFT'
import AppKit
let apps = NSRunningApplication.runningApplications(withBundleIdentifier: CommandLine.arguments[1])
for app in apps where !app.isTerminated { _ = app.terminate() }
let deadline = Date().addingTimeInterval(25)
while apps.contains(where: { !$0.isTerminated }), Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}
if apps.contains(where: { !$0.isTerminated }) {
    FileHandle.standardError.write(Data("Finish quitting the recording app, then retry.\n".utf8))
    exit(1)
}
SWIFT
  args+=(--reset-reminder-take)
  if [[ "$1" == control ]]; then args+=(--passing-control); fi
fi
/usr/bin/open "$app" --args "${args[@]}"
