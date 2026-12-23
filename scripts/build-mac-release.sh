#!/usr/bin/env bash
set -euo pipefail

repo_root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
script_dir="$repo_root/scripts"
package_dir="$repo_root/apps/mac"
product_name="TermRelay"
bundle_id="com.termrelay.mac"
version="0.1.0"
build_number="$(date -u +%Y%m%d%H%M)"
output_dir="$repo_root/dist/termrelay-mac"
run_tests=false
allow_dirty=false
local_signing_identity="TermRelay Local Code Signing"
signing_identity="${TERMRELAY_SIGNING_IDENTITY:-}"
swift_build_options=(--disable-sandbox)

usage() {
  cat <<'EOF'
Usage: scripts/build-mac-release.sh [options]

Builds and signs a macOS app bundle, then packages ZIP and DMG artifacts.
The default local signing identity is created once and reused for updates.

Options:
  --version VERSION       Marketing version, such as 0.1.0 (default: 0.1.0)
  --build-number NUMBER   Numeric build number (default: UTC timestamp)
  --bundle-id ID          Bundle identifier (default: com.termrelay.mac)
  --output-dir PATH       Artifact directory (default: dist/termrelay-mac)
  --signing-identity ID   Override the local signing identity (no ad-hoc signing)
  --run-tests             Run swift test before the Release build (requires XCTest)
  --allow-dirty           Allow packaging uncommitted workspace changes
  -h, --help              Show this help

Examples:
  scripts/build-mac-release.sh --version 0.1.0
  scripts/build-mac-release.sh --version 0.1.0 --allow-dirty

If GitHub access requires the local proxy, export it before running:
  export HTTPS_PROXY=http://127.0.0.1:7890
  export HTTP_PROXY=http://127.0.0.1:7890
  export ALL_PROXY=socks5h://127.0.0.1:7890
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || { echo "--version requires a value" >&2; exit 2; }
      version="$2"
      shift 2
      ;;
    --build-number)
      [ "$#" -ge 2 ] || { echo "--build-number requires a value" >&2; exit 2; }
      build_number="$2"
      shift 2
      ;;
    --bundle-id)
      [ "$#" -ge 2 ] || { echo "--bundle-id requires a value" >&2; exit 2; }
      bundle_id="$2"
      shift 2
      ;;
    --output-dir)
      [ "$#" -ge 2 ] || { echo "--output-dir requires a path" >&2; exit 2; }
      output_dir="$2"
      shift 2
      ;;
    --signing-identity)
      [ "$#" -ge 2 ] || { echo "--signing-identity requires a value" >&2; exit 2; }
      signing_identity="$2"
      shift 2
      ;;
    --run-tests)
      run_tests=true
      shift
      ;;
    --allow-dirty)
      allow_dirty=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  echo "Invalid version: $version (expected a numeric version such as 0.1.0)" >&2
  exit 2
fi
if [[ ! "$build_number" =~ ^[0-9]+$ ]]; then
  echo "Invalid build number: $build_number (digits only)" >&2
  exit 2
fi
if [[ ! "$bundle_id" =~ ^[A-Za-z0-9][A-Za-z0-9.-]+$ ]]; then
  echo "Invalid bundle identifier: $bundle_id" >&2
  exit 2
fi
case "$output_dir" in
  /*) ;;
  *) output_dir="$repo_root/$output_dir" ;;
esac

configure_xcode_toolchain() {
  local selected_developer_dir=""
  local candidate=""

  if selected_developer_dir="$(xcode-select -p 2>/dev/null)" &&
     DEVELOPER_DIR="$selected_developer_dir" xcrun --find metal >/dev/null 2>&1; then
    export DEVELOPER_DIR="$selected_developer_dir"
  else
    for candidate in /Applications/Xcode.app/Contents/Developer \
      "$HOME"/Applications/Xcode.app/Contents/Developer; do
      if [[ -d "$candidate" ]] && DEVELOPER_DIR="$candidate" xcrun --find metal >/dev/null 2>&1; then
        export DEVELOPER_DIR="$candidate"
        break
      fi
    done
  fi

  if [[ -z "${DEVELOPER_DIR:-}" ]] || ! xcrun --find metal >/dev/null 2>&1; then
    echo "A full Xcode installation with the Metal compiler is required." >&2
    echo "Select the installed Xcode toolchain, then retry:" >&2
    echo "  sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer" >&2
    exit 1
  fi

  if ! xcrun metal --version >/dev/null 2>&1; then
    echo "Xcode is selected, but its Metal Toolchain is not available." >&2
    echo "Install the Xcode component, then retry:" >&2
    echo "  xcodebuild -downloadComponent MetalToolchain" >&2
    exit 1
  fi

  # Some Xcode releases can invoke Metal through xcrun but leave the direct
  # compiler shim used by Swift Build unable to locate the downloaded toolchain.
  if ! "$(xcrun --find metal)" --version >/dev/null 2>&1; then
    echo "Xcode's direct Metal compiler shim is unavailable; using SwiftPM's native build system." >&2
    swift_build_options+=(--build-system native)
  fi

  echo "Using Xcode toolchain: $DEVELOPER_DIR"
}

run_swift_with_metal_retry() (
  local build_log status
  build_log="$(mktemp "${TMPDIR:-/tmp}/termrelay-mac-build.XXXXXX")"
  trap 'rm -f "$build_log"' EXIT

  if swift "$@" 2>&1 | tee "$build_log"; then
    return 0
  else
    status=$?
  fi

  # Swift Build can cache the absolute path to a previous Metal asset mount.
  if ! grep -Eq "unable to spawn process '.*/Metal\.xctoolchain/usr/bin/metal' \(No such file or directory\)" "$build_log" ||
     ! xcrun metal --version >/dev/null 2>&1; then
    return "$status"
  fi

  echo "Cached Metal compiler path is unavailable. Cleaning SwiftPM build outputs and retrying once ..." >&2
  swift package --package-path "$package_dir" clean
  swift "$@"
)

