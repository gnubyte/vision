#!/bin/bash
# Assemble the SPM executable into a launchable macOS .app bundle.
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/Vision.app"
BIN_NAME="Vision"

echo "==> building ($CONFIG)"
# swift build writes its compiler errors to stdout: keep it quiet, but print all of it when the build fails.
if ! BUILD_OUTPUT="$(swift build -c "$CONFIG" --package-path "$ROOT")"; then
  printf '%s\n' "$BUILD_OUTPUT" >&2
  echo "swift build -c $CONFIG failed" >&2
  exit 1
fi

BIN="$(swift build -c "$CONFIG" --package-path "$ROOT" --show-bin-path)/$BIN_NAME"
[ -f "$BIN" ] || { echo "missing binary: $BIN" >&2; exit 1; }

# Siri and Shortcuts know the app's actions (SiriIntents.swift) only from Contents/Resources/Metadata.appintents,
# which Xcode generates and SwiftPM doesn't. The compiler writes each intent's constant values (.swiftconstvalues):
# Swift Build, SwiftPM's default build system, does that by itself; the older native one is asked to with
# -emit-const-values. appintentsmetadataprocessor turns them into the metadata. Never fatal: without it the app
# works and vision:// links still start agents — only Siri and Shortcuts don't list Vision's actions.
AI_WORK="$(mktemp -d)"
trap 'rm -rf "$AI_WORK"' EXIT
appintents_constvalues() {
  local cap; cap="$(printf '%s' "${CONFIG:0:1}" | tr '[:lower:]' '[:upper:]')${CONFIG:1}"
  find "$ROOT/.build" \( -path "*/$cap/Vision-p.build/*" -o -path "*/$cap/VisionMacApp.build/*" \
                        -o -path "*/$CONFIG/VisionMacApp.build/*" \) -name '*.swiftconstvalues' 2>/dev/null |
  while read -r file; do
    # A whole-module build writes one file; a per-file build one per source — skip those left by deleted sources.
    local name; name="$(basename "$file" .swiftconstvalues)"; name="${name%.swift}"
    if [[ "$name" == *-primary ]] || [ -n "$(find "$ROOT/Sources/VisionMacApp" -name "$name.swift" -print -quit)" ]; then
      echo "$file"
    fi
  done
}
appintents_metadata() {
  local tool swiftc
  tool="$(xcrun --find appintentsmetadataprocessor 2>/dev/null)" && swiftc="$(xcrun --find swiftc 2>/dev/null)" || {
    echo "   warning: appintentsmetadataprocessor not found (it comes with Xcode) — Siri and Shortcuts won't list Vision's actions"
    return 0
  }
  appintents_constvalues > "$AI_WORK/constvalues.txt" || true
  if [ ! -s "$AI_WORK/constvalues.txt" ]; then
    printf '%s' '["AppIntent","EntityQuery","AppEntity","TransientEntity","AppEnum","AppShortcutProviding","AppShortcutsProvider","AnyResolverProviding","AppIntentsPackage","DynamicOptionsProvider","_IntentValueRepresentable","_AssistantIntentsProvider","_GenerativeFunctionExtractable"]' > "$AI_WORK/protocols.json"
    swift build -c "$CONFIG" --package-path "$ROOT" -Xswiftc -emit-const-values \
      -Xswiftc -Xfrontend -Xswiftc -const-gather-protocols-file -Xswiftc -Xfrontend -Xswiftc "$AI_WORK/protocols.json" >/dev/null || true
    appintents_constvalues > "$AI_WORK/constvalues.txt" || true
  fi
  if [ ! -s "$AI_WORK/constvalues.txt" ]; then
    echo "   warning: the compiler wrote no App Intents constants — Siri and Shortcuts won't list Vision's actions"
    return 0
  fi
  find "$ROOT/Sources/VisionMacApp" -name '*.swift' > "$AI_WORK/sources.txt"
  mkdir -p "$AI_WORK/Resources"
  "$tool" --force --quiet-warnings \
    --output "$AI_WORK/Resources" \
    --toolchain-dir "$(dirname "$(dirname "$(dirname "$swiftc")")")" \
    --module-name VisionMacApp \
    --sdk-root "$(xcrun --sdk macosx --show-sdk-path)" \
    --xcode-version "$(xcodebuild -version 2>/dev/null | awk '/Build version/ { print $3 }')" \
    --platform-family macOS \
    --deployment-target 14.0 \
    --target-triple "$(uname -m)-apple-macos14.0" \
    --binary-file "$BIN" \
    --dependency-file "$AI_WORK/dependency_info.dat" \
    --stringsdata-file "$AI_WORK/ExtractedAppShortcutsMetadata.stringsdata" \
    --source-file-list "$AI_WORK/sources.txt" \
    --swift-const-vals-list "$AI_WORK/constvalues.txt" >/dev/null 2>"$AI_WORK/processor.log" || {
      echo "   warning: appintentsmetadataprocessor failed — Siri and Shortcuts won't list Vision's actions:"
      sed 's/^/     /' "$AI_WORK/processor.log" | tail -5
      return 0
    }
  if grep -q '"StartAgentIntent"' "$AI_WORK/Resources/Metadata.appintents/extract.actionsdata" 2>/dev/null; then
    echo "==> App Intents metadata: Siri and Shortcuts actions"
  else
    echo "   warning: the App Intents metadata lists no actions — Siri and Shortcuts won't see them"
    rm -rf "$AI_WORK/Resources/Metadata.appintents"
  fi
}
echo "==> App Intents metadata (Siri, Shortcuts)"
appintents_metadata

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Vision"

