#!/bin/bash
# Bind a version to its complete file set before the first Maven PUT. This ref is
# permanent and is never removed during temporary-lock recovery.
pin_release_manifest() {
  local manifest_file="$work_dir/release-manifest.json"
  local manifest_ref existing_sha existing_message manifest_sha source_sha
  manifest_ref=$(python3 - "$repo_dir" "$manifest_file" <<'PY'
import hashlib, json, pathlib, sys
root, output = map(pathlib.Path, sys.argv[1:])
poms = list(root.rglob("*.pom"))
if len(poms) != 1:
    raise SystemExit("Error: publish exactly one artifact version per command.")
version_path = poms[0].parent.relative_to(root).as_posix()
files = {}
for path in sorted(root.rglob("*")):
    if not path.is_file() or path.name.startswith("maven-metadata.xml"):
        continue
    if path.parent != poms[0].parent:
        raise SystemExit("Error: every release file must belong to the same artifact version.")
    files[path.relative_to(root).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
output.write_text(json.dumps({"schema": 1, "versionPath": version_path, "files": files}, sort_keys=True))
print("tags/jp2-release-manifest-" + hashlib.sha256(version_path.encode()).hexdigest())
PY
  ) || return 1
  existing_sha=$(publication_api "repos/$publication_lock_repo/git/matching-refs/$manifest_ref" \
    | python3 -c 'import json,sys; refs=json.load(sys.stdin); print(next((r["object"]["sha"] for r in refs if r["ref"] == "refs/"+sys.argv[1]), ""))' "$manifest_ref") || return 1
  if [[ -n "$existing_sha" ]]; then
    existing_message=$(publication_api "repos/$publication_lock_repo/git/tags/$existing_sha" --jq '.message') || return 1
    if [[ "$existing_message" != "$(cat "$manifest_file")" ]]; then
      echo "Error: the complete artifact set differs from the permanent release manifest. Use the original staged files or a new version." >&2
      return 1
    fi
    echo "Verified the permanent release manifest."
    return 0
  fi
  source_sha=$(git -C "$scripts_dir/.." rev-parse HEAD) || return 1
  manifest_sha=$(publication_api "repos/$publication_lock_repo/git/tags" --method POST \
    -f tag="${manifest_ref#tags/}" -f message="$(cat "$manifest_file")" \
    -f object="$source_sha" -f type=commit --jq '.sha') || return 1
  [[ "$manifest_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  publication_api "repos/$publication_lock_repo/git/refs" --method POST \
    -f ref="refs/$manifest_ref" -f sha="$manifest_sha" > /dev/null || return 1
  echo "Pinned permanent release manifest: refs/$manifest_ref"
}
