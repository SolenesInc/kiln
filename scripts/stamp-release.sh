#!/usr/bin/env sh
# Derives core/build_info.blood from package.blood's authoritative version for clean release builds.
# Usage: scripts/stamp-release.sh [repo-root]
set -eu

root="${1:-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)}"
pkg="$root/package.blood"
out="$root/core/build_info.blood"

[ -f "$pkg" ] || { echo "stamp-release: missing $pkg" >&2; exit 1; }

version="$(awk '
  /^[[:space:]]*version:[[:space:]]*"[^"]*"[[:space:]]*$/ {
    line = $0
    sub(/^[[:space:]]*version:[[:space:]]*"/, "", line)
    sub(/"[[:space:]]*$/, "", line)
    print line
    count++
  }
  END { if (count != 1) exit 2 }
' "$pkg")" || { echo "stamp-release: expected exactly one version field in $pkg" >&2; exit 1; }

case "$version" in
  ''|*[!0-9.]*) echo "stamp-release: invalid stable version '$version' in $pkg" >&2; exit 1 ;;
esac

IFS=. read -r major minor patch extra <<EOF
$version
EOF
if [ -n "${extra:-}" ] || [ -z "${major:-}" ] || [ -z "${minor:-}" ] || [ -z "${patch:-}" ] || [ "$major.$minor.$patch" != "$version" ]; then
  echo "stamp-release: expected MAJOR.MINOR.PATCH in $pkg, got '$version'" >&2
  exit 1
fi
for part in "$major" "$minor" "$patch"; do
  case "$part" in
    0) ;;
    0*) echo "stamp-release: leading zero not allowed in '$version'" >&2; exit 1 ;;
  esac
done

cat > "$out" <<EOF
namespace kiln.version

/// Compiled release string. Plain \`blood build\` uses \`"dev"\`.
/// Clean release packaging runs \`scripts/stamp-release.sh\` to derive \`X.Y.Z\` from \`package.blood\`.
pub const RELEASE: str = "$version"
EOF

printf '%s\n' "$version"
