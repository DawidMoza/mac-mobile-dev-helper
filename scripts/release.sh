#!/usr/bin/env bash
# Validate committed source on the Mac. Only --push publishes a release.
set -euo pipefail

fail() {
  echo "$*" >&2
  exit 1
}

tag="${1:-}"
mode="${2:---check}"
if [[ $# -gt 2 || ! "$tag" =~ ^v[1-9][0-9]*$ || ( "$mode" != --check && "$mode" != --push ) ]]; then
  echo "Usage: $0 vNUMBER [--check | --push]" >&2
  exit 2
fi

cd "$(dirname "$0")/.."
commit="$(git rev-parse --verify HEAD)"
git show --check --oneline "$commit"
if [[ "$mode" == --push ]]; then
  branch="$(git symbolic-ref --quiet --short HEAD)" || fail "Check out the release branch first."
  remote="$(git config --get "branch.$branch.remote" || echo origin)"
  target="$(git config --get "branch.$branch.merge" || echo "refs/heads/$branch")"
  [[ "$target" == refs/heads/* && "$remote" != . ]] || fail "Check the upstream branch."
  existing="$(git ls-remote --refs "$remote" "refs/tags/$tag")"
  [[ -z "$existing" ]] || fail "Tag $tag already exists on $remote."
  # A failed atomic push can leave a local tag. Retry only the same commit.
  if git show-ref --verify --quiet "refs/tags/$tag"; then
    [[ "$(git rev-parse "refs/tags/$tag^{commit}")" == "$commit" ]] ||
      fail "Local tag $tag already refers to another commit."
  fi
fi

# Test exactly what the updater will clone. Keep the checkout and its dist untouched.
[[ ! -L temporary ]] || fail "The project's temporary/ directory must not be a symlink."
git check-ignore -q temporary/release-check || fail "Expected temporary/ to be ignored by Git."
mkdir -p temporary
(
  scratch="$(mktemp -d "$PWD/temporary/release.XXXXXXXX")"
  cleanup() {
    local protected
    if [[ -d "$scratch" && ! -L "$scratch" && ! -L "${scratch%/*}" ]] &&
        protected="$(find "$scratch" -name .dev -print -quit)" && [[ -z "$protected" ]]; then
      find "$scratch" -depth -delete
    else
      echo "Please review the retained build directory $scratch" >&2
    fi
  }
  trap cleanup EXIT
  mkdir "$scratch/src" "$scratch/tmp"
  git archive "$commit" -- . ':(glob,exclude)**/.dev/**' ':(exclude)temporary/**' | tar -xf - -C "$scratch/src"
  export TMPDIR="$scratch/tmp/"
  cd "$scratch/src"
  unset VERSION BUNDLE_VERSION
  swift test
  ./scripts/build-app.sh
  app="dist/Mac Mobile Dev Helper.app"
  version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
  [[ "v$version" == "$tag" ]] || fail "Built v$version, expected $tag. Check the committed version."
  [[ -x "$app/Contents/MacOS/MobileDevHelper" ]] || fail "Missing app executable."
  codesign --verify --deep --strict "$app"
)

echo "Validated $tag at $commit."
[[ "$mode" == --push ]] || exit 0
[[ "$(git rev-parse HEAD)" == "$commit" && "$(git symbolic-ref --short HEAD)" == "$branch" ]] ||
  fail "The branch changed during validation. Run the checks again."
if ! git show-ref --verify --quiet "refs/tags/$tag"; then
  git tag "$tag" "$commit"
fi
[[ "$(git rev-parse "refs/tags/$tag^{commit}")" == "$commit" ]] || fail "Tag changed during validation."
git push --atomic --no-follow-tags "$remote" "$commit:$target" "refs/tags/$tag:refs/tags/$tag"
echo "Pushed $tag. Verify the Release workflow, the public release and the update in the installed app."