for command in cmake codesign ditto git hdiutil iconutil ninja plutil security shasum sips swift tee xattr xcode-select xcrun; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "Required command is missing: $command" >&2
    exit 1
  }
done

if [ "$signing_identity" = "-" ]; then
  echo "Ad-hoc signing is not supported for releases because it does not preserve macOS permissions across updates." >&2
  exit 1
fi

configure_xcode_toolchain

if [ "$allow_dirty" = false ] && [ -n "$(git -C "$repo_root" status --porcelain)" ]; then
  echo "Workspace has uncommitted changes. Commit them or pass --allow-dirty." >&2
  exit 1
fi

installed_requirements=()
for installed_app in "/Applications/$product_name.app" "$HOME/Applications/$product_name.app"; do
  installed_plist="$installed_app/Contents/Info.plist"
  [ -f "$installed_plist" ] || continue
  installed_bundle_id="$(plutil -extract CFBundleIdentifier raw "$installed_plist")"
  if [ "$installed_bundle_id" != "$bundle_id" ]; then
    continue
  fi
  if ! installed_signature="$(codesign -dv "$installed_app" 2>&1)"; then
    echo "Could not read the signature of $installed_app: $installed_signature" >&2
    exit 1
  fi
  if grep -qx 'Signature=adhoc' <<< "$installed_signature"; then
    continue
  fi
  if ! requirement="$(codesign -dr- "$installed_app" 2>&1 | sed -n 's/^designated => //p')" ||
     [ -z "$requirement" ]; then
    echo "Could not read the designated signing requirement of $installed_app." >&2
    exit 1
  fi
  installed_requirements+=("$requirement")
done

if [ -z "$signing_identity" ]; then
  signing_identity="$local_signing_identity"
  available_identities="$(security find-identity -v -p codesigning)"
  if ! grep -Fq "\"$signing_identity\"" <<< "$available_identities"; then
    if [ "${#installed_requirements[@]}" -ne 0 ]; then
      echo "Local signing identity is unavailable: $signing_identity. Restore the original identity or select it with --signing-identity to preserve existing permissions." >&2
      exit 1
    fi
    bash "$script_dir/setup-mac-local-signing.sh"
  fi
fi

if [ "$run_tests" = true ]; then
  echo "Running macOS tests ..."
  run_swift_with_metal_retry test --package-path "$package_dir" "${swift_build_options[@]}"
fi

echo "Building $product_name in Release mode ..."
run_swift_with_metal_retry build --package-path "$package_dir" -c release "${swift_build_options[@]}"
bin_dir="$(swift build --package-path "$package_dir" -c release --show-bin-path "${swift_build_options[@]}")"
executable="$bin_dir/$product_name"
[ -x "$executable" ] || { echo "Release executable not found: $executable" >&2; exit 1; }

architecture="$(uname -m)"
release_name="$product_name-$version-$architecture"
mkdir -p "$output_dir"
release_tmp="$(mktemp -d "${TMPDIR:-/tmp}/termrelay-mac-release.XXXXXX")"
trap 'rm -rf "$release_tmp"' EXIT

app_path="$release_tmp/$product_name.app"
contents_dir="$app_path/Contents"
macos_dir="$contents_dir/MacOS"
resources_dir="$contents_dir/Resources"
mkdir -p "$macos_dir" "$resources_dir"
install -m 755 "$executable" "$macos_dir/$product_name"

peer_build_dir="$package_dir/.build/peer-transport-$architecture"
peer_ssl_root="${OPENSSL_ROOT_DIR:-}"
if [ -z "$peer_ssl_root" ] && command -v brew >/dev/null 2>&1; then
  peer_ssl_root="$(brew --prefix openssl@3 2>/dev/null || true)"
fi
cmake -S "$repo_root/packages/peer-transport" -B "$peer_build_dir" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DOPENSSL_USE_STATIC_LIBS=ON \
  "-DOPENSSL_ROOT_DIR=$peer_ssl_root"
