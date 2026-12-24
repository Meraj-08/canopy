#!/bin/bash
# Commit website/ alone onto the website-live branch and push it if it changed.
set -euo pipefail
branch=website-live
tree=$(git ls-tree HEAD website | git mktree)
[[ -n "$(git ls-tree "$tree" website)" ]] || { echo "website/ is missing" >&2; exit 1; }

parent=()
if git ls-remote --exit-code origin "refs/heads/$branch" >/dev/null; then
    git fetch -q origin "refs/heads/$branch"
    live=$(git rev-parse FETCH_HEAD)
    if [[ "$(git rev-parse "$live^{tree}")" == "$tree" ]]; then
        echo "website/ is already published"
        exit 0
    fi
    parent=(-p "$live")
else
    code=$?
    # 2 means the branch does not exist yet. Anything else is a real failure.
    [[ $code == 2 ]] || exit "$code"
fi

# Keep the author of the website change, since Vercel checks who made a commit.
source=$(git log -1 --format=%H -- website)
GIT_AUTHOR_NAME=$(git show -s --format=%an "$source")
GIT_AUTHOR_EMAIL=$(git show -s --format=%ae "$source")
export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL
export GIT_COMMITTER_NAME="github-actions[bot]"
export GIT_COMMITTER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com"
commit=$(git commit-tree "$tree" ${parent[@]+"${parent[@]}"} -m "Publish website from main ${source:0:8}")
git push origin "$commit:refs/heads/$branch"
