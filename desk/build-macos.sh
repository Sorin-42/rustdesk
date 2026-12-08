#!/usr/bin/env bash
# Desk Gateway: build the operator or the host app on macOS from this (patched) tree.
#
#   desk/build-macos.sh --role user|host [--toolchain DIR] [--out DIR] [--skip-deps]
#
# user: the app people install to open the Macs (DESK_ROLE=operator inside the code; "operator" is
# still accepted here). host: the app on the Mac workers.
#
# Environment (compiled into the app; see src/desk/mod.rs):
#   DESK_K1_KEYS            kid:b64url,...  the mediator's public keys (deskctl init prints them).
#                           Required for --role host. Optional for --role user: without it, people
#                           enter the key in the app next to the server address.
#                           The only server detail built in: no domain names, so moving the
#                           mediator needs no new build. People enter the server address in the app
#                           (or the mediator announces a move); hbbs/hbbr come from its signed answer.
# Optional:
#   DESK_SOURCE_URL         where this build's source is published (AGPL-3.0); shown in the app
#   DESK_API_URL            pre-fills the server address field (e.g. the dev stack)
#   DESK_RENDEZVOUS_SERVER, DESK_RELAY_SERVER, DESK_RS_PUB_KEY
#                           used only until the mediator's first answer
#   DESK_STATE_DIR          host only (default /Library/Application Support/Desk)
#   DESK_UPDATE_PUBKEY      user app: the K8 minisign public key line; turns on the signed updater
#   DESK_APP_BUILD          build stamp the updater compares (default: date -u +%Y%m%d%H%M)
#   DESK_SIGN_IDENTITY      codesign identity (your self-signed K9 certificate); unset = ad-hoc
#   DESK_APP_NAME           the app's name, letters and digits only (default: EntroDesk)
#   DESK_BUNDLE_ID          its bundle identifier (default: com.entrox.entrodesk); keep it stable,
#                           macOS ties the Screen Recording grant to it
#   DESK_HOST_APP_NAME      the host app's name (default: DESK_APP_NAME + "Host", e.g. EntroDeskHost)
#   DESK_HOST_BUNDLE_ID     the host app's bundle id (default: DESK_BUNDLE_ID + ".host")
#                           The two apps never share a name or bundle id: macOS would mix them up
#                           (Launchpad, "Open with", privacy grants) and they'd share a config folder.
#
# Mirrors the upstream macOS job in .github/workflows/flutter-build.yml (Flutter 3.44.9 on arm64,
# 3.24.5 on x86_64, vcpkg at the pinned commit, flutter_rust_bridge 1.80.1, Rust 1.81).
# Used by desk-gateway/mac/build-mac.sh and by .github/workflows/desk-macos.yml.
set -euo pipefail

ROLE=""
SKIP_DEPS=0
SRC="$(cd "$(dirname "$0")/.." && pwd)"
TOOLCHAIN="${DESK_TOOLCHAIN:-$SRC/../desk-toolchain}"
OUT="$SRC/desk/dist"
while [ $# -gt 0 ]; do
  case "$1" in
    --role) ROLE="$2"; shift 2 ;;
    --toolchain) TOOLCHAIN="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --skip-deps) SKIP_DEPS=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$ROLE" in
  user|operator) ROLE=user; CODE_ROLE=operator ;;
  host) CODE_ROLE=host ;;
  *) echo "--role user|host is required" >&2; exit 2 ;;
esac
[ "$(uname -s)" = Darwin ] || { echo "macOS only" >&2; exit 1; }
if [ -z "${DESK_K1_KEYS:-}" ]; then
  [ "$ROLE" = user ] || { echo "missing DESK_K1_KEYS (see the top of this script)" >&2; exit 1; }
  echo "note: no DESK_K1_KEYS; people will enter the server public key in the app" >&2
