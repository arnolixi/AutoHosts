#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="$PWD/build/AutoHosts.app"
mkdir -p "$PWD/.build" "$PWD/build"
stage="$(mktemp -d "$PWD/.build/bundle.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/AutoHosts.app"
bundle="$app/Contents"
cache="$PWD/.build/modules"
mkdir -p "$cache" "$bundle/MacOS" "$bundle/Library/LaunchDaemons" "$bundle/Resources"
opts=(-swift-version 5 -Osize -whole-module-optimization -Xlinker -dead_strip -module-cache-path "$cache")
architectures=("$(uname -m)")
if [[ "${AUTOHOSTS_UNIVERSAL:-0}" == 1 ]]; then architectures=(arm64 x86_64); fi
compile() {
    local output="$1" arch
    shift
    local slices=()
    for arch in "${architectures[@]}"; do
        local slice="$PWD/.build/$(basename "$output")-$arch"
        xcrun swiftc "${opts[@]}" -target "$arch-apple-macos14.0" "$@" -o "$slice"
        # Keep runtime/exported symbols; remove local symbols before code signing.
        xcrun strip -x "$slice"
        slices+=("$slice")
    done
    if [[ ${#slices[@]} == 1 ]]; then cp "${slices[0]}" "$output"; else lipo -create "${slices[@]}" -output "$output"; fi
}
identity="${AUTOHOSTS_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    # Reuse the installer's identity so a later local build can still write hosts.
    identity="$(security find-identity -v -p codesigning | awk '/"AutoHosts Local Signing"$/ { print $2 }')"
    if [[ -z "$identity" ]]; then identity="-"; fi
fi
generated="$PWD/.build/BuildSigner.swift"
if [[ "$identity" != "-" ]]; then
    if [[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        fingerprint="$identity"
    else
        fingerprint="$(security find-identity -v -p codesigning | awk -v identity="$identity" 'index($0, "\"" identity "\"") { print $2 }')"
    fi
    [[ "$fingerprint" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "无法唯一确定签名证书，请检查签名身份。"; exit 1; }
    printf 'enum BuildSigner { static let fingerprint = "%s" }\n' "$fingerprint" > "$generated"
    opts+=(-D AUTOHOSTS_SIGNED_BUILD)
    identity="$fingerprint"
else
    printf '// Ad hoc build.\n' > "$generated"
    printf '%s\n' '提示：当前为临时签名预览版，无法写入系统 hosts。请运行 安装 AutoHosts.command 安装完整版本。' >&2
fi
# Keep an unchanged, signed helper across UI-only builds. macOS binds its grant to that executable.
writer="$bundle/MacOS/AutoHostsWriter"
previous_writer="$output/Contents/MacOS/AutoHostsWriter"
stamp="$PWD/.build/signed-writer.sha256"
writer_key="$({ echo "${architectures[*]}"; shasum -a 256 Sources/Core/*.swift Sources/Helper/*.swift "$generated" Scripts/build.sh; xcrun swiftc --version; xcrun --show-sdk-build-version; } | shasum -a 256 | cut -d' ' -f1)"
if [[ -x "$previous_writer" && -f "$stamp" && "$(cat "$stamp")" == "$writer_key" ]] && codesign --verify --strict "$previous_writer" 2>/dev/null; then
    cp "$previous_writer" "$writer"
else
    compile "$writer" "$generated" Sources/Core/*.swift Sources/Helper/main.swift
    chmod 755 "$writer"
    codesign --force --options runtime --timestamp=none --sign "$identity" --identifier local.autohosts.writer "$writer"
fi
compile "$bundle/MacOS/AutoHosts" "$generated" Sources/Core/*.swift Sources/App/*.swift
xcrun swift -module-cache-path "$cache" Scripts/Icon.swift "$bundle/Resources/AutoHosts.icns"
cp Resources/Info.plist "$bundle/"
cdhash="$(codesign -dvvv "$writer" 2>&1 | awk -F= '/^CDHash=/{print $2}')"
[[ "$cdhash" =~ ^[0-9a-fA-F]{40}$ ]] || { echo "无法识别写入服务的代码签名版本。"; exit 1; }
mach_name="local.autohosts.writer.r$cdhash"
plutil -insert AutoHostsMachService -string "$mach_name" "$bundle/Info.plist"
daemons="$bundle/Library/LaunchDaemons"
# The stable plist is used only to unregister installations from before versioned service labels.
cp Resources/local.autohosts.writer.plist "$daemons/"
versioned="$daemons/$mach_name.plist"
sed "s/local.autohosts.writer/$mach_name/g" Resources/local.autohosts.writer.plist > "$versioned"
plutil -insert ProgramArguments -json "[\"AutoHostsWriter\",\"$mach_name\"]" "$versioned"
chmod 755 "$bundle/MacOS/AutoHostsWriter" "$bundle/MacOS/AutoHosts"
codesign --force --options runtime --timestamp=none --sign "$identity" "$app"
codesign --verify --strict --deep "$app"
# Publish only the verified bundle. A clean staging directory excludes stale resources.
if [[ -e "$output" ]]; then mv "$output" "$stage/previous.app"; fi
if ! mv "$app" "$output"; then
    if [[ -d "$stage/previous.app" ]] && ! mv "$stage/previous.app" "$output"; then
        trap - EXIT
        printf '无法恢复旧构建，已保留在 %s\n' "$stage/previous.app" >&2
    fi
    exit 1
fi
printf '%s\n' "$writer_key" > "$stamp"
printf '%s\n' "$output"
