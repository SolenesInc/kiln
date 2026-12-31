#!/usr/bin/env bash
# Verified GitHub Release guard and publisher for kiln release workflows.
#
# Subcommands:
#   verify-tag-ref --repo OWNER/REPO --tag vX.Y.Z --commit <40-hex-sha>
#   check-unpublished --repo OWNER/REPO --tag vX.Y.Z
#   publish --repo OWNER/REPO --tag vX.Y.Z --commit <40-hex-sha> --dir <verified-dir>
#
# Requires GH_TOKEN in environment (the job's own GITHUB_TOKEN) and `gh` + `python3`.
set -euo pipefail
export LC_ALL=C

die() { printf 'publish-release.sh: %s\n' "$*" >&2; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"; }

resolve_tag_commit() {
  local repo="$1" tag="$2"
  local ref_json obj_type obj_sha hops=0
  ref_json="$(gh api "repos/${repo}/git/ref/tags/${tag}")" || die "tag ref refs/tags/${tag} not found in ${repo}"
  local parsed
  parsed="$(python3 -c '
import json, sys
want_ref = f"refs/tags/{sys.argv[1]}"
data = json.load(sys.stdin)
if not isinstance(data, dict) or data.get("ref") != want_ref:
    sys.exit(f"publish-release.sh: exact tag ref {want_ref} not found")
obj = data["object"]
print(obj["type"], obj["sha"])
' "$tag" <<< "$ref_json")"
  read -r obj_type obj_sha <<< "$parsed"

  while [ "$obj_type" = "tag" ]; do
    hops=$((hops + 1))
    [ "$hops" -le 5 ] || die "annotated tag chain for ${tag} exceeded 5 hops"
    local tag_json
    tag_json="$(gh api "repos/${repo}/git/tags/${obj_sha}")" || die "failed to resolve annotated tag object ${obj_sha}"
    parsed="$(python3 -c '
import json, sys
obj = json.load(sys.stdin)["object"]
print(obj["type"], obj["sha"])
' <<< "$tag_json")"
    read -r obj_type obj_sha <<< "$parsed"
  done

  [ "$obj_type" = "commit" ] || die "tag ${tag} resolved to unexpected Git object type '${obj_type}'"
  printf '%s\n' "$obj_sha"
}

cmd_verify_tag_ref() {
  local repo="" tag="" commit=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --tag) tag="${2:-}"; shift 2 ;;
      --commit) commit="${2:-}"; shift 2 ;;
      *) die "verify-tag-ref: unknown argument '$1'" ;;
    esac
  done
  [ -n "$repo" ] && [ -n "$tag" ] && [ -n "$commit" ] || die "verify-tag-ref: --repo, --tag, and --commit are required"
  need_cmd gh
  need_cmd python3

  local resolved
  resolved="$(resolve_tag_commit "$repo" "$tag")"
  if [ "$resolved" != "$commit" ]; then
    die "refusing moving ref: refs/tags/${tag} currently points to ${resolved}, expected ${commit}"
  fi
  printf 'verify-tag-ref ok: refs/tags/%s -> %s\n' "$tag" "$resolved"
}

find_tag_releases_json() {
  local repo="$1" tag="$2"
  local raw
  raw="$(gh api --paginate --slurp "repos/${repo}/releases?per_page=100")"
  python3 -c '
import json, sys
tag = sys.argv[1]
pages = json.load(sys.stdin)
matches = []
for page in pages:
    if isinstance(page, list):
        for rel in page:
            if rel.get("tag_name") == tag:
                matches.append({
                    "id": rel["id"],
                    "draft": bool(rel.get("draft")),
                    "target_commitish": rel.get("target_commitish", ""),
                    "html_url": rel.get("html_url", ""),
                    "assets": [{"id": a["id"], "name": a["name"], "size": a["size"]} for a in rel.get("assets", [])],
                })
print(json.dumps(matches))
' "$tag" <<< "$raw"
}

cmd_check_unpublished() {
  local repo="" tag=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --tag) tag="${2:-}"; shift 2 ;;
      *) die "check-unpublished: unknown argument '$1'" ;;
    esac
  done
  [ -n "$repo" ] && [ -n "$tag" ] || die "check-unpublished: --repo and --tag are required"
  need_cmd gh
  need_cmd python3

  local matches
  matches="$(find_tag_releases_json "$repo" "$tag")"
  python3 -c '
