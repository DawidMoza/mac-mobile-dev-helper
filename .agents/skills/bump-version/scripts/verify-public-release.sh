#!/usr/bin/env bash
set -euo pipefail

tag="${1:-}"
if [[ $# != 1 || ! "$tag" =~ ^v[0-9]+$ ]]; then
  echo "Usage: bash $0 vNUMBER" >&2
  exit 2
fi

repo="DawidMoza/mac-mobile-dev-helper"
releases="https://github.com/$repo/releases"
expected="$releases/tag/$tag"
request=(curl --disable -fsS --max-time 20 -A mac-mobile-dev-helper)

release="$("${request[@]}" -H 'Accept: application/vnd.github+json' \
  "https://api.github.com/repos/$repo/releases/latest")"
field() {
  /usr/bin/plutil -extract "$1" raw -expect "$2" - <<< "$release"
}

latest="$(field tag_name string)"
published="$(field published_at string)"
if [[ "$latest" != "$tag" || -z "$published" || "$(field draft bool)" != false ||
      "$(field prerelease bool)" != false || "$(field html_url string)" != "$expected" ]]; then
  echo "Expected $tag as the latest published stable release. GitHub returned $latest." >&2
  exit 1
fi
echo "Published $expected at $published"

# Match AppUpdateService's HEAD request without following the first redirect.
redirect="$("${request[@]}" --head --output /dev/null --write-out '%{redirect_url}' "$releases/latest")"
if [[ "$redirect" != "$expected" ]]; then
  echo "Expected $expected from the updater redirect. Got ${redirect:-no redirect}." >&2
  exit 1
fi
echo "Updater redirect matches $tag. Verify the offer in the installed app on this Mac."
