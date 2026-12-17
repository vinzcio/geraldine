#!/bin/bash
#
# Build Geraldine into a runnable .app bundle (no Xcode required).
#
#   ./build.sh                 # debug build + bundle + sign (ad-hoc unless configured)
#   ./build.sh run             # also launch it
#   ./build.sh release run     # optimized build, then launch
#   ./build.sh install         # copy the built app into /Applications
#   ./build.sh release install notarize run
#
# Sources are staged to a local (non-iCloud/OneDrive) folder before building,
# because cloud sync can touch files mid-compile and break the build.
#
set -euo pipefail

APP_NAME="Geraldine"
BUNDLE_ID="com.vincent.geraldine"
EARLY_LOGIN_LABEL="$BUNDLE_ID.early-login"
EARLY_LOGIN_ARG="--early-login-agent"
# Marketing version people see. Updates compare the build number below.
VERSION="0.2.0"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

# Self-updates. Only a release-channel build names a feed and its public key;
# every other build (the default) never updates itself. Production releases are
# built by scripts/release/package-update.sh, never by hand.
UPDATE_CHANNEL="${GERALDINE_UPDATE_CHANNEL:-none}"
PRODUCTION_FEED_URL="https://geraldine.hemisthia.com/updates/appcast.xml"
PRODUCTION_SPARKLE_PUBLIC_KEY="JVAaATCc+i48eEJiKX1zd3lFywH6h+33egi0SoQi8hc="
ROOT="${GERALDINE_BUILD_ROOT:-$HOME/Library/Caches/GeraldineBuild}"
STAGE="$ROOT/src"
BUILD="$ROOT/build"

CONFIG="debug"
DO_RUN=0
DO_INSTALL=0
DO_NOTARIZE=0
for a in "$@"; do
  case "$a" in
    release|debug) CONFIG="$a" ;;
    run)           DO_RUN=1 ;;
    install)       DO_INSTALL=1 ;;
    notarize)      DO_NOTARIZE=1 ;;
    *) echo "Unknown argument: $a" >&2; exit 1 ;;
  esac
done

GIT_COMMIT="unknown"
GIT_COMMIT_SHORT="unknown"
GIT_DIRTY="unknown"
BUILD_DATE="$(/bin/date -u +"%Y-%m-%dT%H:%M:%SZ")"
if /usr/bin/git -C "$SRC_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  GIT_COMMIT="$(/usr/bin/git -C "$SRC_DIR" rev-parse HEAD)"
  GIT_COMMIT_SHORT="$(/usr/bin/git -C "$SRC_DIR" rev-parse --short=12 HEAD)"
  if [ -n "$(/usr/bin/git -C "$SRC_DIR" status --porcelain --untracked-files=normal)" ]; then
    GIT_DIRTY="true"
  else
    GIT_DIRTY="false"
  fi
fi
if [ "$GIT_DIRTY" = "true" ]; then
  GIT_DIRTY_PLIST="<true/>"
  GIT_DIRTY_SUFFIX="-dirty"
elif [ "$GIT_DIRTY" = "false" ]; then
  GIT_DIRTY_PLIST="<false/>"
  GIT_DIRTY_SUFFIX=""
else
  GIT_DIRTY_PLIST="<false/>"
  GIT_DIRTY_SUFFIX="-unknown"
fi

echo "▸ Source revision: $GIT_COMMIT_SHORT$GIT_DIRTY_SUFFIX"

# CFBundleVersion: commits reachable from HEAD, which only grows along main,
# the one branch releases come from. A shallow or missing history cannot count
# commits, so it gets 0 unless GERALDINE_BUILD_NUMBER says otherwise.
BUILD_NUMBER="${GERALDINE_BUILD_NUMBER:-}"
if [ -z "$BUILD_NUMBER" ]; then
  BUILD_NUMBER=0
  if [ "$GIT_COMMIT" != "unknown" ] \
    && [ "$(/usr/bin/git -C "$SRC_DIR" rev-parse --is-shallow-repository)" = "false" ]; then
    BUILD_NUMBER="$(/usr/bin/git -C "$SRC_DIR" rev-list --count HEAD)"
  fi
fi
case "$BUILD_NUMBER" in
  ''|*[!0-9]*) echo "✗ The build number must be a whole number, got: $BUILD_NUMBER" >&2; exit 1 ;;
esac