import json, sys
tag = sys.argv[1]
matches = json.load(sys.stdin)
published = [r for r in matches if not r["draft"]]
if published:
    rid = published[0]["id"]
    sys.exit(f"publish-release.sh: published release already exists for {tag} (id={rid}); refusing to replace published bytes")
drafts = [r for r in matches if r["draft"]]
if len(drafts) > 1:
    sys.exit(f"publish-release.sh: found {len(drafts)} draft releases for {tag}; refusing ambiguous state")
' "$tag" <<< "$matches"
  printf 'check-unpublished ok: no published release for %s\n' "$tag"
}

cmd_publish() {
  local repo="" tag="" commit="" dir=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --tag) tag="${2:-}"; shift 2 ;;
      --commit) commit="${2:-}"; shift 2 ;;
      --dir) dir="${2:-}"; shift 2 ;;
      *) die "publish: unknown argument '$1'" ;;
    esac
  done
  [ -n "$repo" ] && [ -n "$tag" ] && [ -n "$commit" ] && [ -n "$dir" ] || die "publish: --repo, --tag, --commit, and --dir are required"
  need_cmd gh
  need_cmd python3

  local lin="$dir/kiln-linux-x86_64.tar.gz"
  local mac="$dir/kiln-macos-arm64.tar.gz"
  local sums="$dir/SHA256SUMS"
  local installer="$dir/install.sh"
  [ -f "$lin" ] && [ -f "$mac" ] && [ -f "$sums" ] && [ -f "$installer" ] || die "publish: missing verified assets in $dir"

  # Re-verify tag ref has not moved before creating or modifying any draft.
  cmd_verify_tag_ref --repo "$repo" --tag "$tag" --commit "$commit"

  # Inspect existing releases for this tag: refuse published releases or mismatched drafts.
  local matches draft_id
  matches="$(find_tag_releases_json "$repo" "$tag")"
  draft_id="$(python3 -c '
import json, sys
tag, commit = sys.argv[1:3]
matches = json.load(sys.stdin)
published = [r for r in matches if not r["draft"]]
if published:
    rid = published[0]["id"]
    sys.exit(f"publish-release.sh: published release already exists for {tag} (id={rid}); refusing to replace published bytes")
drafts = [r for r in matches if r["draft"]]
if len(drafts) > 1:
    sys.exit(f"publish-release.sh: found {len(drafts)} draft releases for {tag}; refusing ambiguous state")
if len(drafts) == 1:
    d = drafts[0]
    did = d["id"]
    dc = d["target_commitish"]
    if dc != commit:
        sys.exit(
            f"publish-release.sh: existing draft release {did} targets {dc!r}, "
            f"expected {commit!r}; refusing to resume mismatched draft"
        )
    print(did)
else:
    print("")
' "$tag" "$commit" <<< "$matches")"

  local body
  body="$(cat <<EOF
Native release packages for kiln ${tag}.

Install the latest release, or update to it:

