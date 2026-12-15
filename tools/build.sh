#!/usr/bin/env bash
# Application build. The locked patch includes src/runtime_inline.h, so this
# path needs neither a bootstrap executable nor the release test toolchain.
set -euo pipefail
cd "$(dirname "$0")/.."
for name in GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY; do
  if [[ -v $name ]]; then
    echo "Unset $name before building the independent compiler checkout" >&2
    exit 1
  fi
done

lock=requirements.lock.json
compiler=$(jq -er '.compiler.path' "$lock")
revision=$(jq -er '.compiler.base_commit' "$lock")
expected=$(jq -er '.compiler.patched_tree_sha256' "$lock")

verify() (
  cd "$1"
  if [[ ! -d .git || $(git rev-parse HEAD) != "$revision" ]]; then
    echo "Expected a Goose checkout at $revision in $PWD" >&2
    exit 1
  fi
  # Match tools/provenance.py: hash the compact, path-sorted JSON inventory
  # of actual file bytes, including the new files introduced by the patch.
  digest=$(git ls-files --cached --others --exclude-standard -z |
    xargs -0 sha256sum -z -- |
    jq -Rscaj 'split("\u0000") | map(select(length > 0) | {path: .[66:], sha256: .[:64]}) | sort_by(.path)' |
    sha256sum)
  if [[ ${digest%% *} != "$expected" ]]; then
    echo "Patched Goose source mismatch in $PWD. Preserve local changes and move the checkout aside before retrying." >&2
    exit 1
  fi
)

if [[ -e $compiler || -L $compiler ]]; then
  verify "$compiler"
else
  repository=$(jq -er '.compiler.repository' "$lock")
  stage=$(mktemp -d .bootstrap-XXXXXXXX)
  trap 'rm -rf -- "$stage"' EXIT
  git init --quiet "$stage"
  git -C "$stage" remote add origin "$repository"
  git -C "$stage" fetch --depth=1 --no-tags origin "$revision"
  git -C "$stage" checkout --detach "$revision"
  git -C "$stage" apply "$PWD/tools/compiler.patch"
  verify "$stage"
  mv -Tn -- "$stage" "$compiler"
  if [[ -d $stage ]]; then
    echo "$compiler appeared during setup; refusing to replace it" >&2
    exit 1
  fi
  trap - EXIT
fi

build=$compiler/build/user
cmake -S "$compiler" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build "$build" --target goose
"$build/goose" --version
