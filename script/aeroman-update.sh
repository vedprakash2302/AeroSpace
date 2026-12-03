#!/usr/bin/env bash
# Run by "Update Now" in Aeroman's Settings → General. It's inside the app, in Contents/Resources.
# Gets the newest source of the branch into a folder of its own, and installs it with that source's
# script/install-aeroman.sh. The installed app stays as it is if anything fails.
#
# Usage: aeroman-update.sh --repo <url> --branch <name> --revision <sha> --app <path> --status-file <path>
set -euo pipefail
trap '' HUP PIPE # Keeps going when the app that started it quits
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export GIT_TERMINAL_PROMPT=0

repo=""
branch=""
revision=""
app=""
status_file=""
while test $# -gt 0; do
    case $1 in
        --repo) repo="$2"; shift 2 ;;
        --branch) branch="$2"; shift 2 ;;
        --revision) revision="$2"; shift 2 ;;
        --app) app="$2"; shift 2 ;;
        --status-file) status_file="$2"; shift 2 ;;
        *) echo "Unknown option $1" > /dev/stderr; exit 1 ;;
    esac
done
for arg in "$repo" "$branch" "$revision" "$app" "$status_file"; do
    if test -z "$arg"; then echo "Missing an option" > /dev/stderr; exit 1; fi
done

[[ "$revision" =~ ^[0-9a-f]{40}$ ]] || { echo 'Invalid update revision' >&2; exit 1; }
git check-ref-format --branch "$branch" >/dev/null
echo "Downloading" > "$status_file"
echo "==> Updating $app from $repo, branch $branch, revision $revision"
source_dir=$(mktemp -d "${TMPDIR:-/tmp}/aeroman-update.XXXXXXXX")
trap 'rm -rf "$source_dir"' EXIT
git clone --quiet --single-branch --no-checkout --branch "$branch" -- "$repo" "$source_dir"
git -C "$source_dir" merge-base --is-ancestor "$revision" "refs/remotes/origin/$branch" || {
    echo 'The revision is no longer on the update branch. Check for updates again.' >&2
    exit 1
}
git -C "$source_dir" checkout --quiet --detach "$revision"

"$source_dir/script/install-aeroman.sh" --app "$app" --branch "$branch" --status-file "$status_file"