\`\`\`sh
curl -fsSL https://github.com/${repo}/releases/latest/download/install.sh | sh
\`\`\`

### Assets

- \`kiln-linux-x86_64.tar.gz\` — Linux x86_64 \`kiln\` and \`kiln-net\` binaries, \`cargo\` wrapper, and worker build-image recipe
- \`kiln-macos-arm64.tar.gz\` — macOS arm64 \`kiln\` and \`kiln-net\` binaries and \`cargo\` wrapper
- \`SHA256SUMS\` — SHA-256 checksums for both archives
- \`install.sh\` — downloads, verifies and installs the archive for your platform

### Checksums

\`\`\`text
$(cat "$sums")
\`\`\`

### Verify

\`\`\`sh
# Linux
sha256sum -c SHA256SUMS --ignore-missing

# macOS
shasum -a 256 -c SHA256SUMS --ignore-missing
\`\`\`
EOF
)"

  if [ -z "$draft_id" ]; then
    draft_id="$(gh api --method POST "repos/${repo}/releases" \
      -f tag_name="$tag" \
      -f target_commitish="$commit" \
      -f name="kiln ${tag}" \
      -f body="$body" \
      -F draft=true \
      -F prerelease=false \
      --jq '.id')"
    printf 'Created draft release %s for %s at %s\n' "$draft_id" "$tag" "$commit"
  else
    printf 'Resuming matching draft release %s for %s at %s\n' "$draft_id" "$tag" "$commit"
    # Clear any incomplete assets on the unpublished draft before uploading the verified set.
    local stale_ids
    stale_ids="$(gh api "repos/${repo}/releases/${draft_id}" --jq '.assets[].id')"
    while IFS= read -r aid; do
      [ -n "$aid" ] || continue
      gh api --method DELETE "repos/${repo}/releases/assets/${aid}" >/dev/null
    done <<< "$stale_ids"
    gh api --method PATCH "repos/${repo}/releases/${draft_id}" \
      -f tag_name="$tag" \
      -f target_commitish="$commit" \
      -f name="kiln ${tag}" \
      -f body="$body" \
      -F draft=true \
      -F prerelease=false >/dev/null
  fi

  local upload_url
  upload_url="$(gh api "repos/${repo}/releases/${draft_id}" --jq '.upload_url' | sed 's/{?name,label}$//')"
  [ -n "$upload_url" ] || die "could not determine upload_url for draft release $draft_id"

  upload_asset() {
    local file="$1" ctype="$2" name
    name="$(basename "$file")"
    curl --proto '=https' --tlsv1.2 -fsSL -X POST \
      -H "Authorization: Bearer ${GH_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      -H "Content-Type: ${ctype}" \
      --data-binary "@${file}" \
      "${upload_url}?name=${name}" >/dev/null
    printf 'Uploaded %s (%s bytes) to draft %s\n' "$name" "$(wc -c < "$file" | tr -d ' ')" "$draft_id"
  }

  upload_asset "$lin" "application/gzip"
  upload_asset "$mac" "application/gzip"
  upload_asset "$sums" "text/plain; charset=utf-8"
  upload_asset "$installer" "text/plain; charset=utf-8"

  # Verify the exact uploaded asset list and byte sizes on the draft before publishing.
  local lin_sz mac_sz sums_sz installer_sz
  lin_sz="$(wc -c < "$lin" | tr -d ' ')"
  mac_sz="$(wc -c < "$mac" | tr -d ' ')"
  sums_sz="$(wc -c < "$sums" | tr -d ' ')"
  installer_sz="$(wc -c < "$installer" | tr -d ' ')"

  local rel_json
  rel_json="$(gh api "repos/${repo}/releases/${draft_id}")"
  python3 -c '
import json, sys
lin_sz, mac_sz, sums_sz, installer_sz = [int(x) for x in sys.argv[1:5]]
rel = json.load(sys.stdin)
if not rel.get("draft"):
    sys.exit("publish-release.sh: expected release to remain a draft prior to final verification")
want = {
    "SHA256SUMS": sums_sz,
    "install.sh": installer_sz,
    "kiln-linux-x86_64.tar.gz": lin_sz,
    "kiln-macos-arm64.tar.gz": mac_sz,
}
got = {a["name"]: a["size"] for a in rel.get("assets", [])}
if len(rel.get("assets", [])) != len(want) or got != want:
    sys.exit(f"publish-release.sh: draft assets mismatch: got {got!r}, expected {want!r}")
' "$lin_sz" "$mac_sz" "$sums_sz" "$installer_sz" <<< "$rel_json"

  # Final moving-ref check immediately before making the release visible.
  cmd_verify_tag_ref --repo "$repo" --tag "$tag" --commit "$commit"

  local pub_json published_url
  pub_json="$(gh api --method PATCH "repos/${repo}/releases/${draft_id}" \
    -f tag_name="$tag" \
    -f target_commitish="$commit" \
    -F draft=false \
    -F prerelease=false)"
  published_url="$(python3 -c '
import json, sys
want_tag = sys.argv[1]
rel = json.load(sys.stdin)
rid = rel.get("id")
got_tag = rel.get("tag_name")
if rel.get("draft") is not False:
    sys.exit(f"publish-release.sh: release remained draft after publish: {rid}")
if got_tag != want_tag:
    sys.exit(f"publish-release.sh: published release tag_name {got_tag!r} != expected {want_tag!r}")
print(rel.get("html_url", ""))
' "$tag" <<< "$pub_json")"
  printf 'Published release %s: %s\n' "$tag" "$published_url"
}

subcmd="${1:-}"
[ -n "$subcmd" ] || die "usage: scripts/publish-release.sh <verify-tag-ref|check-unpublished|publish> [options]"
shift
case "$subcmd" in
  verify-tag-ref) cmd_verify_tag_ref "$@" ;;
  check-unpublished) cmd_check_unpublished "$@" ;;
  publish) cmd_publish "$@" ;;
  *) die "unknown subcommand '$subcmd'" ;;
esac
