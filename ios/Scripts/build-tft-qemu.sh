#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TARGET_SDK=${1:?Specify iphoneos or iphonesimulator}
TARGET_ARCH=${2:?Specify arm64 or x86_64}
BUILD_ROOT=${TFT_QEMU_BUILD_ROOT:-$ROOT/build/tft-qemu}
DOWNLOADS="$BUILD_ROOT/downloads"
WORK="$BUILD_ROOT/$TARGET_SDK-$TARGET_ARCH"
PREFIX="$WORK/dependencies"
JOBS=${TFT_QEMU_JOBS:-$(sysctl -n hw.logicalcpu)}
case "$TARGET_SDK-$TARGET_ARCH" in
  iphoneos-arm64) TARGET=arm64-apple-ios15.0; MACHINE=aarch64 ;;
  iphonesimulator-arm64) TARGET=arm64-apple-ios15.0-simulator; MACHINE=aarch64 ;;
  iphonesimulator-x86_64) TARGET=x86_64-apple-ios15.0-simulator; MACHINE=x86_64 ;;
  *) printf 'Unsupported TFT QEMU target: %s %s\n' "$TARGET_SDK" "$TARGET_ARCH" >&2; exit 2 ;;
esac

mkdir -p "$DOWNLOADS" "$WORK" "$PREFIX/lib/pkgconfig"
for tool in meson ninja cmake pkg-config python3; do
  if ! command -v "$tool" >/dev/null; then
    printf 'Missing %s. Install TFT build tools with: brew install meson ninja cmake pkgconf python\n' "$tool" >&2
    exit 1
  fi
done
SDK=$(xcrun --sdk "$TARGET_SDK" --show-sdk-path)
CLANG=$(xcrun --sdk "$TARGET_SDK" --find clang)
CLANGXX=$(xcrun --sdk "$TARGET_SDK" --find clang++)
PKGCONFIG=$(command -v pkg-config)
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
export PKG_CONFIG_PATH=
export PKG_CONFIG="$PKGCONFIG"

fetch() {
  local name=$1 url=$2 checksum=$3 source=$4
  local archive="$DOWNLOADS/$name"
  if [[ ! -f "$archive" ]]; then
    local partial
    partial=$(mktemp "$DOWNLOADS/$name.XXXXXX")
    if ! curl -fLsS --retry 3 "$url" -o "$partial" || ! printf '%s  %s\n' "$checksum" "$partial" | shasum -a 256 -c - >&2; then
      rm -f "$partial"
      return 1
    fi
    mv "$partial" "$archive"
  else
    printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c - >&2
  fi
  if [[ ! -f "$WORK/$source/.unpacked" ]]; then
    tar -xf "$archive" -C "$WORK"
    touch "$WORK/$source/.unpacked"
  fi
}