case "$UPDATE_CHANNEL" in
  none)
    UPDATE_KEYS=""
    ;;
  production)
    if [ "$CONFIG" != "release" ]; then
      echo "✗ The production update channel is for release builds only" >&2
      exit 1
    fi
    case "$PRODUCTION_SPARKLE_PUBLIC_KEY" in
      __*) echo "✗ build.sh has no production Sparkle public key yet" >&2; exit 1 ;;
    esac
    UPDATE_KEYS="<key>GeraldineUpdateChannel</key><string>production</string>
    <key>SUFeedURL</key><string>$PRODUCTION_FEED_URL</string>
    <key>SUPublicEDKey</key><string>$PRODUCTION_SPARKLE_PUBLIC_KEY</string>
    <key>SURequireSignedFeed</key><true/>
    <key>SUVerifyUpdateBeforeExtraction</key><true/>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUAutomaticallyUpdate</key><true/>
    <key>SUScheduledCheckInterval</key><integer>3600</integer>"
    ;;
  *)
    echo "✗ Unknown GERALDINE_UPDATE_CHANNEL: $UPDATE_CHANNEL (use none or production)" >&2
    exit 1
    ;;
esac
echo "▸ Version $VERSION ($BUILD_NUMBER), update channel: $UPDATE_CHANNEL"

echo "▸ Staging sources → $STAGE"
mkdir -p "$STAGE"
rsync -a --delete \
  --exclude '.build' --exclude '.git' --exclude '.DS_Store' \
  "$SRC_DIR/Sources" "$STAGE/"
rsync -a "$SRC_DIR/Package.swift" "$STAGE/"
[ -d "$SRC_DIR/Tests" ] && rsync -a --delete "$SRC_DIR/Tests" "$STAGE/" || true
[ -d "$SRC_DIR/Resources" ] && rsync -a --delete "$SRC_DIR/Resources" "$STAGE/" || true

echo "▸ Compiling ($CONFIG)…"
swift build -c "$CONFIG" --scratch-path "$BUILD" --package-path "$STAGE" --product "$APP_NAME"
swift build -c "$CONFIG" --scratch-path "$BUILD" --package-path "$STAGE" --product "GeraldineCLI"

BIN="$BUILD/$CONFIG/$APP_NAME"
CLI_BIN="$BUILD/$CONFIG/GeraldineCLI"
APP="$ROOT/$APP_NAME.app"
CONTENTS="$APP/Contents"

echo "▸ Assembling $APP_NAME.app…"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$CONTENTS/Helpers" "$CONTENTS/Library/LaunchAgents"
cp "$BIN" "$CONTENTS/MacOS/$APP_NAME"
# The agent-facing CLI ships inside the bundle so `geraldine install-cli`
# always has a matching protocol build to copy. It is signed separately, before
# the app, so the app seal covers the finished helper.
cp "$CLI_BIN" "$CONTENTS/Helpers/geraldine"
chmod 755 "$CONTENTS/Helpers/geraldine"

sanitize_app_executable_rpaths() {
  local executable="$1"
  local rpath
  local rpaths=()

  while IFS= read -r rpath; do
    rpaths+=("$rpath")
  done < <(
    otool -l "$executable" \
      | awk '/cmd LC_RPATH/{in_rpath=1; next} in_rpath && $1 == "path" {print $2; in_rpath=0}'
  )

  for rpath in "${rpaths[@]}"; do
    case "$rpath" in
      /usr/lib/swift|@loader_path*|@executable_path*)
        ;;
      /*)
        echo "▸ Removing external rpath from $executable: $rpath"
        install_name_tool -delete_rpath "$rpath" "$executable"
        ;;
    esac
  done
}

sanitize_app_executable_rpaths "$CONTENTS/MacOS/$APP_NAME"
sanitize_app_executable_rpaths "$CONTENTS/Helpers/geraldine"

# Sparkle ships as a binary framework; the app finds it through
# @executable_path/../Frameworks. ditto keeps its version symlinks intact.
SPARKLE_FRAMEWORK="$BUILD/$CONFIG/Sparkle.framework"
if [ ! -d "$SPARKLE_FRAMEWORK" ]; then
  SPARKLE_FRAMEWORK="$(/usr/bin/find "$BUILD/artifacts" -path '*/Sparkle.xcframework/macos-*/Sparkle.framework' \
    -type d -prune -print -quit 2>/dev/null || true)"
fi
if [ -z "$SPARKLE_FRAMEWORK" ] || [ ! -d "$SPARKLE_FRAMEWORK" ]; then
  echo "✗ Sparkle.framework was not found in the SwiftPM build at $BUILD" >&2
  exit 1
fi
mkdir -p "$CONTENTS/Frameworks"
/usr/bin/ditto "$SPARKLE_FRAMEWORK" "$CONTENTS/Frameworks/Sparkle.framework"

