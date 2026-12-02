#!/usr/bin/env bash
# Publish wiki/ to the repository's GitHub Wiki after wiki_check.sh accepts it. The wiki must already exist:
# create its first page in GitHub once. Pages removed from wiki/ are removed from the wiki one named file at a time
# (git rm), never by a recursive delete; the clone is left in RUNNER_TEMP.

set -euo pipefail

wiki_dir=${1:-wiki}
repository=${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}
server_url=${GITHUB_SERVER_URL:-https://github.com}
: "${WIKI_TOKEN:?WIKI_TOKEN is required}"
source_sha=$(git rev-parse HEAD)
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
bash "$script_dir/wiki_check.sh" "$wiki_dir"

work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/zipir-wiki.XXXXXX")

# Keep the token out of Git arguments and the clone's saved remote URL.
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="http.${server_url%/}/.extraheader"
GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$WIKI_TOKEN" | base64 | tr -d '\n')"
export GIT_CONFIG_VALUE_0
export GIT_TERMINAL_PROMPT=0

wiki_repo="$work/wiki"
if ! git clone --quiet --depth 1 "${server_url%/}/${repository}.wiki.git" "$wiki_repo"; then
    echo "cannot clone the GitHub Wiki; enable it and create its first page in GitHub" >&2
    exit 1
fi
wiki_branch=$(git -C "$wiki_repo" symbolic-ref --quiet --short HEAD)

# Pages in the wiki that wiki/ no longer has.
while IFS= read -r -d '' page; do
    name=${page#"$wiki_repo"/}
    [[ -e "$wiki_dir/$name" ]] || git -C "$wiki_repo" rm --quiet -- "$name"
done < <(find "$wiki_repo" -mindepth 1 -maxdepth 1 -type f -name '*.md' -print0)
cp -- "$wiki_dir"/*.md "$wiki_repo/"
if [[ -d "$wiki_repo/assets" ]]; then
    while IFS= read -r -d '' image; do
        name=${image#"$wiki_repo"/}
        [[ -e "$wiki_dir/$name" ]] || git -C "$wiki_repo" rm --quiet -- "$name"
    done < <(find "$wiki_repo/assets" -mindepth 1 -maxdepth 1 -type f -print0)
fi
if [[ -d "$wiki_dir/assets" ]]; then
    mkdir -p "$wiki_repo/assets"
    cp -- "$wiki_dir"/assets/*.png "$wiki_repo/assets/"
fi

git -C "$wiki_repo" add --all
if git -C "$wiki_repo" diff --cached --quiet --exit-code; then
    echo "wiki is already synchronized"
    exit 0
fi
git -C "$wiki_repo" diff --cached --name-status
git -C "$wiki_repo" config user.name 'github-actions[bot]'
git -C "$wiki_repo" config user.email '41898282+github-actions[bot]@users.noreply.github.com'
git -C "$wiki_repo" commit --quiet -m "docs: sync wiki from ${source_sha:0:12}"
git -C "$wiki_repo" push --quiet origin "HEAD:$wiki_branch"

local_sha=$(git -C "$wiki_repo" rev-parse HEAD)
remote_sha=$(git -C "$wiki_repo" ls-remote origin "refs/heads/$wiki_branch" | awk 'NR == 1 { print $1 }')
if [[ "$remote_sha" != "$local_sha" ]]; then
    echo "wiki push verification failed: local=$local_sha remote=${remote_sha:-missing}" >&2
    exit 1
fi
echo "published wiki commit $local_sha from source $source_sha"
