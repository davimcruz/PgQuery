#!/bin/sh
set -eu
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"

cargo build --release --lib
swift package resolve --disable-sandbox
APP="target/PgQuery.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
sparkle_framework="$(find .build/artifacts -type d -name Sparkle.framework -print -quit)"
if [ -z "$sparkle_framework" ]; then
  echo "Sparkle.framework was not found after resolving Swift packages" >&2
  exit 1
fi
swiftc -parse-as-library \
  -module-cache-path target/swift-module-cache \
  -import-objc-header macos/PgQueryCore.h \
  macos/PgQuery.swift macos/SQLLexer.swift macos/SQLVocabulary.swift macos/SQLCompletion.swift \
  macos/SQLHighlighter.swift macos/LineNumberRuler.swift macos/CompletionPopup.swift macos/SQLTextView.swift \
  macos/KeyCap.swift macos/ValueFormatter.swift macos/ResultFilter.swift macos/ResultFilterBar.swift macos/HoverScrollView.swift macos/PlanView.swift macos/MarkdownTable.swift macos/ResultExport.swift macos/Models.swift macos/TabBar.swift macos/ConnectionViews.swift macos/HistoryPanel.swift macos/ToastView.swift macos/Glass.swift \
  target/release/libpgquery_core.a \
  -o "$APP/Contents/MacOS/PgQuery" \
  -framework AppKit -framework SystemConfiguration \
  -F "$(dirname "$sparkle_framework")" -framework Sparkle \
  -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
ditto "$sparkle_framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp macos/Info.plist "$APP/Contents/Info.plist"
cp macos/PkgInfo "$APP/Contents/PkgInfo"
swift -module-cache-path target/swift-module-cache macos/make-icon.swift "$APP/Contents/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${PGQUERY_VERSION:-1.0.0}" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${PGQUERY_BUILD_NUMBER:-1}" "$APP/Contents/Info.plist"
if [ -n "${SPARKLE_PUBLIC_ED_KEY:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey ${SPARKLE_PUBLIC_ED_KEY}" "$APP/Contents/Info.plist"
fi
if [ -n "${CODESIGN_IDENTITY:-}" ] && security find-identity -p codesigning | grep -F "$CODESIGN_IDENTITY" | grep -q "Developer ID Application"; then
  # Developer ID: every piece shares the Team ID, so Sparkle's helpers work
  # with the app's own signature. Sign inside-out with the hardened runtime
  # and a secure timestamp, both required for notarization.
  SPARKLE_B="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
  for nested in "$SPARKLE_B"/XPCServices/*.xpc "$SPARKLE_B/Autoupdate" "$SPARKLE_B/Updater.app"; do
    [ -e "$nested" ] && codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$nested"
  done
  codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework"
  codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP"
elif [ -n "${CODESIGN_IDENTITY:-}" ]; then
  # A self-signed certificate has no Team ID. Sparkle's privileged updater
  # helpers enforce matching Team IDs when they are conventionally signed,
  # which makes those helpers unable to talk to this app. Keep the app signed
  # with its stable identity for update validation, but ad-hoc sign Sparkle's
  # nested code so its helper IPC does not require a Team ID.
  codesign --force --deep --sign - "$APP/Contents/Frameworks/Sparkle.framework"
  codesign --force --sign "$CODESIGN_IDENTITY" "$APP"
else
  codesign --force --deep --sign - "$APP"
fi
printf 'Built %s\n' "$APP"
