#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# This identity is used only for signing local AutoHosts builds. Its private key stays in the user's keychain.
identity="${AUTOHOSTS_SIGN_IDENTITY:-AutoHosts Local Signing}"
keychain="$(security default-keychain -d user | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//')"
if ! security find-identity -v -p codesigning | grep -F -- "\"$identity\"" >/dev/null; then
    if [[ "$identity" != "AutoHosts Local Signing" ]]; then
        echo "指定的签名身份不可用。"; exit 1
    fi
    original_umask="$(umask)"
    umask 077
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    cat > "$tmp/cert.conf" <<'CERT'
[req]
distinguished_name=dn
x509_extensions=signing
prompt=no
[dn]
CN=AutoHosts Local Signing
[signing]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CERT
    password="$(/usr/bin/openssl rand -hex 24)"
    export AH_P12_PASSWORD="$password"
    /usr/bin/openssl req -new -x509 -newkey rsa:3072 -nodes -days 1825 -config "$tmp/cert.conf" -keyout "$tmp/key.pem" -out "$tmp/cert.pem"
    /usr/bin/openssl pkcs12 -export -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -name "$identity" -out "$tmp/identity.p12" -passout env:AH_P12_PASSWORD
    security import "$tmp/identity.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign
    security add-trusted-cert -r trustRoot -p codeSign -k "$keychain" "$tmp/cert.pem"
    unset AH_P12_PASSWORD password
    umask "$original_umask"
fi
AUTOHOSTS_SIGN_IDENTITY="$identity" ./Scripts/build.sh
dest="/Applications/AutoHosts.app"
stage="$(mktemp -d /Applications/.autohosts-install.XXXXXX)"
ditto build/AutoHosts.app "$stage/AutoHosts.app"
# ditto preserves the old bundle directory timestamp, which can keep the previous Dock icon cached.
touch "$stage/AutoHosts.app"
codesign --verify --deep --strict "$stage/AutoHosts.app"
retire_legacy=false
if [[ -e "$dest" ]]; then
    existing="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$dest/Contents/Info.plist")"
    [[ "$existing" == local.autohosts.app ]] || { echo "目标位置已有其他应用。"; exit 1; }
    old_service="$(plutil -extract AutoHostsMachService raw "$dest/Contents/Info.plist" 2>/dev/null || true)"
    new_service="$(plutil -extract AutoHostsMachService raw "$stage/AutoHosts.app/Contents/Info.plist")"
    if [[ "$old_service" == local.autohosts.writer.r* ]]; then
        if [[ "$old_service" != "$new_service" ]]; then "$dest/Contents/MacOS/AutoHosts" --retire-writer; fi
    elif [[ -f "$dest/Contents/Library/LaunchDaemons/local.autohosts.writer.plist" ]]; then
        retire_legacy=true
    fi
    mv "$dest" "$stage/previous.app"
fi
if ! mv "$stage/AutoHosts.app" "$dest"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$dest"; fi
    exit 1
fi
if [[ "$retire_legacy" == true ]]; then "$dest/Contents/MacOS/AutoHosts" --retire-legacy-writer; fi
if [[ -d "$stage/previous.app" ]]; then rm -rf "$stage/previous.app"; fi
rmdir "$stage"
registrar="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$registrar" ]]; then
    "$registrar" -f "$dest" || echo "AutoHosts 已安装，macOS 暂未刷新应用登记。" >&2
fi
printf '%s\n' "$dest"