fi
export DESK_APP_NAME="${DESK_APP_NAME:-EntroDesk}"
# The updater compares builds (every build reports the same version); option_env! in update.rs.
export DESK_APP_BUILD="${DESK_APP_BUILD:-$(date -u +%Y%m%d%H%M)}"
[[ "$DESK_APP_BUILD" =~ ^[1-9][0-9]*$ ]] || { echo "DESK_APP_BUILD must be a number" >&2; exit 1; }
export DESK_BUNDLE_ID="${DESK_BUNDLE_ID:-com.entrox.entrodesk}"
if [ "$ROLE" = host ]; then
  DESK_APP_NAME="${DESK_HOST_APP_NAME:-${DESK_APP_NAME}Host}"
  DESK_BUNDLE_ID="${DESK_HOST_BUNDLE_ID:-${DESK_BUNDLE_ID}.host}"
fi
[[ "$DESK_APP_NAME" =~ ^[A-Za-z][A-Za-z0-9]{0,30}$ ]] || {
  echo "DESK_APP_NAME must be letters and digits (it names launchd jobs and a URL scheme)" >&2; exit 1; }
[[ "$DESK_BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || { echo "DESK_BUNDLE_ID like com.example.desk" >&2; exit 1; }

ARCH="$(uname -m)"
if [ "$ARCH" = arm64 ]; then
  FLUTTER_VERSION="3.44.9"; TRIPLET="arm64-osx"; EXTRA_ARGS="--screencapturekit"; MIN_MACOS="12.3"
else
  FLUTTER_VERSION="3.24.5"; TRIPLET="x64-osx"; EXTRA_ARGS=""; MIN_MACOS=""
fi
MAC_RUST_VERSION="1.81"
VCPKG_COMMIT_ID="$(sed -n 's/^ *VCPKG_COMMIT_ID: *"\([0-9a-f]*\)".*/\1/p' "$SRC/.github/workflows/flutter-build.yml" | head -1)"
FRB_VERSION="1.80.1"
CARGO_EXPAND_VERSION="1.0.95"
mkdir -p "$TOOLCHAIN" "$OUT"
TOOLCHAIN="$(cd "$TOOLCHAIN" && pwd)"
log() { printf '\n== %s\n' "$*"; }

# ---------------------------------------------------------------- toolchain (cached in $TOOLCHAIN)
FLUTTER_DIR="$TOOLCHAIN/flutter-$FLUTTER_VERSION"
NASM_DIR="$TOOLCHAIN/nasm-2.16.03"
export VCPKG_ROOT="$TOOLCHAIN/vcpkg"
export PATH="$FLUTTER_DIR/bin:$HOME/.cargo/bin:$PATH"
# NASM 2.16 (upstream pins it; Homebrew's 3.x breaks aom's x86 assembly). The official build is
# x86-only, so on Apple silicon it needs Rosetta; it is only on PATH when it actually runs.
use_nasm() { if "$NASM_DIR/nasm" -v >/dev/null 2>&1; then export PATH="$NASM_DIR:$PATH"; fi; }
use_nasm
if [ "$SKIP_DEPS" = 0 ]; then
  log "Homebrew packages"
  command -v brew >/dev/null || { echo "Install Homebrew first: https://brew.sh" >&2; exit 1; }
  brew list llvm >/dev/null 2>&1 || brew install llvm
  for p in create-dmg pkg-config cocoapods gnu-sed; do
    brew list "$p" >/dev/null 2>&1 || brew install "$p"
  done
  log "NASM"
  if [ ! -f "$NASM_DIR/nasm" ]; then
    # same pinned zip as upstream CI (aom's vcpkg port requires NASM on every Mac)
    curl -fsSL -o "$TOOLCHAIN/nasm.zip" https://www.nasm.us/pub/nasm/releasebuilds/2.16.03/macosx/nasm-2.16.03-macosx.zip
    (cd "$TOOLCHAIN" && echo "0d29bcd8a5fc617333f4549c7c1f93d1866a4a0915c40359e0a8585bb1a5aa75  nasm.zip" | shasum -a 256 -c -)
    unzip -oq "$TOOLCHAIN/nasm.zip" -d "$TOOLCHAIN" && rm "$TOOLCHAIN/nasm.zip"
  fi
  use_nasm
  if ! nasm -v >/dev/null 2>&1; then
    if [ "$ARCH" = arm64 ]; then
      # No Rosetta: on Apple silicon nothing is assembled with NASM (aom/libvpx/ffmpeg use
      # ARM assembly); vcpkg only has to find one, so Homebrew's NASM 3 is fine here.
      echo "NASM 2.16 needs Rosetta; using Homebrew's nasm instead (not used for ARM code)"
      brew list nasm >/dev/null 2>&1 || brew install nasm
    else
      echo "NASM 2.16 doesn't run on this Mac" >&2; exit 1
    fi
  fi
  nasm -v

  log "Rust $MAC_RUST_VERSION"
  command -v rustup >/dev/null || { echo "Install Rust first: https://rustup.rs" >&2; exit 1; }
  rustup toolchain install "$MAC_RUST_VERSION" --profile minimal --component rustfmt
  rustup toolchain install stable --profile minimal
  if ! cargo expand --version 2>/dev/null | grep -q "$CARGO_EXPAND_VERSION"; then
    cargo +stable install cargo-expand --version "$CARGO_EXPAND_VERSION" --locked
  fi
  if ! flutter_rust_bridge_codegen --version 2>/dev/null | grep -q "$FRB_VERSION"; then
    cargo +stable install flutter_rust_bridge_codegen --version "$FRB_VERSION" --features uuid --locked
  fi

  log "Flutter $FLUTTER_VERSION"
  if [ ! -x "$FLUTTER_DIR/bin/flutter" ]; then
    git clone --depth 1 -b "$FLUTTER_VERSION" https://github.com/flutter/flutter.git "$FLUTTER_DIR"
    (
      cd "$FLUTTER_DIR"
      if [ "$FLUTTER_VERSION" = 3.24.5 ]; then
        git apply "$SRC/.github/patches/flutter_3.24.4_dropdown_menu_enableFilter.diff"
      fi
      # https://github.com/flutter/flutter/issues/133533 (same workaround as upstream CI)
      sed -i '' -e 's/_setFramesEnabledState(false);/\/\/_setFramesEnabledState(false);/g' packages/flutter/lib/src/scheduler/binding.dart
    )
  fi
  flutter --disable-analytics >/dev/null 2>&1 || true
  flutter config --no-analytics >/dev/null 2>&1 || true
  [ "$FLUTTER_VERSION" = 3.44.9 ] && flutter config --no-enable-swift-package-manager >/dev/null
  flutter precache --macos >/dev/null

  log "vcpkg $VCPKG_COMMIT_ID"
  if [ ! -d "$VCPKG_ROOT/.git" ]; then
    git clone https://github.com/microsoft/vcpkg.git "$VCPKG_ROOT"
  fi
  (cd "$VCPKG_ROOT" && git fetch -q origin && git checkout -q "$VCPKG_COMMIT_ID" && ./bootstrap-vcpkg.sh -disableMetrics >/dev/null)
fi

# ---------------------------------------------------------------- source preparation (once per tree)
cd "$SRC"
if [ "$FLUTTER_VERSION" = 3.44.9 ] && [ ! -f desk/.flutter344-patched ]; then
  log "Flutter 3.44 source patches"
  PATH="$(brew --prefix gnu-sed)/libexec/gnubin:$PATH" bash .github/patches/apply_flutter_3.44_source_patches.sh
  touch desk/.flutter344-patched
fi
if [ -n "$MIN_MACOS" ] && [ ! -f desk/.min-macos-patched ]; then
  log "Deployment target $MIN_MACOS (ScreenCaptureKit)"
  sed -i '' -e "s/MACOSX_DEPLOYMENT_TARGET\=[0-9]*.[0-9]*/MACOSX_DEPLOYMENT_TARGET=${MIN_MACOS}/" build.py
  sed -i '' -e "s/platform :osx, '.*'/platform :osx, '${MIN_MACOS}'/" flutter/macos/Podfile
  sed -i '' -e "s/osx_minimum_system_version = \"[0-9]*.[0-9]*\"/osx_minimum_system_version = \"${MIN_MACOS}\"/" Cargo.toml
  sed -i '' -e "s/MACOSX_DEPLOYMENT_TARGET = [0-9]*.[0-9]*;/MACOSX_DEPLOYMENT_TARGET = ${MIN_MACOS};/" flutter/macos/Runner.xcodeproj/project.pbxproj
  touch desk/.min-macos-patched
fi
[ -n "$MIN_MACOS" ] && export MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS"
# Xcode 27 only builds for macOS 12.0 and later, but several plugin pods (FMDB, url_launcher,
# FlutterMacOS…) still ask for 10.13–10.15 and fail the build. Raise those in the Podfile's
# post_install (applied on every `pod install`; safe to run again).
if ! grep -q "Desk Gateway: pod deployment targets" flutter/macos/Podfile; then
  log "Podfile: pod deployment targets >= 12.0 (Xcode 27)"
  python3 - flutter/macos/Podfile <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
hook = "    flutter_additional_macos_build_settings(target)\n"
add = hook + """    # Desk Gateway: pod deployment targets >= 12.0 (Xcode 27 builds nothing older)
    target.build_configurations.each do |config|
      dt = config.build_settings['MACOSX_DEPLOYMENT_TARGET']
      if dt.nil? || Gem::Version.new(dt) < Gem::Version.new('12.0')
        config.build_settings['MACOSX_DEPLOYMENT_TARGET'] = '12.0'
      end
    end
"""
assert s.count(hook) == 1, "Podfile: post_install hook line not found"
open(p, "w").write(s.replace(hook, add))
PY
fi

log "App identity: $DESK_APP_NAME ($DESK_BUNDLE_ID)"
# The same name goes into the Rust side (option_env DESK_APP_NAME): config folder, launchd jobs.
# Rewritten every build, so changing the name in desk-build.env is enough.
python3 - "$DESK_APP_NAME" "$DESK_BUNDLE_ID" "$ROLE" <<'PY'
import re, sys
name, bid, role = sys.argv[1], sys.argv[2], sys.argv[3]
def sub(path, pattern, repl, min_count=1):
    s = open(path).read()
    t, n = re.subn(pattern, repl, s, flags=re.M)
    assert n >= min_count, f"{path}: {pattern!r} not found"
    if t != s:
        open(path, "w").write(t)
sub("flutter/macos/Runner/Configs/AppInfo.xcconfig", r"^PRODUCT_NAME = .*$", f"PRODUCT_NAME = {name}")
sub("flutter/macos/Runner/Configs/AppInfo.xcconfig", r"^PRODUCT_BUNDLE_IDENTIFIER = .*$", f"PRODUCT_BUNDLE_IDENTIFIER = {bid}")
# Get Info / About shows NSHumanReadableCopyright = $(PRODUCT_COPYRIGHT): EntroX, crediting RustDesk
sub("flutter/macos/Runner/Configs/AppInfo.xcconfig", r"^PRODUCT_COPYRIGHT = .*$", "PRODUCT_COPYRIGHT = Copyright © 2026 EntroX. Based on RustDesk (AGPL-3.0).")
sub("flutter/macos/Runner.xcodeproj/project.pbxproj", r"PRODUCT_BUNDLE_IDENTIFIER = [^;]*;", f"PRODUCT_BUNDLE_IDENTIFIER = {bid};", 3)
# URL scheme = the lower-case app name, as Rust's get_uri_prefix() expects. The host app also
# answers <app>-host:// (entrodesk-host://enroll?c=CODE, the admin site's "Open in EntroDesk Host").
sub("flutter/macos/Runner/Info.plist", r"(<key>CFBundleURLName</key>\s*<string>)[^<]*(</string>)", rf"\g<1>{bid}\g<2>")
schemes = [name.lower()] + ([re.sub(r"host$", "", name.lower()) + "-host"] if role == "host" else [])
arr = "".join(f"\n\t\t\t\t<string>{x}</string>" for x in schemes)
sub("flutter/macos/Runner/Info.plist", r"(<key>CFBundleURLSchemes</key>\s*<array>)(\s*<string>[^<]*</string>)+", lambda m: m.group(1) + arr)
# build.py copies the `service` binary into the built .app
sub("build.py", r"Release/[A-Za-z0-9]+\.app/Contents/MacOS/", f"Release/{name}.app/Contents/MacOS/")
PY

log "Flutter packages"
(cd flutter && flutter pub get --enforce-lockfile)

if [ ! -f src/bridge_generated.rs ] || [ src/flutter_ffi.rs -nt src/bridge_generated.rs ]; then
  log "Rust <-> Dart bridge"
  flutter_rust_bridge_codegen --rust-input ./src/flutter_ffi.rs --dart-output ./flutter/lib/generated_bridge.dart \
    --c-output ./flutter/macos/Runner/bridge_generated.h --llvm-path "$(brew --prefix llvm)"
fi

log "vcpkg dependencies ($TRIPLET; the first run takes a while)"
"$VCPKG_ROOT/vcpkg" install --triplet "$TRIPLET" --x-install-root="$VCPKG_ROOT/installed"

# ---------------------------------------------------------------- build
log "$DESK_APP_NAME $ROLE build"
export DESK_ROLE="$CODE_ROLE"
export RUSTUP_TOOLCHAIN="$MAC_RUST_VERSION"
# option_env! values are part of rustc's dep-info: switching role rebuilds only the rustdesk crate.
python3 ./build.py --flutter --hwcodec --unix-file-copy-paste $EXTRA_ARGS

APPN="$DESK_APP_NAME.app"
APP="flutter/build/macos/Build/Products/Release/$APPN"
[ -d "$APP" ] || { echo "build finished without $APP" >&2; exit 1; }
DEST="$OUT/$ROLE"
rm -rf "$DEST" && mkdir -p "$DEST"
ditto "$APP" "$DEST/$APPN"
# The build stamp in Info.plist: mac/sign-app-update.sh and the updater check it against the manifest.
/usr/libexec/PlistBuddy -c "Delete :DeskBuild" "$DEST/$APPN/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :DeskBuild string $DESK_APP_BUILD" "$DEST/$APPN/Contents/Info.plist"
# Always re-sign: build.py copies `service` into the bundle after Xcode signed it, which breaks
# the seal, and an ad-hoc app with the hardened runtime can't load its ad-hoc frameworks unless
# library validation is off (Release.entitlements). Unset DESK_SIGN_IDENTITY = ad-hoc ("-").
SIGN_ID="${DESK_SIGN_IDENTITY:--}"
log "codesign with ${DESK_SIGN_IDENTITY:-ad-hoc}"
codesign --force --deep --options runtime --timestamp=none \
  --entitlements flutter/macos/Runner/Release.entitlements -s "$SIGN_ID" "$DEST/$APPN"
codesign --verify --deep --strict "$DEST/$APPN" || { echo "codesign: $DEST/$APPN doesn't verify" >&2; exit 1; }
codesign -dv "$DEST/$APPN" 2>&1 | grep -E "Identifier|Authority|Signature" || true
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
cat > "$DEST/build-info.json" <<EOF
{"role": "$ROLE", "name": "$DESK_APP_NAME", "bundle_id": "$DESK_BUNDLE_ID", "version": "$VERSION", "build": "$DESK_APP_BUILD", "updater": "$([ -n "${DESK_UPDATE_PUBKEY:-}" ] && echo on || echo off)", "arch": "$ARCH", "flutter": "$FLUTTER_VERSION",
 "api_prefill": "${DESK_API_URL:-}", "source": "${DESK_SOURCE_URL:-}", "commit": "$(git rev-parse --short HEAD)",
 "built": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"}
EOF
if [ "$ROLE" = user ]; then
  DMG="$OUT/$DESK_APP_NAME-$VERSION-macos-$ARCH.dmg"
  log "$(basename "$DMG")"
  rm -f "$DMG"
  create-dmg --volname "$DESK_APP_NAME" --window-size 600 360 --icon-size 96 --icon "$APPN" 160 170 \
    --app-drop-link 440 170 --hide-extension "$APPN" "$DMG" "$DEST/$APPN" ||
    hdiutil create -volname "$DESK_APP_NAME" -srcfolder "$DEST/$APPN" -ov -format UDZO "$DMG"
fi
echo
echo "Built: $DEST/$APPN ($ROLE, $ARCH)"
