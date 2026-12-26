#!/usr/bin/env bash
# Builds PDFium for one target and packs dist/pdfium-<target>.tar.gz:
#
#   ./build.sh linux-x64
#
# The host must match the target: Linux for android/linux, macOS for ios/macos,
# Windows (Git Bash) for win.
#
# Targets: android-arm64, ios-device-arm64, ios-simulator-arm64, macos-arm64,
# linux-x64, win-x64.
set -euo pipefail

target=${1:?usage: build.sh <target>}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
pinned=$(tr -d '[:space:]' < "$here/REVISION")
revision=$(printf '%s' "${PDFIUM_REVISION:-$pinned}" | tr -d '[:space:]')
work=${WORK:-$here/build}
dist=${DIST:-$here/dist}

case $target in
  android-arm64)       os=android cpu=arm64 host=linux ;;
  ios-device-arm64)    os=ios     cpu=arm64 env=device    host=mac ;;
  ios-simulator-arm64) os=ios     cpu=arm64 env=simulator host=mac ;;
  macos-arm64)         os=mac     cpu=arm64 host=mac ;;
  linux-x64)           os=linux   cpu=x64   host=linux ;;
  win-x64)             os=win     cpu=x64   host=win ;;
  *) echo "unknown target: $target" >&2; exit 2 ;;
esac

case $(uname -s) in
  Linux)        here_host=linux ;;
  Darwin)       here_host=mac ;;
  MINGW*|MSYS*) here_host=win ;;
  *)            here_host=$(uname -s) ;;
esac
if [ "$here_host" != "$host" ]; then
  echo "$target builds on $host, not $here_host" >&2
  exit 2
fi

# Otherwise gclient fetches depot_tools' tip over the pinned checkout below.
export DEPOT_TOOLS_UPDATE=0

# Chromium's Windows toolchain bucket is no longer public, so the build uses
# the runner's own Visual Studio and Windows SDK. build/vs_toolchain.py pins
# one SDK version; it is patched to the runner's below.
if [ "$os" = win ]; then
  export DEPOT_TOOLS_WIN_TOOLCHAIN=0
fi

# depot_tools at the revision PDFium's DEPS pins, so there is one pin to bump.
# The mirror's own DEPS is the pinned revision's; a dispatch naming another
# commit reads that commit's DEPS from the mirror.
depot=$work/depot_tools
if [ "$revision" = "$pinned" ] && [ -f "$here/DEPS" ]; then
  deps=$(cat "$here/DEPS")
else
  deps=$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
    "https://raw.githubusercontent.com/ByteRepair/pdfium/$revision/DEPS" || true)
fi
depot_rev=$(printf '%s\n' "$deps" |
  sed -n "s/.*'depot_tools_revision': '\([0-9a-f]*\)'.*/\1/p" | sed -n 1p)
if [ -z "$depot_rev" ]; then
  echo "cannot read depot_tools_revision from the DEPS of $revision" >&2
  exit 1
fi
if [ ! -d "$depot/.git" ]; then
  git -c core.autocrlf=false clone --quiet https://chromium.googlesource.com/chromium/tools/depot_tools.git "$depot"
fi
git -C "$depot" config core.autocrlf false
git -C "$depot" checkout --quiet --detach "$depot_rev"
# A CRLF worktree corrupts the cipd digests and breaks depot_tools' bash
# wrappers; rewrite it with LF endings. grep -c reads to the end: grep -q
# exits on the first match, and the SIGPIPE that gives git fails the pipeline
# under pipefail.
if [ "$host" = win ]; then
  crlf=$(git -C "$depot" ls-files --eol | grep -c crlf || true)
  if [ "$crlf" -gt 0 ]; then
    git -C "$depot" rm --quiet --cached -r .
    git -C "$depot" reset --hard --quiet "$depot_rev"
  fi
fi
export PATH="$depot:$PATH"
# gclient bootstraps what it needs, but hooks call python3 through
# depot_tools' wrapper, which requires python3_bin_reldir.txt.
if [ "$host" = win ]; then
  # ensure_bootstrap skips hermetic Python on Windows; win_tools.bat runs it.
  (cd "$depot" && source ./bootstrap_python3 && bootstrap_python3)