cmake --build "$peer_build_dir" --target termrelay-peer
mkdir -p "$contents_dir/Helpers"
install -m 755 "$peer_build_dir/termrelay-peer" "$contents_dir/Helpers/termrelay-peer"
ditto "$package_dir/scripts/workspace-peer.mjs" "$resources_dir/workspace-peer.mjs"
ditto "$package_dir/scripts/workspace-tools.mjs" "$resources_dir/workspace-tools.mjs"
ditto "$package_dir/scripts/workspace-mcp.mjs" "$resources_dir/workspace-mcp.mjs"

preview_resources="$resources_dir/ChromeFeedback"
mkdir -p "$preview_resources"
ditto "$repo_root/apps/chrome-extension/companion" "$preview_resources/companion"
ditto "$repo_root/apps/chrome-extension/extension" "$preview_resources/extension"

# SwiftPM dependencies may emit resource bundles beside the executable.
while IFS= read -r -d '' resource_bundle; do
  ditto "$resource_bundle" "$resources_dir/$(basename "$resource_bundle")"
done < <(find "$bin_dir" -maxdepth 1 -type d -name '*.bundle' -print0)

icon_master="$package_dir/packaging/AppIcon/TermRelay-AppIcon-1024.png"
[ -f "$icon_master" ] || { echo "App icon master not found: $icon_master" >&2; exit 1; }
iconset_dir="$release_tmp/$product_name.iconset"
mkdir -p "$iconset_dir"
for icon_size in 16 32 128 256 512; do
  retina_size=$((icon_size * 2))
  sips -z "$icon_size" "$icon_size" "$icon_master" \
    --out "$iconset_dir/icon_${icon_size}x${icon_size}.png" >/dev/null
  sips -z "$retina_size" "$retina_size" "$icon_master" \
    --out "$iconset_dir/icon_${icon_size}x${icon_size}@2x.png" >/dev/null
done
iconutil --convert icns --output "$resources_dir/$product_name.icns" "$iconset_dir"

info_plist="$contents_dir/Info.plist"
plutil -create xml1 "$info_plist"
plutil -insert CFBundleDevelopmentRegion -string en "$info_plist"
plutil -insert CFBundleDisplayName -string "$product_name" "$info_plist"
plutil -insert CFBundleExecutable -string "$product_name" "$info_plist"
plutil -insert CFBundleIdentifier -string "$bundle_id" "$info_plist"
plutil -insert CFBundleIconFile -string "$product_name.icns" "$info_plist"
plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$info_plist"
plutil -insert CFBundleName -string "$product_name" "$info_plist"
plutil -insert CFBundlePackageType -string APPL "$info_plist"
plutil -insert CFBundleShortVersionString -string "$version" "$info_plist"
plutil -insert CFBundleVersion -string "$build_number" "$info_plist"
plutil -insert LSApplicationCategoryType -string public.app-category.developer-tools "$info_plist"
plutil -insert LSMinimumSystemVersion -string 14.0 "$info_plist"
plutil -insert NSAppDataUsageDescription \
  -string "TermRelay needs access to data used by terminal and developer tools when you start and manage authorized local sessions." \
  "$info_plist"
plutil -insert NSHighResolutionCapable -bool YES "$info_plist"
plutil -insert NSPrincipalClass -string NSApplication "$info_plist"

# Remove inherited quarantine metadata before signing. A browser/download tool
# may add quarantine again on the user's Mac, which is handled by manual trust.
chmod -R u+w "$app_path"
xattr -cr "$app_path"

echo "Applying signature: $signing_identity"
codesign --force --deep --options runtime --sign "$signing_identity" --timestamp=none "$app_path"
codesign --verify --deep --strict --verbose=2 "$app_path"
for requirement in ${installed_requirements[@]+"${installed_requirements[@]}"}; do
  if ! codesign --verify --test-requirement "=$requirement" "$app_path"; then
    echo "The new build does not match the installed app's signing requirement. Use its original signing identity to preserve permissions." >&2
    exit 1
  fi
done

zip_path="$output_dir/$release_name.zip"
dmg_path="$output_dir/$release_name.dmg"
checksum_path="$output_dir/$release_name.sha256"

rm -f "$zip_path" "$dmg_path" "$checksum_path"
ditto -c -k --sequesterRsrc --keepParent "$app_path" "$zip_path"

dmg_staging="$release_tmp/dmg"
mkdir -p "$dmg_staging"
ditto "$app_path" "$dmg_staging/$product_name.app"
ln -s /Applications "$dmg_staging/Applications"
hdiutil create \
  -volname "$product_name" \
  -srcfolder "$dmg_staging" \
  -format UDZO \
  -ov \
  "$dmg_path" >/dev/null

(
  cd "$output_dir"
  shasum -a 256 "$(basename "$zip_path")" "$(basename "$dmg_path")" > "$(basename "$checksum_path")"
)

echo
echo "macOS release created:"
echo "  $zip_path"
echo "  $dmg_path"
echo "  $checksum_path"
echo
echo "Signature: $signing_identity (not notarized)"
echo "First launch on another Mac:"
echo "  1. Move $product_name.app to Applications."
echo "  2. Control-click the app, choose Open, then confirm Open."
echo "  3. If macOS still blocks it, use System Settings > Privacy & Security > Open Anyway."
