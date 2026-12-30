#!/usr/bin/env bash
# Makes the build image: a folder of system files, compilers and tools in which every build runs.
# usage: image/build.sh <folder for images>      prints the image's folder
#
# The folder is named by the checksum of this recipe (this script, the lock file and image/bin), so
# two workers with the same name have the same image. Needs curl, tar, xz and bwrap, and no root.
set -euo pipefail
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
    rust-*) mkdir -p "$root/opt/$kind"; tar -xJf "$file" -C "$root/opt/$kind" --strip-components=2 --exclude='*/manifest.in' --exclude='*/share/doc' ;;
    zig) mkdir -p "$root/opt/zig"; tar -xJf "$file" -C "$root/opt/zig" --strip-components=1 ;;
    mbx) mkdir -p "$root/opt/kiln/bin"; tar -xzf "$file" -C "$root/opt/kiln/bin" ;;
    *) echo "unknown kind in $lock: $kind" >&2; exit 1 ;;
  esac
done < "$lock"
cp "$here"/bin/* "$root/opt/kiln/bin/"

# The packages' own files are enough, so no install script runs. These lines do what the scripts of gcc, libc and
# ca-certificates would do.
bwrap --unshare-all --die-with-parent --clearenv --setenv PATH /usr/bin:/usr/sbin --bind "$root" / --proc /proc --dev /dev bash -ec '
  for deb in /debs/*.deb; do dpkg-deb -x "$deb" /; done
  ln -sf gcc /usr/bin/cc; ln -sf g++ /usr/bin/c++
  cat /usr/share/ca-certificates/mozilla/*.crt > /etc/ssl/certs/ca-certificates.crt
  ldconfig
  cc --version >/dev/null; [ -L /lib ]

  # Inspect every Rust toolchain host rust-objcopy: if its loader path misses libLLVM, supply the
  # relative link inside that toolchain only where needed, keeping working layouts intact. Then
  # wrap rust-objcopy to translate KILNKIT placeholders into Mac linker strip flags.
  for tc in /opt/rust-*; do
    [ -d "$tc" ] || continue
    found=0
    for tool in "$tc"/lib/rustlib/*/bin/rust-objcopy; do
      [ -f "$tool" ] || continue
      found=1
      if ! env -i "$tool" --version >/dev/null 2>&1; then
        rpath="$(readelf -d "$tool" | sed -n "s/^.*(\(RUNPATH\|RPATH\)).*: \[\(.*\)\].*/\2/p" | head -n1)"
        if [ -n "$rpath" ]; then
          bin_dir="$(dirname "$tool")"
          target_dir=""
          IFS=: read -r -a entries <<< "$rpath"
          for entry in "${entries[@]}"; do
            cand="${entry//\$ORIGIN/$bin_dir}"
            cand="${cand//\$\{ORIGIN\}/$bin_dir}"
            [ -d "$cand" ] || continue
            cand="$(realpath "$cand")"
            case "$cand" in
              "$tc"/lib/rustlib/*) target_dir="$cand"; break ;;
            esac
          done
          if [ -n "$target_dir" ]; then
            while IFS= read -r dep; do
              [ -n "$dep" ] || continue
              if [ -f "$tc/lib/$dep" ] && [ ! -e "$target_dir/$dep" ] && [ ! -L "$target_dir/$dep" ]; then
                ln -s "$(realpath --relative-to="$target_dir" "$tc/lib/$dep")" "$target_dir/$dep"
              fi
            done < <(readelf -d "$tool" | sed -n "s/^.*(NEEDED).*Shared library: \[\(libLLVM[^]]*\)\].*/\1/p")
          fi
        fi
      fi
      env -i "$tool" --version >/dev/null
      mv "$tool" "$tool.real"
      cp /opt/kiln/bin/rust-objcopy-wrapper "$tool"
      chmod 0755 "$tool"
      env -i "$tool" --version >/dev/null
    done
    [ "$found" -gt 0 ] || { echo "missing host rust-objcopy in $tc" >&2; exit 1; }
  done
  rm -f /opt/kiln/bin/rust-objcopy-wrapper'
rm -rf "$root/debs"
chmod -R u+w "$root"
mv "$root" "$image"
echo "$image"