fi
"$depot/ensure_bootstrap"

# Chromium's build and third_party trees come from the DEPS of the pinned
# revision, upstream; only PDFium itself comes from the mirror.
src=$work/src
mkdir -p "$src"
cd "$src"
rm -f .gclient
# gclient sync refuses a dirty checkout, and a target's patch (testing/test.gni
# on iOS, build/vs_toolchain.py on Windows) leaves one. Reset them so the next
# target in the same job syncs.
while IFS= read -r checkout; do
  git -C "$(dirname "$checkout")" reset --hard --quiet
done < <(find "$src" -maxdepth 3 -type d -name .git)
gclient config --unmanaged https://github.com/ByteRepair/pdfium.git \
  --custom-var checkout_configuration=minimal
echo "target_os = [ '$os' ]" >> .gclient
gclient sync -r "$revision" --no-history --shallow --nohooks

cd "$src/pdfium"
case $os in
  linux) ./build/install-build-deps.sh --no-prompt ;;
  android) ./build/install-build-deps.sh --no-prompt --android ;;
esac

# vs_toolchain.py and setup_toolchain.py both pin SDK_VERSION, and there is no
# argument for it: point them at the newest Windows SDK the runner installed.
if [ "$os" = win ]; then
  sdk=$(ls -1 "/c/Program Files (x86)/Windows Kits/10/Include" 2>/dev/null |
    grep '^10\.' | sort -V | tail -1 || true)
  if [ -n "$sdk" ]; then
    sed -i "s/^SDK_VERSION = '[^']*'/SDK_VERSION = '$sdk'/" \
      build/vs_toolchain.py build/toolchain/win/setup_toolchain.py
  fi
  # Chromium pins NTDDI_VERSION to a constant only its newer SDK defines; an
  # older SDK leaves it 0, which hides every NTDDI-gated declaration. The
  # installed SDK answers its own version as WDK_NTDDI_VERSION.
  sed -i 's/"NTDDI_VERSION=NTDDI_WIN11_BR"/"NTDDI_VERSION=WDK_NTDDI_VERSION"/' \
    build/config/win/BUILD.gn
fi
gclient runhooks

# Chromium pins its own NDK; build against the one on the runner so the
# archive's libc++ matches the NDK consumers link with.
if [ "$os" = android ] && [ -n "${ANDROID_NDK_ROOT:-}" ]; then
  # The line is indented inside an if block, so the leading spaces are matched
  # and kept; an anchored pattern leaves Chromium's own NDK in place.
  sed -i "s|^\([[:space:]]*\)android_ndk_root = .*|\1android_ndk_root = \"$ANDROID_NDK_ROOT\"|" \
    build/config/android/config.gni
  grep -q "android_ndk_root = \"$ANDROID_NDK_ROOT\"" build/config/android/config.gni || {
    echo "could not point android_ndk_root at $ANDROID_NDK_ROOT" >&2
    exit 1
  }
fi

# Chromium removed ios_automatically_manage_certs, but PDFium's
# testing/test.gni still reads it, so gn gen fails on iOS.
if [ "$os" = ios ]; then
  sed -i '' 's/if (ios_automatically_manage_certs)/if (defined(ios_automatically_manage_certs) \&\& ios_automatically_manage_certs)/' \
    "$src/pdfium/testing/test.gni"
  # PDFium compiles its Apple platform implementation (fx_apple_impl.cpp and
  # friends, which define CFX_GEModule::PlatformIface::Create) only under
  # is_mac, which is false on iOS; without them the archive cannot link. The
  # gate is indented, so the pattern carries no anchor.
  sed -i '' 's/if (is_mac) {/if (is_mac || is_ios) {/' \
    "$src/pdfium/core/fxge/BUILD.gn"
  grep -q 'if (is_mac || is_ios) {' "$src/pdfium/core/fxge/BUILD.gn" || {
    echo "could not enable the Apple platform sources for iOS" >&2
    exit 1
  }
fi

json_escape() {
  sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\r' | tr '\n\t' '  ' | sed 's/ *$//'
}

