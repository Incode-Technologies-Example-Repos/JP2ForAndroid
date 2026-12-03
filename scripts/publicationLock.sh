#!/bin/bash
# Every publisher uses the same create-only Git reference, independent of its
# machine, checkout, Maven destination, or version. Never update or steal this ref.
publication_lock_repo="Incode-Technologies-Example-Repos/JP2ForAndroid"
publication_lock_ref="tags/jp2-publication-lock"
publication_lock_sha=""
publication_lock_attempted=false
publication_lock_acquired=false

publication_api() {
  gh api --hostname github.com -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' "$@"
}

acquire_publication_lock() {
  if ! command -v gh > /dev/null; then
    echo "Error: publication requires GitHub CLI (gh), authenticated with Contents write access to $publication_lock_repo." >&2
    return 1
  fi
  local base_sha nonce
  base_sha=$(publication_api "repos/$publication_lock_repo/git/ref/heads/master" --jq '.object.sha') || return 1
  [[ "$base_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  nonce=$(python3 -c 'import uuid; print(uuid.uuid4())') || return 1
  # A unique annotated tag object identifies this attempt. Do not put Maven URLs,
  # credentials, hostnames, or other local details in this public Git object.
  publication_lock_sha=$(publication_api "repos/$publication_lock_repo/git/tags" --method POST \
    -f tag=jp2-publication-lock -f message="Temporary JP2 publication lock: $nonce" \
    -f object="$base_sha" -f type=commit --jq '.sha') || return 1
  [[ "$publication_lock_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  # Set this before the request: its response can be lost after GitHub creates the
  # ref. Cleanup may delete it only if it points to this attempt's unique object.
  publication_lock_attempted=true
  if ! publication_api "repos/$publication_lock_repo/git/refs" --method POST \
      -f ref="refs/$publication_lock_ref" -f sha="$publication_lock_sha" > /dev/null; then
    echo "Error: could not acquire the shared publication lock. No Maven files were uploaded. Another publisher may hold it; see README.md for recovery." >&2
    return 1
  fi
  publication_lock_acquired=true
  echo "Acquired shared JP2 publication lock."
}

assert_publication_lock() {
  local current_sha
  current_sha=$(publication_api "repos/$publication_lock_repo/git/ref/$publication_lock_ref" --jq '.object.sha') || return 1
  if [[ "$publication_lock_acquired" != true || "$current_sha" != "$publication_lock_sha" ]]; then
    echo "Error: this process no longer owns the publication lock. Stopping uploads." >&2
    return 1
  fi
}

release_publication_lock() {
  [[ "$publication_lock_attempted" == true ]] || return 0
  local current_sha
  if ! current_sha=$(publication_api "repos/$publication_lock_repo/git/ref/$publication_lock_ref" --jq '.object.sha'); then
    echo "Error: could not check the publication lock during cleanup. Verify the lock before publishing again; see README.md." >&2
    return 1
  fi
  if [[ "$current_sha" != "$publication_lock_sha" ]]; then
    if [[ "$publication_lock_acquired" == true ]]; then
      echo "Error: the publication lock changed unexpectedly. Leaving the other owner's lock untouched." >&2
      return 1
    fi
    return 0
  fi
  if ! publication_api "repos/$publication_lock_repo/git/refs/$publication_lock_ref" --method DELETE > /dev/null; then
    echo "Error: could not release the publication lock. See README.md for recovery." >&2
    return 1
  fi
  publication_lock_acquired=false
}