# Copy the logo assets into the bundle (app icon + in-app logo).
cp "$ROOT/assets/logo/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/assets/logo/logo.png"     "$APP/Contents/Resources/Logo.png"
# Built-in local TTS/ASR: the small helper only; runtimes and models are installed on demand under Application Support.
cp "$ROOT/Sources/VisionMacApp/LocalVoiceRuntime.py" "$APP/Contents/Resources/LocalVoiceRuntime.py"
cp "$ROOT/Sources/VisionMacApp/PocketVoiceRuntime.py" "$APP/Contents/Resources/PocketVoiceRuntime.py"
# Siri and Shortcuts' actions, when the step above made them.
[ -d "$AI_WORK/Resources/Metadata.appintents" ] && cp -R "$AI_WORK/Resources/Metadata.appintents" "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>            <string>Vision</string>
  <key>CFBundleDisplayName</key>     <string>Vision</string>
  <!-- The settings file is named after the identifier (AppIdentity.bundleIdentifier). The first launch brings
       over the settings, data folder and Keychain items of the build before the rename (LaunchMigration). -->
  <key>CFBundleIdentifier</key>      <string>com.503cm.vision.mac</string>
  <key>CFBundleVersion</key>         <string>34</string>
  <key>CFBundleShortVersionString</key> <string>0.29.0</string>
  <key>CFBundlePackageType</key>     <string>APPL</string>
  <key>CFBundleExecutable</key>      <string>Vision</string>
  <key>CFBundleIconFile</key>        <string>AppIcon</string>
  <key>LSMinimumSystemVersion</key>  <string>14.0</string>
  <key>NSHighResolutionCapable</key> <true/>
  <!-- vision:// links (URLCommands.swift): a Shortcuts "Open URL" action, "Hey Siri, <that shortcut>", or a link
       anywhere starts an agent or a /goal, or shows the active agents. Apps other than Shortcuts and Siri get a
       confirmation showing the prompt first. -->
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>    <string>com.503cm.vision.mac.link</string>
      <key>CFBundleTypeRole</key>   <string>Viewer</string>
      <key>CFBundleURLSchemes</key> <array><string>vision</string></array>
    </dict>
  </array>
  <!-- Model servers on your own network (a DGX Spark, vLLM, Ollama, LM Studio)
       speak plain HTTP. NSAllowsLocalNetworking permits loopback, .local, and
       private-range addresses while ATS still governs the public internet. -->
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key> <true/>
  </dict>
  <!-- Newer macOS asks before an app talks to other machines on your network.
       This is the wording of that prompt. -->
  <key>NSLocalNetworkUsageDescription</key>
  <string>Vision connects to the model servers you set up on your network — DGX Sparks, Ollama or LM Studio — and to the Spark Swapper that switches their models.</string>
  <!-- The agent reads and writes the project folder you open, and the
       integrated terminal runs your login shell there. -->
  <key>NSDesktopFolderUsageDescription</key>
  <string>Vision opens project folders you choose so the agent can read and edit them.</string>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>Vision opens project folders you choose so the agent can read and edit them.</string>
  <key>NSDownloadsFolderUsageDescription</key>
  <string>Vision opens project folders you choose so the agent can read and edit them.</string>
  <!-- The computer-use tools (screenshot, ui_tree, keyboard) talk to the
       window server and System Events. These strings appear in the one-time
       macOS prompts; grants live in System Settings → Privacy & Security. -->
  <key>NSAppleEventsUsageDescription</key>
  <string>Vision lets the agent inspect and control apps you approve — window titles, accessibility trees, and keyboard input — to debug what you are building.</string>
  <!-- Voice input (⇧⌘S) and Wanda's explicitly started hands-free loop: the microphone, and Apple's speech
       recognition to turn it into text. Without these keys macOS refuses both. -->
  <key>NSMicrophoneUsageDescription</key>
  <string>Vision listens while voice input or Wanda is on (⇧⌘S), turning what you say into requests. Listening stops when you stop it or leave Wanda.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Vision turns what you say into text for voice input and Wanda — on this Mac when your language allows, otherwise with Apple's speech recognition.</string>