# Links [archive], PDFium's Windows static archive, into the DLL [dll] and its
# import library [implib], exporting the C API. Chromium has no GNU toolchain
# for Windows: the objects are MSVC-ABI, against the MSVC C++ runtime, and no
# mingw linker can consume them. A DLL puts the C API between the two ABIs, the
# boundary FFmpeg's Windows libraries already cross.
build_dll() {
  local archive=$1 dll=$2 implib=$3 vs def count bat
  vs=$("/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe" \
    -latest -products '*' \
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 \
    -property installationPath | tr -d '\r')
  if [ -z "$vs" ] || [ ! -d "$vs" ]; then
    echo "no Visual Studio C++ toolchain found" >&2
    exit 1
  fi
  # The exports are the archive's own FPDF and FORM_ symbols: every entry point
  # the public headers declare, and nothing of the C++ it is written in.
  def=$out/pdfium.def
  {
    echo "LIBRARY pdfium"
    echo "EXPORTS"
    python3 "$here/exports.py" "$archive"
  } > "$def"
  count=$(($(wc -l < "$def") - 2))
  if [ "$count" -le 0 ]; then
    echo "no FPDF export found in $archive" >&2
    exit 1
  fi
  # vcvars64.bat puts link.exe and the CRT libraries it needs in the
  # environment, and a batch file is the one way to run it and keep that
  # environment: cmd receives a path, not a command line this shell would
  # rewrite.
  bat=$out/pdfium-dll.bat
  {
    echo "@echo off"
    echo "call \"$(cygpath -w "$vs/VC/Auxiliary/Build/vcvars64.bat")\" >nul" \
      "|| exit /b 1"
    echo "link.exe /NOLOGO /DLL" \
      "/OUT:\"$(cygpath -w "$dll")\"" \
      "/IMPLIB:\"$(cygpath -w "$implib")\"" \
      "/DEF:\"$(cygpath -w "$def")\"" \
      "\"$(cygpath -w "$archive")\"" \
      "advapi32.lib gdi32.lib user32.lib" \
      "|| exit /b 1"
  } | sed 's/$/\r/' > "$bat"
  cmd //c "$(cygpath -w "$bat")"
  # link.exe leaves its export object beside the import library; nothing reads
  # it once the DLL is linked.
  rm -f "${implib%.lib}.exp"
  if [ ! -f "$dll" ] || [ ! -f "$implib" ]; then
    echo "link.exe wrote no $dll" >&2
    exit 1
  fi
}

out=$src/pdfium/out
mkdir -p "$out"
{
  echo "is_debug = false"
  echo "symbol_level = 0"
  echo "pdf_is_standalone = true"
  echo "pdf_is_complete_lib = true"
  echo "pdf_use_partition_alloc = false"
  echo "pdf_enable_v8 = false"
  echo "pdf_enable_xfa = false"
  echo "is_component_build = false"
  echo "enable_rust = true"
  # Keep Chromium's libc++ out of the archive: its symbols are in std::__Cr, an
  # ABI no embedder links against. The archive uses the platform C++ library.
  echo "use_custom_libcxx = false"
  echo "treat_warnings_as_errors = false"
  echo "clang_use_chrome_plugins = false"
  echo "target_os = \"$os\""
  echo "target_cpu = \"$cpu\""
  case $os in
    android)
      echo "default_min_sdk_version = 26"
      # Chromium's clang emits libyuv SME code calling compiler-rt builtins
      # the NDK's runtime lacks.
      echo "libyuv_use_sme = false"
      ;;
    ios)
      # Chromium defaults use_blink = !is_ios, and libjpeg_turbo's BUILD.gn
      # asserts it the moment GN loads the file.
      echo "use_blink = true"
      echo "target_environment = \"$env\""
      echo "ios_deployment_target = \"26.0\""
      echo "ios_enable_code_signing = false"
      ;;
    mac)
      echo "mac_deployment_target = \"15.0\""
      echo "use_system_xcode = true"
      ;;
    # The bullseye sysroot's GCC 10 libstdc++ has no C++20 std::bit_cast, which
    # PDFium uses; build against the host's libstdc++ instead. use_lld=false
    # keeps Chromium from adding -Wa,--crel, whose objects GNU ld.bfd (2.42 on
    # Ubuntu 24.04) refuses to link.
    linux)
      echo "use_sysroot = false"
      echo "use_lld = false"
      ;;
  esac
} | sort > "$out/args.gn"
gn gen "$out"
ninja -C "$out" pdfium