build_dependencies() {
  local flags="-target $TARGET -isysroot $SDK -fPIC -O2"
  if [[ ! -f "$PREFIX/lib/libffi.a" ]]; then
    mkdir -p "$WORK/ffi-build"
    (cd "$WORK/ffi-build" &&
      CC="$CLANG" CFLAGS="$flags" "$WORK/libffi-3.4.8/configure" \
        --host="$MACHINE-apple-ios" --build="$(uname -m | sed 's/^arm64$/aarch64/')-apple-darwin" \
        --prefix="$PREFIX" --disable-shared --disable-docs &&
      make -j "$JOBS" install)
  fi

  if [[ ! -f "$PREFIX/lib/libpcre2-8.a" ]]; then
    env -u SDKROOT cmake -G Ninja -S "$WORK/pcre2-10.46" -B "$WORK/pcre-build" \
      -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_OSX_ARCHITECTURES="$TARGET_ARCH" \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release \
      -DPCRE2_BUILD_TESTS=OFF -DPCRE2_BUILD_PCRE2GREP=OFF -DBUILD_SHARED_LIBS=OFF
    cmake --build "$WORK/pcre-build" --parallel "$JOBS"
    cmake --install "$WORK/pcre-build"
  fi

  local cross="$WORK/ios.cross"
  cat > "$cross" <<EOF
[binaries]
c = ['$CLANG']
cpp = ['$CLANGXX']
objc = ['$CLANG']
ar = '/usr/bin/ar'
strip = '/usr/bin/strip'
pkg-config = '$PKGCONFIG'
[built-in options]
c_args = ['-target', '$TARGET', '-isysroot', '$SDK']
c_link_args = ['-target', '$TARGET', '-isysroot', '$SDK']
cpp_args = ['-target', '$TARGET', '-isysroot', '$SDK']
cpp_link_args = ['-target', '$TARGET', '-isysroot', '$SDK']
objc_args = ['-target', '$TARGET', '-isysroot', '$SDK']
objc_link_args = ['-target', '$TARGET', '-isysroot', '$SDK']
[properties]
needs_exe_wrapper = true
[host_machine]
system = 'ios'
cpu_family = '$MACHINE'
cpu = '$MACHINE'
endian = 'little'
EOF
  if [[ ! -f "$PREFIX/lib/libpixman-1.a" ]]; then
    meson setup "$WORK/pixman-build" "$WORK/pixman-0.46.4" --cross-file "$cross" \
      --prefix "$PREFIX" --libdir lib --buildtype release --default-library static \
      --wrap-mode=nodownload -Dtests=disabled -Ddemos=disabled -Dgtk=disabled
    meson compile -C "$WORK/pixman-build" -j "$JOBS"
    meson install -C "$WORK/pixman-build" --no-rebuild
  fi
  if [[ ! -f "$PREFIX/lib/libglib-2.0.a" ]]; then
    if [[ ! -f "$WORK/glib-2.84.4/subprojects/proxy-libintl/meson.build" ]]; then
      cp -R "$WORK/$intl" "$WORK/glib-2.84.4/subprojects/proxy-libintl"
    fi
    meson setup "$WORK/glib-build" "$WORK/glib-2.84.4" --cross-file "$cross" \
      --prefix "$PREFIX" --libdir lib --buildtype release --default-library static \
      --wrap-mode=nodownload -Dsysprof=disabled \
      -Dtests=false -Dintrospection=disabled -Dnls=disabled -Dlibelf=disabled -Ddtrace=disabled
    meson compile -C "$WORK/glib-build" -j "$JOBS"
    meson install -C "$WORK/glib-build" --no-rebuild
  fi
}

while read -r checksum archive directory url; do
  fetch "$archive" "$url" "$checksum" "$directory"
  case "$directory" in
    dtc-*) dtc="$directory" ;;
    proxy-libintl-*) intl="$directory" ;;
  esac
done < "$ROOT/TFTEmulator/sources.txt"
build_dependencies

SOURCE="$WORK/qemu-11.1.3"
if [[ ! -f "$SOURCE/subprojects/dtc/meson.build" ]]; then
  cp -R "$WORK/$dtc" "$SOURCE/subprojects/dtc"
fi
for change in qemu-ios ios-platform tci-performance; do
  patch_file="$ROOT/TFTEmulator/$change.patch"
  # Treat the extracted upstream tree as standalone, even inside an app checkout.
  export GIT_CEILING_DIRECTORIES="$WORK"
  if ! git -C "$SOURCE" apply --unidiff-zero --check --reverse "$patch_file" 2>/dev/null; then
    # A cached build may have an older version of this patch. Restore only
    # its upstream inputs from the verified archive, not the build directories.
    if ! git -C "$SOURCE" apply --unidiff-zero --check "$patch_file" 2>/dev/null; then
      files=()
      while read -r file; do files+=("qemu-11.1.3/$file"); done < <(sed -n 's|^--- a/||p' "$patch_file")
      tar -xf "$DOWNLOADS/qemu-11.1.3.tar.xz" -C "$WORK" "${files[@]}"
    fi
    git -C "$SOURCE" apply --unidiff-zero "$patch_file"
  fi