if [ -f "$SRC_DIR/Resources/AppIcon.icns" ]; then
  cp "$SRC_DIR/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
  ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
else
  ICON_KEY=""
fi

if [ -f "$SRC_DIR/Sources/Geraldine/Resources/GrokMark.png" ]; then
  cp "$SRC_DIR/Sources/Geraldine/Resources/GrokMark.png" "$CONTENTS/Resources/GrokMark.png"
fi
# SwiftPM resource bundle (Bundle.module) lives next to the built executable.
shopt -s nullglob
for bundle in "$BUILD"/*/"$CONFIG"/*.bundle "$BUILD/$CONFIG"/*.bundle; do
  cp -R "$bundle" "$CONTENTS/Resources/"
done
shopt -u nullglob

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key><string>Editor</string>
            <key>CFBundleURLName</key><string>$BUNDLE_ID</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>geraldine</string>
            </array>
        </dict>
    </array>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    $UPDATE_KEYS
    <key>GeraldineBuildCommit</key><string>$GIT_COMMIT</string>
    <key>GeraldineBuildCommitShort</key><string>$GIT_COMMIT_SHORT</string>
    <key>GeraldineBuildDirty</key>$GIT_DIRTY_PLIST
    <key>GeraldineBuildDate</key><string>$BUILD_DATE</string>
    <key>GeraldineBuildConfiguration</key><string>$CONFIG</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <!-- Start without a Dock icon; AppShape promotes only modes that show it. -->
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    $ICON_KEY
    <key>NSDesktopFolderUsageDescription</key><string>Geraldine scans your Desktop to find large or old files you can clean up.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>Geraldine scans your Documents to find large or old files you can clean up.</string>
    <key>NSDownloadsFolderUsageDescription</key><string>Geraldine scans your Downloads to find junk and old files you can clean up.</string>
    <key>NSRemovableVolumesUsageDescription</key><string>Geraldine can scan external volumes for files you can clean up.</string>
    <key>NSAppleEventsUsageDescription</key><string>Geraldine controls Finder when you run Finder tools, to read or open selected files and folders and use the folder shown in the front Finder window.</string>
    <key>NSScreenCaptureUsageDescription</key><string>Geraldine shows window thumbnails when you hover over Dock apps. Previews stay on this Mac and are not saved.</string>
    <key>NSLocationUsageDescription</key><string>Geraldine uses your location only to read the name of the Wi-Fi network you're connected to. macOS requires this permission to reveal the network name.</string>
    <key>NSLocationWhenInUseUsageDescription</key><string>Geraldine uses your location only to read the name of the Wi-Fi network you're connected to. macOS requires this permission to reveal the network name.</string>
</dict>
</plist>
PLIST

# Opens Geraldine as soon as the desktop is up. See EarlyLoginAgent.swift.
cat > "$CONTENTS/Library/LaunchAgents/$EARLY_LOGIN_LABEL.plist" <<AGENT_PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$EARLY_LOGIN_LABEL</string>
    <key>BundleProgram</key><string>Contents/Helpers/geraldine</string>
    <key>ProgramArguments</key>
    <array>
        <string>Contents/Helpers/geraldine</string>
        <string>$EARLY_LOGIN_ARG</string>
    </array>
    <key>LaunchEvents</key>
    <dict>
        <key>com.apple.notifyd.matching</key>
        <dict>
            <key>desktopUp</key>
            <dict>
                <key>Notification</key><string>com.apple.system.loginwindow.desktopUp</string>
            </dict>
        </dict>
    </dict>
    <key>ProcessType</key><string>Interactive</string>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
AGENT_PLIST
/usr/bin/plutil -lint "$CONTENTS/Library/LaunchAgents/$EARLY_LOGIN_LABEL.plist" >/dev/null

# Ad-hoc sign by default. A Developer ID Application identity keeps Full Disk
# Access and other privacy grants across rebuilds: set CODESIGN_ID (and
# NOTARY_PROFILE for notarization) in the environment or in a git-ignored
# build.local.sh beside this script.
[ -f "$SRC_DIR/build.local.sh" ] && . "$SRC_DIR/build.local.sh"
CODESIGN_ID="${CODESIGN_ID:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
ENT="$SRC_DIR/Geraldine.entitlements"
if [ "$UPDATE_CHANNEL" != "none" ] && [ "$CODESIGN_ID" = "-" ]; then
  # Sparkle only installs an update signed by the same team as the running
  # app, and an ad-hoc signature would also reset privacy grants.
  echo "✗ The $UPDATE_CHANNEL update channel needs a Developer ID identity in CODESIGN_ID" >&2
  exit 1
fi

# Inside out, as Sparkle documents for Developer ID: each helper, then the
# framework. The app's own signature then seals the finished framework.
sign_sparkle_framework() {
  local framework="$1/Contents/Frameworks/Sparkle.framework"
  local current="$framework/Versions/Current"
  local -a sign_args=(--force --options runtime --sign "$CODESIGN_ID")

  echo "▸ Signing Sparkle.framework as: $CODESIGN_ID"
  codesign "${sign_args[@]}" "$current/XPCServices/Installer.xpc"
  codesign "${sign_args[@]}" --preserve-metadata=entitlements "$current/XPCServices/Downloader.xpc"
  codesign "${sign_args[@]}" "$current/Autoupdate"
  codesign "${sign_args[@]}" "$current/Updater.app"
  codesign "${sign_args[@]}" "$framework"
}
sign_and_verify() {
  local app="$1"
  local adhoc_entitlements="$ROOT/Geraldine.adhoc.entitlements"
  local -a sign_args=(--force --options runtime)
  if [ "$CODESIGN_ID" = "-" ]; then
    # The hardened runtime only loads frameworks signed by the app's own team,
    # and an ad-hoc signature has no team. A local ad-hoc build relaxes that
    # one check so it can load its own embedded Sparkle.framework. Developer
    # ID builds keep full library validation and the checked-in entitlements.
    if [ -f "$ENT" ]; then
      cp "$ENT" "$adhoc_entitlements"
    else
      /usr/bin/plutil -create xml1 "$adhoc_entitlements"
    fi
    /usr/libexec/PlistBuddy -c 'Add :com.apple.security.cs.disable-library-validation bool true' \
      "$adhoc_entitlements" >/dev/null
    sign_args+=(--entitlements "$adhoc_entitlements")
  elif [ -f "$ENT" ]; then
    sign_args+=(--entitlements "$ENT")
  fi

  # Older/ad-hoc signing passes can leave a legacy resource seal here. Modern
  # app bundles should only carry Contents/_CodeSignature/CodeResources.
  /bin/rm -f "$app/Contents/CodeResources" 2>/dev/null || true

  echo "▸ Signing $app as: $CODESIGN_ID"
  /usr/bin/xattr -cr "$app" 2>/dev/null || true
  codesign "${sign_args[@]}" --identifier "$BUNDLE_ID" --sign "$CODESIGN_ID" "$app"
  codesign --verify --deep --strict --verbose=1 "$app" || { echo "✗ signature verification failed"; exit 1; }
}

verify_bundle_provenance() {
  local app="$1"
  local plist="$app/Contents/Info.plist"
  local actual_commit actual_dirty actual_config actual_date

  actual_commit="$(/usr/libexec/PlistBuddy -c 'Print :GeraldineBuildCommit' "$plist" 2>/dev/null || true)"
  actual_dirty="$(/usr/libexec/PlistBuddy -c 'Print :GeraldineBuildDirty' "$plist" 2>/dev/null || true)"
  actual_config="$(/usr/libexec/PlistBuddy -c 'Print :GeraldineBuildConfiguration' "$plist" 2>/dev/null || true)"
  actual_date="$(/usr/libexec/PlistBuddy -c 'Print :GeraldineBuildDate' "$plist" 2>/dev/null || true)"

  if [ "$GIT_COMMIT" != "unknown" ] && [ "$actual_commit" != "$GIT_COMMIT" ]; then
    echo "✗ $app does not match the source revision that was just built." >&2
    echo "  expected: $GIT_COMMIT" >&2
    echo "  actual:   ${actual_commit:-missing}" >&2
    exit 1
  fi
  if [ "$GIT_DIRTY" != "unknown" ] && [ "$actual_dirty" != "$GIT_DIRTY" ]; then
    echo "✗ $app has mismatched dirty-state provenance." >&2
    echo "  expected: $GIT_DIRTY" >&2
    echo "  actual:   ${actual_dirty:-missing}" >&2
    exit 1
  fi
  if [ "$actual_config" != "$CONFIG" ]; then
    echo "✗ $app has mismatched build configuration provenance." >&2
    echo "  expected: $CONFIG" >&2
    echo "  actual:   ${actual_config:-missing}" >&2
    exit 1
  fi
  if [ "$actual_date" != "$BUILD_DATE" ]; then
    echo "✗ $app has mismatched build timestamp provenance." >&2
    echo "  expected: $BUILD_DATE" >&2
    echo "  actual:   ${actual_date:-missing}" >&2
    exit 1
  fi

  echo "✓ Build provenance: $GIT_COMMIT_SHORT$GIT_DIRTY_SUFFIX ($CONFIG, $BUILD_DATE)"
}

notarize_app_bundle() {
  local app="$1"
  local notary_dir zip_path

  if [ -z "$NOTARY_PROFILE" ]; then
    echo "✗ Set NOTARY_PROFILE to an xcrun notarytool keychain profile before notarizing" >&2
    exit 1
  fi

  if ! /usr/bin/command -v xcrun >/dev/null 2>&1; then
    echo "✗ xcrun is required for notarization" >&2
    exit 1
  fi

  notary_dir="$(mktemp -d "${TMPDIR:-/tmp}/geraldine-notary.XXXXXX")"
  zip_path="$notary_dir/$APP_NAME.zip"

  echo "▸ Preparing notarization archive: $zip_path"
  ditto -c -k --keepParent "$app" "$zip_path"

  echo "▸ Submitting $APP_NAME.app to Apple notary service with profile: $NOTARY_PROFILE"
  xcrun notarytool submit "$zip_path" --keychain-profile "$NOTARY_PROFILE" --wait

  echo "▸ Stapling notarization ticket…"
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
}

app_is_running() {
  local running
  running=$(/usr/bin/osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null || echo false)
  [ "$running" = "true" ]
}

rss_for_pid() {
  /bin/ps -o rss= -p "$1" 2>/dev/null | /usr/bin/awk '{print $1}'
}

check_launch_policy() {
  if ! /usr/bin/command -v syspolicy_check >/dev/null 2>&1; then
    return 0
  fi

  local policy_output
  if policy_output="$(syspolicy_check distribution "$APP" 2>&1)"; then
    return 0
  fi

  echo "$policy_output" >&2
  echo "✗ $APP_NAME.app failed macOS launch policy checks; not opening a process that macOS will block." >&2
  exit 1
}

quit_running_app() {
  if ! app_is_running; then
    return 0
  fi

  /usr/bin/osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for attempt in {1..40}; do
    if ! app_is_running; then
      return 0
    fi
    sleep 0.25
  done

  echo "✗ $APP_NAME did not quit in time; not reopening over a running instance" >&2
  exit 1
}

launch_app_bundle() {
  local pid=""
  local rss=0

  /usr/bin/open "$APP"
  for attempt in {1..20}; do
    pid="$(/usr/bin/pgrep -f "$APP/Contents/MacOS/$APP_NAME" 2>/dev/null | /usr/bin/head -n 1 || true)"
    if [ -n "$pid" ]; then
      rss="$(rss_for_pid "$pid")"
      if [ "${rss:-0}" -gt 8192 ]; then
        echo "✓ Relaunched: $APP"
        return 0
      fi
    fi
    sleep 0.25
  done

  if [ -n "$pid" ] && [ "${rss:-0}" -le 1024 ]; then
    echo "▸ LaunchServices started a pre-main stalled process (pid $pid); stopping it…"
    /bin/kill "$pid" >/dev/null 2>&1 || true
  fi

  return 1
}

echo "▸ Signing helper as: $CODESIGN_ID"
codesign --force --options runtime --identifier "$BUNDLE_ID.helper" \
  --sign "$CODESIGN_ID" "$CONTENTS/Helpers/geraldine"
sign_sparkle_framework "$APP"

sign_and_verify "$APP"
verify_bundle_provenance "$APP"
echo "✓ Built & signed: $APP"

if [ "$DO_INSTALL" -eq 1 ]; then
  if app_is_running; then
    echo "▸ Quitting running $APP_NAME before install…"
    quit_running_app
  fi
  echo "▸ Installing to /Applications…"
  # Keep the bundle root stable so macOS privacy grants are less likely to be
  # disturbed during local rebuilds.
  rsync -a --delete "$APP/" "/Applications/$APP_NAME.app/"
  APP="/Applications/$APP_NAME.app"
  sign_and_verify "$APP"
  verify_bundle_provenance "$APP"
  if [ "$DO_NOTARIZE" -eq 1 ]; then
    notarize_app_bundle "$APP"
  fi
  echo "✓ Installed & signed: $APP"
fi

if [ "$DO_INSTALL" -ne 1 ] && [ "$DO_NOTARIZE" -eq 1 ]; then
  notarize_app_bundle "$APP"
fi

if [ "$DO_RUN" -eq 1 ]; then
  echo "▸ Relaunching…"
  quit_running_app
  if [ "$DO_NOTARIZE" -eq 1 ]; then
    check_launch_policy
  fi
  if ! launch_app_bundle; then
    echo "✗ $APP_NAME.app did not initialize after LaunchServices started it" >&2
    echo "  The stalled process was stopped; no alternate executable was launched." >&2
    exit 1
  fi
fi
