#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
arch=$(uname -m)
temp_dir=${TMPDIR:-/tmp}
work_dir=$(mktemp -d "${temp_dir%/}/virtharbor-spice.XXXXXX")
work_dir=$(cd "$work_dir" && pwd -P)
trap 'rm -rf "$work_dir"' EXIT
prefix="$work_dir/prefix"
sdk_pc="$work_dir/sdk-pc"
mkdir -p "$prefix/lib" "$sdk_pc"
cd "$work_dir"

python3 -m venv tools
export PATH="$work_dir/tools/bin:$PATH"
python -m pip install meson==1.11.1 pyparsing==3.3.3 six==1.17.0

export MACOSX_DEPLOYMENT_TARGET=14.0
export CC="/usr/bin/clang -arch $arch" CXX="/usr/bin/clang++ -arch $arch"
export OBJC="$CC" OBJCXX="$CXX"
export CPPFLAGS="-I$prefix/include" LDFLAGS="-L$prefix/lib"
export PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig:$prefix/share/pkgconfig:$sdk_pc"

sdk=$(xcrun --sdk macosx --show-sdk-path)
jobs=$(sysctl -n hw.logicalcpu)

system_dependency() {
  local name=$1 version=$2 includes=$3 library=$4
  cat > "$sdk_pc/$name.pc" <<EOF
Name: $name
Description: macOS SDK $name
Version: $version
Cflags: -I$sdk/usr/include$includes
Libs: -l$library
EOF
}

system_dependency libxml-2.0 2.9.13 /libxml2 xml2
system_dependency libffi 3.4.0 /ffi ffi
system_dependency zlib 1.2.12 '' z

unpack() {
  local url=$1 directory=$2
  printf '\nBuilding %s\n' "$directory"
  curl --fail --location --retry 3 --silent --show-error --output source.tar "$url"
  mkdir "$directory"
  tar -xf source.tar -C "$directory" --strip-components=1
}

build_autotools() (
  local source=$1
  shift
  cd "$source"
  ./configure --prefix="$prefix" --disable-static --enable-shared "$@"
  make -j "$jobs"
  make install
)

build_meson() {
  local source=$1
  shift
  meson setup "$source/build" "$source" --prefix="$prefix" --libdir=lib \
    --buildtype=release --default-library=shared "$@"
  meson compile -C "$source/build" -j "$jobs"
  meson install -C "$source/build" --quiet
}

# Build a parser generator when the system's Bison is too old for GStreamer.
bison_version=$(bison --version | sed -n '1s/.* //p')
if [[ ${bison_version%%.*} -lt 3 ]]; then
  unpack https://ftp.gnu.org/gnu/bison/bison-3.8.2.tar.xz bison
  (cd bison && ./configure --prefix="$work_dir/tools" && make -j "$jobs" && make install)
fi

unpack https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.47/pcre2-10.47.tar.bz2 pcre2
build_autotools pcre2

unpack https://github.com/frida/proxy-libintl/archive/refs/tags/0.5.tar.gz proxy-libintl
build_meson proxy-libintl

unpack https://download.gnome.org/sources/glib/2.88/glib-2.88.1.tar.xz glib
build_meson glib -Dtests=false -Dintrospection=disabled -Ddocumentation=false \
  -Dman-pages=disabled -Ddtrace=disabled

unpack https://github.com/openssl/openssl/releases/download/openssl-4.0.1/openssl-4.0.1.tar.gz openssl
(
  cd openssl
  CC=/usr/bin/clang perl ./Configure "darwin64-$arch-cc" \
    --prefix="$prefix" --libdir=lib shared no-tests no-docs no-apps
  make -j "$jobs"
  make install_sw
)

unpack https://www.cairographics.org/releases/pixman-0.46.4.tar.gz pixman
build_meson pixman -Dtests=disabled -Ddemos=disabled

unpack https://www.ijg.org/files/jpegsrc.v9f.tar.gz jpeg
build_autotools jpeg

unpack https://download.gnome.org/sources/json-glib/1.10/json-glib-1.10.8.tar.xz json-glib
build_meson json-glib -Dintrospection=disabled -Ddocumentation=disabled -Dtests=false -Dman=false

unpack https://gstreamer.freedesktop.org/src/gstreamer/gstreamer-1.28.3.tar.xz gstreamer
build_meson gstreamer -Dexamples=disabled -Dtests=disabled -Dbenchmarks=disabled \
  -Dtools=disabled -Dintrospection=disabled -Ddoc=disabled -Dbash-completion=disabled

unpack https://gstreamer.freedesktop.org/src/gst-plugins-base/gst-plugins-base-1.28.3.tar.xz gst-plugins-base
build_meson gst-plugins-base -Dauto_features=disabled -Dexamples=disabled -Dtests=disabled \
  -Dtools=disabled -Dintrospection=disabled -Ddoc=disabled -Dorc=disabled

unpack https://www.spice-space.org/download/releases/spice-protocol-0.14.5.tar.xz spice-protocol
build_meson spice-protocol

unpack https://github.com/libusb/libusb/releases/download/v1.0.28/libusb-1.0.28.tar.bz2 libusb
build_autotools libusb

unpack https://gitlab.freedesktop.org/spice/usbredir/-/archive/usbredir-0.13.0/usbredir-usbredir-0.13.0.tar.bz2 usbredir
build_meson usbredir -Dtests=disabled -Dfuzzing=disabled

unpack https://www.spice-space.org/download/gtk/spice-gtk-0.42.tar.xz spice-gtk
curl --fail --location --retry 3 --silent --show-error --output spice-macos.diff \
  https://gitlab.freedesktop.org/spice/spice-gtk/-/commit/1511f0ad5ea67b4657540c631e3a8c959bb8d578.diff
patch -d spice-gtk -p1 < spice-macos.diff
build_meson spice-gtk -Dgtk=disabled -Dwebdav=disabled -Dusbredir=enabled -Dlz4=disabled \
  -Dsasl=disabled -Dopus=disabled -Dsmartcard=disabled -Dpolkit=disabled \
  -Dintrospection=disabled -Dvapi=disabled -Dgtk_doc=disabled

python "$root/Scripts/prepare-spice.py" "$prefix"
