#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/build/AutoHosts.app"
bundle="$app/Contents"
cache="$PWD/.build/modules"
mkdir -p "$cache" "$bundle/MacOS" "$bundle/Library/LaunchDaemons" "$bundle/Resources"
opts=(-swift-version 5 -O -whole-module-optimization -module-cache-path "$cache")
sdk="$(./Scripts/sparkle.sh)"
architectures=("$(uname -m)")
if [[ "${AUTOHOSTS_UNIVERSAL:-0}" == 1 ]]; then architectures=(arm64 x86_64); fi
compile() {
    local output="$1" arch
    shift
    local slices=()
    for arch in "${architectures[@]}"; do
        local slice="$PWD/.build/$(basename "$output")-$arch"
        xcrun swiftc "${opts[@]}" -target "$arch-apple-macos14.0" "$@" -o "$slice"
        slices+=("$slice")
    done
    if [[ ${#slices[@]} == 1 ]]; then cp "${slices[0]}" "$output"; else lipo -create "${slices[@]}" -output "$output"; fi
}
identity="${AUTOHOSTS_SIGN_IDENTITY:--}"
generated="$PWD/.build/BuildSigner.swift"
if [[ "$identity" != "-" ]]; then
    fingerprint="$(security find-identity -v -p codesigning | awk -v identity="$identity" '$2 == identity || index($0, "\"" identity "\"") { print $2 }')"
    [[ "$fingerprint" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "无法唯一确定签名证书，请检查签名身份。"; exit 1; }
    printf 'enum BuildSigner { static let fingerprint = "%s" }\n' "$fingerprint" > "$generated"
    opts+=(-D AUTOHOSTS_SIGNED_BUILD)
    identity="$fingerprint"
else
    printf '// Ad hoc build.\n' > "$generated"
fi
# Keep an unchanged, signed helper across UI-only builds. macOS binds its grant to that executable.
writer="$bundle/MacOS/AutoHostsWriter"
stamp="$PWD/.build/signed-writer.sha256"
writer_key="$({ echo "${architectures[*]}"; shasum -a 256 Sources/Core/*.swift Sources/Helper/*.swift "$generated" Scripts/build.sh; xcrun swiftc --version; xcrun --show-sdk-build-version; } | shasum -a 256 | cut -d' ' -f1)"
if [[ ! -x "$writer" || ! -f "$stamp" || "$(cat "$stamp")" != "$writer_key" ]] || ! codesign --verify --strict "$writer" 2>/dev/null; then
    compile "$writer" "$generated" Sources/Core/*.swift Sources/Helper/main.swift
    chmod 755 "$writer"
    codesign --force --options runtime --timestamp=none --sign "$identity" --identifier local.autohosts.writer "$writer"
    printf '%s\n' "$writer_key" > "$stamp"
fi
framework="$bundle/Frameworks/Sparkle.framework"
mkdir -p "$bundle/Frameworks"
ditto "$sdk/Sparkle.framework" "$framework"
for component in "$framework"/Versions/B/XPCServices/*.xpc "$framework"/Versions/B/{Autoupdate,Updater.app} "$framework"; do
    codesign --force --options runtime --timestamp=none --preserve-metadata=entitlements --sign "$identity" "$component"
done
cp "$sdk/LICENSE" "$bundle/Resources/Sparkle-LICENSE.txt"
compile "$bundle/MacOS/AutoHosts" -F "$sdk" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    "$generated" Sources/Core/*.swift Sources/App/*.swift
xcrun swift -module-cache-path "$cache" Scripts/Icon.swift "$bundle/Resources/AutoHosts.icns"
cp Resources/Info.plist "$bundle/"
cdhash="$(codesign -dvvv "$writer" 2>&1 | awk -F= '/^CDHash=/{print $2}')"
[[ "$cdhash" =~ ^[0-9a-fA-F]{40}$ ]] || { echo "无法识别写入服务的代码签名版本。"; exit 1; }
mach_name="local.autohosts.writer.r$cdhash"
plutil -insert AutoHostsMachService -string "$mach_name" "$bundle/Info.plist"
daemons="$bundle/Library/LaunchDaemons"
# The stable plist is used only to unregister installations from before versioned service labels.
cp Resources/local.autohosts.writer.plist "$daemons/"
for prior in "$daemons"/local.autohosts.writer.r*.plist; do
    if [[ -f "$prior" && "$prior" != "$daemons/$mach_name.plist" ]]; then rm "$prior"; fi
done
versioned="$daemons/$mach_name.plist"
sed "s/local.autohosts.writer/$mach_name/g" Resources/local.autohosts.writer.plist > "$versioned"
plutil -insert ProgramArguments -json "[\"AutoHostsWriter\",\"$mach_name\"]" "$versioned"
chmod 755 "$bundle/MacOS/AutoHostsWriter" "$bundle/MacOS/AutoHosts"
codesign --force --options runtime --timestamp=none --sign "$identity" "$app"
codesign --verify --strict --deep "$app"
printf '%s\n' "$app"