done
for file in bes2600.c tft_ap.c tft_ap.h tft_board.h tft_qemu.h tft_qemu.c; do
  dest="$SOURCE/hw/arm/$file"
  if [[ "$file" == tft_qemu.c ]]; then dest="$SOURCE/system/$file"; fi
  cmp -s "$ROOT/TFTEmulator/$file" "$dest" || cp "$ROOT/TFTEmulator/$file" "$dest"
done

build_backend() {
  local name=$1 build="$WORK/$2" interpreter=$3 symbol=$4
  local framework="$WORK/$name.framework"
  mkdir -p "$build"
  if [[ ! -f "$build/build.ninja" ]]; then
    (cd "$build" && env -u SDKROOT "$SOURCE/configure" \
    --target-list=arm-softmmu --with-devices-arm=tft --without-default-devices \
    --cross-prefix= --cpu="$MACHINE" --host-cc=/usr/bin/clang \
    --cc="$CLANG" --objcc="$CLANG" --cxx="$CLANGXX" \
    --extra-cflags="-target $TARGET -isysroot $SDK -DTFT_EMBEDDED -I$PREFIX/include" \
    --extra-objcflags="-target $TARGET -isysroot $SDK" \
    --extra-ldflags="-target $TARGET -isysroot $SDK -L$PREFIX/lib" \
    --without-default-features --enable-download --disable-docs --disable-tools \
        --enable-pixman --enable-tcg "$interpreter" --enable-fdt=internal --disable-werror)
  fi
  ninja -C "$build" -j "$JOBS" libNinebotTFTQEMU.dylib
  mkdir -p "$framework"
  cp "$build/libNinebotTFTQEMU.dylib" "$framework/$name"
  install_name_tool -id "@rpath/$name.framework/$name" "$framework/$name"
  strip -S -x "$framework/$name"
  # Each QEMU instance needs a private GLib registry, also after a mode switch.
  local dependencies
  dependencies=$(xcrun otool -L "$framework/$name")
  if [[ "$dependencies" == *libglib-2.0* || "$(xcrun nm -gjU "$framework/$name")" != "$symbol" ]]; then
    printf 'Expected %s to use static GLib and export only %s\n' "$name" "$symbol" >&2
    exit 1
  fi
  # Swift imports the common API only once. Both libraries export distinct tables.
  if [[ "$name" == NinebotTFTQEMU ]]; then
    mkdir -p "$framework/Headers" "$framework/Modules"
    cp "$ROOT/TFTEmulator/tft_qemu.h" "$framework/Headers/"
    printf 'framework module %s { header "tft_qemu.h" export * }\n' "$name" > "$framework/Modules/module.modulemap"
  fi
  cat > "$framework/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.reawork.NinebotDebug.${name#Ninebot}</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleShortVersionString</key><string>11.1.3</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>15.0</string>
</dict></plist>
EOF
  : > "$framework/Notices.txt"
  for file in "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md" "$SOURCE/LICENSE" "$SOURCE/COPYING" \
  "$WORK/glib-2.84.4/COPYING" "$WORK/pixman-0.46.4/COPYING" "$WORK/pcre2-10.46/LICENCE.md" \
  "$WORK/$intl/COPYING" "$WORK/libffi-3.4.8/LICENSE" "$WORK/$dtc/BSD-2-Clause"; do
    if [[ -f "$file" ]]; then
      printf '\n--- %s ---\n\n' "$(basename "$(dirname "$file")")" >> "$framework/Notices.txt"
      cat "$file" >> "$framework/Notices.txt"
    fi
  done
  codesign --force --sign - "$framework"
  printf 'Built %s\n' "$framework"
}

build_backend NinebotTFTQEMU qemu-build --enable-tcg-interpreter _tft_vm_tci
build_backend NinebotTFTJIT qemu-jit-build --disable-tcg-interpreter _tft_vm_jit
