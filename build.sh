#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
source Scripts/dependencies.sh

arch=${MTP_FINDER_ARCH:-$(uname -m)}
minimum=14.0
identity=${MTP_FINDER_SIGN_IDENTITY:--}
output=${MTP_FINDER_OUTPUT_DIR:-"$PWD/build/$arch"}
cache=${MTP_FINDER_CACHE_DIR:-"$HOME/Library/Caches/MTP Finder/Build"}
sdk=$(xcrun --sdk macosx --show-sdk-path)
staging=$(mktemp -d "${TMPDIR:-/tmp}/mtpfinder.XXXXXX")
trap 'rm -rf -- "$staging"' EXIT
app="$staging/MTP Finder.app"
frameworks="$app/Contents/Frameworks"
resources="$app/Contents/Resources"
runtime="$resources/Python"
vendor="$staging/vendor"
mkdir -p "$cache" "$app/Contents/MacOS" "$frameworks" "$resources/Licenses" "$runtime"

fetch_sources
fetch_python
tar -xf "$cache/$LIBUSB_ARCHIVE" -C "$staging"
tar -xf "$cache/$LIBMTP_ARCHIVE" -C "$staging"
tar -xzf "$cache/$python_archive" --strip-components 1 -C "$runtime"

compile_library() {
    local source=$1
    shift
    local logfile="$staging/configure-build.log"
    if ! (
        cd "$source"
        export MACOSX_DEPLOYMENT_TARGET="$minimum" SDKROOT="$sdk"
        export CFLAGS="-O2 -arch $arch" LDFLAGS="-arch $arch"
        export LIBUSB_CFLAGS="-I$vendor/include/libusb-1.0" LIBUSB_LIBS="-L$vendor/lib -lusb-1.0"
        ./configure --prefix="$vendor" --disable-static --enable-shared "$@"
        make -j "$(sysctl -n hw.logicalcpu)"
        make install
    ) >"$logfile" 2>&1; then
        tail -80 "$logfile" >&2
        return 1
    fi
}
printf 'Building USB and MTP libraries (%s)\n' "$arch"
compile_library "$staging/libusb-$LIBUSB_VERSION" --disable-dependency-tracking
compile_library "$staging/libmtp-$LIBMTP_VERSION" --disable-mtpz --disable-dependency-tracking

cp Config/App.plist "$app/Contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string "$minimum" "$app/Contents/Info.plist"
cp Sources/WebDAV/server.py "$resources/"
cp -R Resources/*.lproj "$resources/"
iconset="$staging/MTPFinder.iconset"
mkdir -p "$iconset"
xcrun swift Scripts/make-icon.swift "$iconset"
iconutil --convert icns --output "$resources/MTPFinder.icns" "$iconset"
cp "$staging/libmtp-$LIBMTP_VERSION/COPYING" "$resources/Licenses/libmtp.txt"
cp "$staging/libusb-$LIBUSB_VERSION/COPYING" "$resources/Licenses/libusb.txt"
cp -L "$vendor/lib/libmtp.dylib" "$frameworks/libmtp.dylib"
cp -L "$vendor/lib/libusb-1.0.dylib" "$frameworks/libusb.dylib"
chmod u+w "$frameworks/"*.dylib
usb_reference=$(otool -L "$frameworks/libmtp.dylib" | awk '$1 ~ /libusb.*\.dylib$/ {print $1}')
xcrun install_name_tool -id '@rpath/libusb.dylib' "$frameworks/libusb.dylib"
xcrun install_name_tool -id '@rpath/libmtp.dylib' \
    -change "$usb_reference" '@loader_path/libusb.dylib' "$frameworks/libmtp.dylib"

"$runtime/bin/python3" -I -m pip --disable-pip-version-check install --no-compile \
    --only-binary=:all: --require-hashes -r requirements.txt
# Keep the interpreter and runtime libraries. Build tools, Tk, and cached bytecode are unnecessary.
stdlib="$runtime/lib/python${PYTHON_VERSION%.*}"
find "$runtime/bin" -mindepth 1 -maxdepth 1     ! -name python3 ! -name "python${PYTHON_VERSION%.*}" -delete
rm -rf "$runtime/include" "$runtime/lib/pkgconfig" "$runtime/share"     "$stdlib"/config-* "$stdlib/idlelib" "$stdlib/tkinter" "$stdlib/turtledemo"     "$stdlib/ensurepip" "$stdlib/test" "$stdlib/site-packages/pip" "$stdlib/site-packages"/pip-*.dist-info     "$runtime/lib/itcl4.3.8" "$runtime/lib/thread3.0.6" "$runtime/lib/tcl9" "$runtime/lib/tcl9.0" "$runtime/lib/tk9.0"
rm -f "$runtime/lib/"*tcl*.dylib "$runtime/lib/"*tk*.dylib "$stdlib/lib-dynload/"_tkinter*.so
find "$runtime" -type d -name __pycache__ -prune -exec rm -rf {} +

flags=( -sdk "$sdk" -target "$arch-apple-macosx$minimum" -O -parse-as-library
    -I Sources/CLibMTP -Xcc "-I$vendor/include" -Xcc "-I$vendor/include/libusb-1.0" -L "$frameworks" -lmtp -lusb
    -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' )
xcrun swiftc "${flags[@]}" Sources/Shared/*.swift Sources/App/*.swift -o "$app/Contents/MacOS/MTPFinder"
xcrun swiftc "${flags[@]}" Sources/Shared/*.swift Sources/Bridge/*.swift -o "$app/Contents/MacOS/MTPBridge"

sign_args=(--force --sign "$identity")
if [[ "$identity" != '-' ]]; then sign_args+=(--options runtime --timestamp); fi
while IFS= read -r -d '' path; do
    if file -b "$path" | /usr/bin/grep -q 'Mach-O'; then
        codesign "${sign_args[@]}" "$path"
    fi
done < <(find "$frameworks" "$runtime" -type f \( -name '*.dylib' -o -name '*.so' -o -perm -100 \) -print0)
codesign "${sign_args[@]}" "$app/Contents/MacOS/MTPBridge"
codesign "${sign_args[@]}" "$app"
codesign --verify --strict --deep "$app"
"$runtime/bin/python3" -I -B -c 'import cheroot, wsgidav'

mkdir -p "$output"
destination="$output/MTP Finder.app"
new_bundle="$output/.MTP Finder.$$.app"
if [[ -e "$destination" ]]; then
    [[ $(plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist") == local.mtpfinder.app ]]
fi
ditto --noextattr --norsrc "$app" "$new_bundle"
if [[ -e "$destination" ]]; then mv -- "$destination" "$staging/Previous.app"; fi
if ! mv -- "$new_bundle" "$destination"; then
    if [[ -d "$staging/Previous.app" ]]; then mv -- "$staging/Previous.app" "$destination"; fi
    exit 1
fi
printf '\n%s\n' "$destination"