stage=$work/stage/$target
rm -rf "$stage"
mkdir -p "$stage/lib" "$stage/include" "$stage/licenses"
if [ "$os" = win ]; then
  mkdir -p "$stage/bin"
  build_dll "$out/obj/pdfium.lib" "$stage/bin/pdfium.dll" "$stage/lib/pdfium.lib"
else
  cp "$out/obj/libpdfium.a" "$stage/lib/"
fi
# Flat for the C headers the shim includes as <fpdf_*.h>; under public/ too,
# because the C++ headers include each other as "public/fpdf_*.h".
cp -R "$src/pdfium/public/." "$stage/include/"
cp -R "$src/pdfium/public" "$stage/include/public"
rm -f "$stage/include/DEPS" "$stage/include/README" "$stage/include/PRESUBMIT.py"
cp "$src/pdfium/LICENSE" "$stage/LICENSE"

# The minimal configuration checks out only the third_party/ trees the build
# needs: copy the licence each ships, and pull out the ones that state it in a
# source header.
for dir in "$src/pdfium/third_party"/*/; do
  lib=$(basename "$dir")
  case $lib in
    lcms)
      f=$dir/src/include/lcms2.h
      if [ -f "$f" ]; then sed '/^$/,$d' "$f" > "$stage/licenses/lcms2.txt"; fi
      ;;
    libopenjpeg)
      f=$dir/src/openjpeg.c
      if [ -f "$f" ]; then
        sed -n '1,/^ \*\//p' "$f" > "$stage/licenses/libopenjpeg.txt"
      fi
      ;;
    libtiff)
      f=$dir/src/t4.h
      if [ -f "$f" ]; then
        sed '1d;s/^.\{0,3\}//;23,$d' "$f" > "$stage/licenses/libtiff.txt"
      fi
      ;;
    zlib)
      f=$dir/zlib.h
      if [ -f "$f" ]; then
        sed -n '/^\/\* zlib.h/,/^\*\//p' "$f" > "$stage/licenses/zlib.txt"
      fi
      ;;
    agg23)
      f=$dir/agg_array.h
      if [ -f "$f" ]; then
        sed '/^$/d;/^#ifndef/,$d' "$f" > "$stage/licenses/agg23.txt"
      fi
      ;;
    rust-toolchain)
      f=$dir/share/doc/rustc/COPYRIGHT-library.html
      if [ -f "$f" ]; then cp "$f" "$stage/licenses/rust-library.html"; fi
      ;;
    nasm|googletest|test_fonts|libc|vinn) ;;
    *)
      for f in "$dir"/LICENSE* "$dir"/COPYING* "$dir"/FTL.TXT \
               "$dir"/*/LICENSE* "$dir"/*/COPYING* "$dir"/*/*/LICENSE*; do
        if [ -f "$f" ]; then
          cp "$f" "$stage/licenses/$lib-$(basename "$f")"
        fi
      done
      ;;
  esac
done

clang=$src/pdfium/third_party/llvm-build/Release+Asserts/bin/clang
clang_version=$("$clang" --version 2>/dev/null | sed -n 1p || echo unknown)
cat > "$stage/manifest.json" <<EOF
{
  "library": "pdfium",
  "revision": "$revision",
  "target": "$target",
  "source": "https://pdfium.googlesource.com/pdfium",
  "mirror": "https://github.com/ByteRepair/pdfium",
  "gn_args": "$(json_escape < "$out/args.gn")",
  "clang": "$(printf '%s\n' "$clang_version" | json_escape)",
  "commit": "${GITHUB_SHA:-local}"
}
EOF

mkdir -p "$dist"
tar -czf "$dist/pdfium-$target.tar.gz" -C "$stage" .
echo "wrote $dist/pdfium-$target.tar.gz"
