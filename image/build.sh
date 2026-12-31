#!/usr/bin/env bash
# Makes the build image: a folder of system files, compilers and tools in which every build runs.
# usage: image/build.sh <folder for images>      prints the image's folder
#
# The folder is named by the checksum of this recipe (this script, the lock file and image/bin), so
# two workers with the same name have the same image. Needs curl, tar, xz and bwrap, and no root.
set -euo pipefail
export LC_ALL=C
here="$(cd "$(dirname "$0")" && pwd)"
name=ubuntu-24.04
lock="$here/$name.lock"
mkdir -p "$1"; images="$(cd "$1" && pwd)"
id="$(cd "$here" && sha256sum build.sh "$name.lock" bin/* | sha256sum | cut -c1-16)"
image="$images/$name-$id"
if [ -d "$image" ]; then echo "$image"; exit 0; fi

downloads="$images/downloads"; mkdir -p "$downloads"
fetch() { # <sha256> <url>: prints the file
  local file="$downloads/$1"
  if [ ! -f "$file" ]; then
    curl -fsSL --retry 3 "$2" -o "$file.part"
    echo "$1  $file.part" | sha256sum --quiet -c >&2
    mv "$file.part" "$file"
  fi
  echo "$file"
}

root="$image.part"; rm -rf "$root"; mkdir -p "$root/debs"
while read -r sum kind url; do
  file="$(fetch "$sum" "$url")"
  case "$kind" in
    base) tar -xzf "$file" -C "$root" --exclude='dev/*' ;;
    deb) ln "$file" "$root/debs/$sum.deb" ;;
    rust-*) mkdir -p "$root/rust-tars/$kind"; xz -dc "$file" > "$root/rust-tars/$kind/$sum.tar" ;;
    zig) mkdir -p "$root/opt/zig"; tar -xJf "$file" -C "$root/opt/zig" --strip-components=1 ;;
    mbx) mkdir -p "$root/opt/kiln/bin"; tar -xzf "$file" -C "$root/opt/kiln/bin" ;;
    *) echo "unknown kind in $lock: $kind" >&2; exit 1 ;;
  esac
done < "$lock"
cp "$here"/bin/* "$root/opt/kiln/bin/"
mkdir -p "$root/opt/kiln/mac-include/sys"
cat > "$root/opt/kiln/mac-include/sys/syscall.h" <<'EOF'
/* macOS deprecated syscall(2) in 10.12 and Zig's Darwin headers omit <sys/syscall.h>.
 * Projects such as jemalloc still include it unconditionally after configure disables
 * syscall(2) usage. */
#ifndef _SYS_SYSCALL_H_
#define _SYS_SYSCALL_H_
#endif
EOF

# The packages' own files are enough, so no install script runs. These lines do what the scripts of gcc, libc and
# ca-certificates would do.
bwrap --unshare-all --die-with-parent --clearenv --setenv PATH /usr/bin:/usr/sbin --bind "$root" / --proc /proc --dev /dev bash -ec '
  for deb in /debs/*.deb; do dpkg-deb -x "$deb" /; done
  ln -sf gcc /usr/bin/cc; ln -sf g++ /usr/bin/c++
  cat /usr/share/ca-certificates/mozilla/*.crt > /etc/ssl/certs/ca-certificates.crt
  ldconfig
  cc --version >/dev/null; [ -L /lib ]

  for tc in /rust-tars/rust-*; do
    [ -d "$tc" ] || continue
    /opt/kiln/bin/rust-toolchain "/opt/$(basename "$tc")" "$tc"/*.tar
  done'
rm -rf "$root/debs" "$root/rust-tars"
chmod -R u+w "$root"
mv "$root" "$image"
echo "$image"