</dict>
</plist>
PLIST

# Sign with a stable identity when this Mac has one, so a rebuild is the same app to macOS: the Keychain stops
# asking for each saved key again and Screen Recording, Accessibility and Microphone grants carry over between
# installs. VISION_SIGN_IDENTITY picks one ("-" forces ad-hoc); otherwise the first valid Developer ID Application,
# then Apple Development, identity in the keychain. Without one (CI), ad-hoc as before.
SIGN_IDENTITY="${VISION_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  for KIND in "Developer ID Application" "Apple Development"; do
    SIGN_IDENTITY="$(printf '%s\n' "$IDENTITIES" | awk -v kind="$KIND" '$0 ~ "\"" kind ":" { print $2; exit }')"
    [ -n "$SIGN_IDENTITY" ] && break
  done
fi
SIGN_ERROR=""
if [ -n "$SIGN_IDENTITY" ] && [ "$SIGN_IDENTITY" != "-" ] \
   && SIGN_ERROR="$(codesign --force --deep --sign "$SIGN_IDENTITY" "$APP" 2>&1)"; then
  echo "==> signed with $(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
else
  if [ -n "$SIGN_IDENTITY" ] && [ "$SIGN_IDENTITY" != "-" ]; then
    echo "   (signing with that identity failed — ad-hoc instead: ${SIGN_ERROR:-no message})"
  fi
  codesign --force --deep --sign - "$APP" 2>/dev/null || echo "   (unsigned — Gatekeeper may prompt on first launch)"
fi

# Build a distributable DMG (app + an Applications drag target).
DMG="$ROOT/build/Vision.dmg"
STAGE="$(mktemp -d)/dmg"
rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
echo "==> building DMG ($DMG)"
hdiutil create -volname "Vision" -srcfolder "$STAGE" -ov -format UDZO -fs HFS+ "$DMG" >/dev/null
rm -rf "$(dirname "$STAGE")"

echo "==> done: $APP"
echo "==> done: $DMG"
