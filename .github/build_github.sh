# Build script: official LiveContainer + built-in StikJIT (headless + StikDebug),
# NO embedded SideStore. Produces LiveContainer.ipa (the "二合一" clean build).
set -e

# copy lc
wget https://github.com/LiveContainer/dylibify/releases/download/1.0/dylibify
chmod +x dylibify
brew install ldid

# move lc to working folder
mv "$archive_path.xcarchive/Products/Applications" Payload

# --- Embed StikDebug 3.2.2 as StikDebugApp.framework (zero extra App ID) -----
# The archive already contains StikJIT.framework + StikJITHeadless.framework
# (linked at compile time). StikDebug is a full App embedded at package time.
wget https://github.com/StikDebug/StikDebug/releases/download/3.2.2/StikDebug-3.2.2.ipa
mkdir -p tmp_sd
unzip -o StikDebug-3.2.2.ipa -d tmp_sd
mv ./tmp_sd/Payload/StikDebug.app ./Payload/LiveContainer.app/Frameworks/StikDebugApp.framework
./dylibify ./Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/StikDebug \
           ./Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/StikDebug.dylib
rm ./Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/StikDebug
mv ./Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/StikDebug.dylib \
   ./Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/StikDebug
ldid -S"" ./Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/StikDebug
cp ./.github/stikdebug/LCAppInfo.plist ./Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/

# --- Sign -------------------------------------------------------------------
# Extensions MUST carry the real entitlements (app groups, increased-memory-limit,
# keychain groups). Signing them with an empty entitlement set (-S"") makes the
# extension install without its shared container, so the host cannot locate
# LiveProcess.appex at runtime -> "helper extension was not found".
find Payload -type d -name "_CodeSignature" -exec rm -rf {} + 2>/dev/null || true

ADHOC_APP_ENTITLEMENTS=.github/sidelc/LiveContainer_adhoc.xml

write_appex_entitlements() {
  appex_bundle_id="$1"
  appex_out="$2"
  # LiveProcess carries a richer set (increased-memory-limit, HealthKit, 128 keychain
  # groups). Re-signing it with the generic four-key template wipes those.
  case "$appex_bundle_id" in
    *.LiveProcess)
      if [ -f .github/sidelc/LiveProcess_adhoc.xml ]; then
        sed "s/__APPEX_BUNDLE_ID__/$appex_bundle_id/" .github/sidelc/LiveProcess_adhoc.xml > "$appex_out"
        return 0
      fi
      ;;
  esac
  cat > "$appex_out" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>application-identifier</key>
	<string>AAAAA11111.${appex_bundle_id}</string>
	<key>com.apple.developer.team-identifier</key>
	<string>AAAAA11111</string>
	<key>com.apple.security.application-groups</key>
	<array>
		<string>group.com.SideStore.SideStore</string>
		<string>group.com.rileytestut.AltStore</string>
	</array>
	<key>get-task-allow</key>
	<true/>
</dict>
</plist>
PLIST
}

sign_app_groups() {
  [ -f "$ADHOC_APP_ENTITLEMENTS" ] || return 0
  ldid -S"$ADHOC_APP_ENTITLEMENTS" Payload/LiveContainer.app/LiveContainer
  for appex in Payload/LiveContainer.app/PlugIns/*.appex; do
    [ -d "$appex" ] || continue
    # The executable name may differ from the bundle name, so ask Info.plist.
    exe_name=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$appex/Info.plist" 2>/dev/null)
    [ -n "$exe_name" ] || exe_name=$(basename "$appex" .appex)
    [ -f "$appex/$exe_name" ] || continue
    appex_bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$appex/Info.plist" 2>/dev/null)
    [ -n "$appex_bundle_id" ] || appex_bundle_id="com.kdt.livecontainer.$exe_name"
    write_appex_entitlements "$appex_bundle_id" "/tmp/ent_$exe_name.plist"
    ldid -S"/tmp/ent_$exe_name.plist" "$appex/$exe_name"
  done
}

sign_app_groups

# --- Package ----------------------------------------------------------------
zip -r "$scheme.ipa" "Payload" -x "._*" -x ".DS_Store" -x "__MACOSX"
echo "Built $scheme.ipa (official + StikJIT + StikDebug, no SideStore)"
