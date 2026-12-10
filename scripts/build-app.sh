#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

version="${SUNSTACK_VERSION:-0.2.0}"
build_number="${SUNSTACK_BUILD_NUMBER:-1}"
output_dir="${SUNSTACK_OUTPUT_DIR:-$PWD/dist}"
identity="${SUNSTACK_SIGN_IDENTITY:--}"
notary_profile="${SUNSTACK_NOTARY_PROFILE:-}"
make_zip="${SUNSTACK_ZIP:-0}"

if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build_number" =~ ^[1-9][0-9]*$ ]]; then
  printf 'Use a major.minor.patch version and a positive integer build number.\n' >&2
  exit 2
fi
if [[ "$make_zip" != 0 && "$make_zip" != 1 ]]; then
  printf 'SUNSTACK_ZIP must be 0 or 1.\n' >&2
  exit 2
fi
if [[ -n "$notary_profile" && "$identity" == - ]]; then
  printf 'A Developer ID Application signing identity is required for notarization.\n' >&2
  exit 2
fi

mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd -P)"
stage="$(mktemp -d "$output_dir/.sunstack-build.XXXXXX")"
app="$stage/Sunstack.app"
final_app="$output_dir/Sunstack.app"
backup="$stage/previous.app"
publish_lock="$output_dir/.sunstack-publish.lock"
publishing=0
cleanup() {
  if [[ ( -e "$backup" || -L "$backup" ) && ! -e "$final_app" && ! -L "$final_app" ]]; then
    if ! mv "$backup" "$final_app"; then
      printf 'Previous app is available at %s\n' "$backup" >&2
      rmdir "$publish_lock"
      return
    fi
  fi
  if [[ "$publishing" == 1 ]]; then
    rmdir "$publish_lock"
  fi
  rm -rf "$stage"
}
trap cleanup EXIT

for arch in arm64 x86_64; do
  swift build -c release --arch "$arch"
done
arm_bin="$(swift build -c release --arch arm64 --show-bin-path)/Sunstack"
intel_bin="$(swift build -c release --arch x86_64 --show-bin-path)/Sunstack"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "$arm_bin" "$intel_bin" -output "$app/Contents/MacOS/Sunstack"
lipo "$app/Contents/MacOS/Sunstack" -verify_arch arm64 x86_64

icon_source="$PWD/Sources/Sunstack/Resources/SunstackIcon.png"
iconset="$stage/SunstackIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
  retina_size=$((size * 2))
  sips -z "$size" "$size" "$icon_source" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$retina_size" "$retina_size" "$icon_source" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil --convert icns --output "$app/Contents/Resources/SunstackIcon.icns" "$iconset"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Sunstack</string>
<key>CFBundleIdentifier</key><string>dev.sunstack.mac</string>
<key>CFBundleName</key><string>Sunstack</string>
<key>CFBundleDisplayName</key><string>晴叠 Sunstack</string>
<key>CFBundleIconFile</key><string>SunstackIcon.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build_number</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeName</key><string>Android Package</string>
<key>CFBundleTypeExtensions</key><array><string>apk</string></array>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
</dict></array>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"

if [[ "$identity" == - ]]; then
  codesign --force --sign - "$app"
else
  codesign --force --options runtime --timestamp --sign "$identity" "$app"
fi
codesign --verify --strict --verbose=2 "$app"

if [[ -n "$notary_profile" ]]; then
  submission="$stage/submission.zip"
  result="$stage/notary-result.json"
  ditto -c -k --keepParent "$app" "$submission"
  if ! xcrun notarytool submit "$submission" --keychain-profile "$notary_profile" --wait --output-format json > "$result" ||
     [[ "$(plutil -extract status raw -o - "$result")" != Accepted ]]; then
    cat "$result" >&2
    exit 1
  fi
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  codesign --verify --strict --verbose=2 "$app"
  spctl --assess --type execute --verbose=2 "$app"
  make_zip=1
fi

zip_name="Sunstack-$version-$build_number.zip"
if [[ "$make_zip" == 1 ]]; then
  ditto -c -k --keepParent "$app" "$stage/$zip_name"
  unzip -tq "$stage/$zip_name"
  ditto -x -k "$stage/$zip_name" "$stage/archive-check"
  codesign --verify --strict "$stage/archive-check/Sunstack.app"
  if [[ -n "$notary_profile" ]]; then
    xcrun stapler validate "$stage/archive-check/Sunstack.app"
  fi
fi

if ! mkdir "$publish_lock"; then
  printf 'Could not lock the output directory to publish the build.\n' >&2
  exit 1
fi
publishing=1
if [[ "$make_zip" == 1 && -d "$output_dir/$zip_name" ]]; then
  printf 'The archive path is a directory: %s\n' "$output_dir/$zip_name" >&2
  exit 1
fi
if [[ -e "$final_app" || -L "$final_app" ]]; then
  mv "$final_app" "$backup"
fi
mv "$app" "$final_app"
printf 'Built: %s\n' "$final_app"
lipo -archs "$final_app/Contents/MacOS/Sunstack"
if [[ "$make_zip" == 1 ]]; then
  mv -f "$stage/$zip_name" "$output_dir/$zip_name"
  printf 'Archived: %s\n' "$output_dir/$zip_name"
fi
