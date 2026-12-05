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
find Payload -type d -name "_CodeSignature" -exec rm -rf {} + 2>/dev/null || true
ldid -S.github/sidelc/LiveContainer_adhoc.xml ./Payload/LiveContainer.app/LiveContainer
for appex in ./Payload/LiveContainer.app/PlugIns/*.appex; do
  [ -d "$appex" ] || continue
  exe_name=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$appex/Info.plist" 2>/dev/null)
  [ -n "$exe_name" ] || exe_name=$(basename "$appex" .appex)
  [ -f "$appex/$exe_name" ] || continue
  ldid -S"" "$appex/$exe_name"
done

# --- Package ----------------------------------------------------------------
zip -r "$scheme.ipa" "Payload" -x "._*" -x ".DS_Store" -x "__MACOSX"
echo "Built $scheme.ipa (official + StikJIT + StikDebug, no SideStore)"
