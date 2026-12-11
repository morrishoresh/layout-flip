#!/bin/bash
# Builds LayoutFlip.app into ./build. Pass --install to copy it to /Applications.
# Signs ad hoc unless --bundle-id or --cert IDENTITY is given.
set -euo pipefail
cd "$(dirname "$0")"

USAGE="Usage: $0 [--install] [--adhoc | --bundle-id | --cert IDENTITY]"
INSTALL=false
# Signing: ad hoc by default. Permissions (Accessibility, Keychain) are tied to the designated requirement:
#   --adhoc      the build's hash, so they are lost on every rebuild
#   --bundle-id  ad hoc, with the bundle identifier as the requirement
#   --cert       IDENTITY, a certificate in the keychain
SIGN_MODE=adhoc
SIGN_IDENTITY=
while [[ $# -gt 0 ]]; do
    case "$1" in
        --install) INSTALL=true ;;
        --adhoc) SIGN_MODE=adhoc ;;
        --bundle-id) SIGN_MODE=bundle-id ;;
        --cert)
            [[ $# -ge 2 ]] || { echo "$USAGE" >&2; exit 2; }
            SIGN_MODE=cert
            SIGN_IDENTITY=$2
            shift
            ;;
        *) echo "$USAGE" >&2; exit 2 ;;
    esac
    shift
done

# Signs the bundle or binary $1 as SIGN_MODE says; further arguments go to codesign.
sign() {
    local target=$1
    shift
    case "$SIGN_MODE" in
        adhoc) codesign --force --sign - "$@" "$target" ;;
        cert) codesign --force --sign "$SIGN_IDENTITY" "$@" "$target" ;;
        bundle-id)
            local id="" args=("$@") i
            if [[ -d "$target" ]]; then
                id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$target/Contents/Info.plist")
            fi
            for ((i = 0; i < ${#args[@]}; i++)); do
                [[ "${args[i]}" == --identifier ]] && id=${args[i + 1]}
            done
            codesign --force --sign - --requirements "=designated => identifier \"$id\"" "$@" "$target"
            ;;
    esac
}

swift build -c release

APP=build/LayoutFlip.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O Tools/IconRenderer/main.swift -o build/icon-renderer
build/icon-renderer appicon build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
cp .build/release/LayoutFlip "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"
cp shell/layout-flip.zsh "$APP/Contents/Resources/"
# The Claude Code mod, without its tests and the files Claude Code generates in it.
rsync -a --exclude '*.test.ts' --exclude tsconfig.json --exclude types claude-code/ "$APP/Contents/Resources/claude-code/"
sign "$APP"
echo "Built $APP"

if $INSTALL; then
    pkill -x LayoutFlip || true
    rm -rf /Applications/LayoutFlip.app
    cp -R "$APP" /Applications/
    # Register the app and refresh the Services menu so "Convert Keyboard Layout" shows up.
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/LayoutFlip.app
    /System/Library/CoreServices/pbs -update
    echo "Installed /Applications/LayoutFlip.app"

    if command -v claude >/dev/null; then
        # Claude Code writes into the plugin folders it loads, so the mod runs from a copy outside the signed bundle.
        MOD="$HOME/Library/Application Support/LayoutFlip/claude-code"
        rm -rf "$MOD"
        mkdir -p "$(dirname "$MOD")"
        cp -R /Applications/LayoutFlip.app/Contents/Resources/claude-code "$MOD"
        python3 Tools/register-claude-mod.py "$MOD"
        echo "Installed the Claude Code mod to $MOD"
    fi
fi
