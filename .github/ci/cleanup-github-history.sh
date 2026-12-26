#!/usr/bin/env bash
set -Eeuo pipefail
set +x
umask 022

: "${GH_TOKEN:?GH_TOKEN must be provided by the workflow}"
: "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"

PUBLIC_REPO="RodmanWang/mylede"
PRIVATE_REPO="${PRIVATE_REPO:-RodmanWang/mylede-c}"
FIRMWARE_ASSET="openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
CURRENT_RUN_ID="$GITHUB_RUN_ID"

warn() {
  echo "::warning::$*"
}

delete_failed_runs() {
  local repo="$1" ids id
  ids="$(gh api --paginate --slurp "repos/$repo/actions/runs?per_page=100&status=completed" |
    jq -r 'map(.workflow_runs[]) | .[] | select(.conclusion == "failure" or .conclusion == "cancelled") | .id')"

  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    if [[ "$repo" == "$GITHUB_REPOSITORY" && "$id" == "$CURRENT_RUN_ID" ]]; then
      continue
    fi
    if gh api --silent --method DELETE "repos/$repo/actions/runs/$id"; then
      echo "Deleted failed/cancelled workflow run: $repo#$id"
    else
      warn "Could not delete workflow run $repo#$id"
    fi
  done <<< "$ids"
}

echo "Cleaning failed and cancelled workflow runs..."
delete_failed_runs "$PUBLIC_REPO"
delete_failed_runs "$PRIVATE_REPO"

echo "Applying private firmware release retention (keep the two newest firmware releases)..."
release_json="$(gh api --paginate --slurp "repos/$PRIVATE_REPO/releases?per_page=100")"
old_releases="$(jq -r --arg asset "$FIRMWARE_ASSET" '
  add
  | map(select(.draft == false and .prerelease == false and .published_at != null
      and any(.assets[]?; .name == $asset)))
  | sort_by(.published_at)
  | reverse
  | .[2:][]
  | [.id, .tag_name]
  | @tsv
' <<< "$release_json")"

while IFS=$'\t' read -r release_id tag; do
  [[ -n "$release_id" && -n "$tag" ]] || continue
  if gh api --silent --method DELETE "repos/$PRIVATE_REPO/releases/$release_id"; then
    encoded_tag="$(jq -rn --arg value "$tag" '$value | @uri')"
    if gh api --silent --method DELETE "repos/$PRIVATE_REPO/git/refs/tags/$encoded_tag"; then
      echo "Deleted old firmware release and tag: $PRIVATE_REPO $tag"
    else
      warn "Deleted release $release_id but could not delete tag $tag in $PRIVATE_REPO"
    fi
  else
    warn "Could not delete old firmware release $release_id ($tag) in $PRIVATE_REPO"
  fi
done <<< "$old_releases"

delete_orphan_managed_tags() {
  local repo="$1" tmp_tags tmp_release_tags tag encoded_tag
  tmp_tags="$(mktemp)"
  tmp_release_tags="$(mktemp)"
  trap 'rm -f "$tmp_tags" "$tmp_release_tags"' RETURN

  gh api --paginate --slurp "repos/$repo/git/matching-refs/tags/" |
    jq -r 'add[] | .ref | sub("^refs/tags/"; "")' > "$tmp_tags"
  gh api --paginate --slurp "repos/$repo/releases?per_page=100" |
    jq -r 'add[] | .tag_name' > "$tmp_release_tags"

  while IFS= read -r tag; do
    [[ "$tag" == mylede-v* || "$tag" == mylede-diagnostics-* ]] || continue
    if ! grep -Fxq -- "$tag" "$tmp_release_tags"; then
      encoded_tag="$(jq -rn --arg value "$tag" '$value | @uri')"
      if gh api --silent --method DELETE "repos/$repo/git/refs/tags/$encoded_tag"; then
        echo "Deleted orphan managed tag: $repo $tag"
      else
        warn "Could not delete orphan managed tag $repo $tag"
      fi
    fi
  done < "$tmp_tags"

  rm -f "$tmp_tags" "$tmp_release_tags"
  trap - RETURN
}

echo "Removing orphan tags created by the MyLEDE firmware workflows..."
delete_orphan_managed_tags "$PUBLIC_REPO"
delete_orphan_managed_tags "$PRIVATE_REPO"

echo "GitHub history cleanup completed."
