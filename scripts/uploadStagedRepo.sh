#!/bin/bash
set -eo pipefail

# Publishes one immutable staging snapshot to both Maven destinations under one
# shared lock. A conflict at either destination prevents every upload.
# Usage: uploadStagedRepo.sh <staging> <url1> <user-key1> <password-key1> <url2> <user-key2> <password-key2> [--immutable | --check-only]
if [ $# -lt 7 ] || [ $# -gt 8 ] || { [ $# -eq 8 ] && [ "$8" != "--immutable" ] && [ "$8" != "--check-only" ]; }; then
  echo "Usage: $0 <staging> <url1> <user-key1> <password-key1> <url2> <user-key2> <password-key2> [--immutable | --check-only]"
  echo "Both destinations are required in the same command. Single-repository uploads are not supported."
  exit 1
fi

source_dir="${1%/}"
repo_urls=("${2%/}" "${5%/}")
user_keys=("$3" "$6")
password_keys=("$4" "$7")
check_only=false
[ "${8:-}" == "--check-only" ] && check_only=true

source "$(dirname "$0")/mavenRepoCredentials.sh"
source "$(dirname "$0")/publicationLock.sh"
source "$(dirname "$0")/releaseManifest.sh"
scripts_dir=$(cd "$(dirname "$0")" && pwd)

if [ ! -d "$source_dir" ] || [[ "${repo_urls[0]}" == "${repo_urls[1]}" ]]; then
  echo "Error: supply an existing staging directory and two different destinations."
  exit 1
fi
users=()
passwords=()
for index in 0 1; do
  users[$index]=$(read_credential "${user_keys[$index]}")
  passwords[$index]=$(read_credential "${password_keys[$index]}")
  if [[ -z "${users[$index]}" || -z "${passwords[$index]}" ]]; then
    echo "Error: set ${user_keys[$index]} and ${password_keys[$index]} before publishing."
    exit 1
  fi
done
select_repository() {
  repo_url="${repo_urls[$1]}"
  user="${users[$1]}"
  password="${passwords[$1]}"
}

work_dir=$(mktemp -d)
publication_write_in_flight=false
cleanup() {
  local status=$?
  trap - EXIT
  if [[ "$publication_write_in_flight" == true ]]; then
    # Losing a response or interrupting curl does not cancel the server's PUT.
    # Keep the lock until an operator confirms the server has finished all writes.
    echo "Error: an upload may still be in flight. Keeping the publication lock; see README.md for recovery." >&2
    status=1
  elif ! release_publication_lock; then
    status=1
  fi
  rm -rf "$work_dir"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

repo_dir="$work_dir/staging"
mkdir "$repo_dir"
cp -R "$source_dir/." "$repo_dir/"

# Writes the .md5, .sha1, .sha256, and .sha512 files of one file, in the format that Gradle uses.
write_checksums() {
  local file="$1"
  local algorithm
  for algorithm in md5 sha1 sha256 sha512; do
    openssl dgst -"$algorithm" -r "$file" | cut -d' ' -f1 | tr -d '\n' > "$file.$algorithm"
  done
}

upload() {
  local file="$1"
  local path="${file#"$repo_dir"/}"
  local status
  assert_publication_lock
  publication_write_in_flight=true
  # Never retry a PUT automatically: a failed attempt may still commit remotely.
  if ! status=$(auth_curl --fail --silent --show-error --retry 0 --output /dev/null \
      --write-out '%{http_code}' --upload-file "$file" "$repo_url/$path"); then
    echo "Error: the upload of $path to $repo_url failed after $count files."
    exit 1
  fi
  if [[ "$status" != 200 && "$status" != 201 && "$status" != 204 ]]; then
    echo "Error: HTTP $status does not confirm a completed upload of $path."
    exit 1
  fi
  publication_write_in_flight=false
  count=$((count + 1))
}

# The staged maven-metadata.xml files list only the new versions, so the script merges them below.
staged_files=$(find "$repo_dir" -type f ! -name 'maven-metadata.xml*' | sort)
if [ -z "$staged_files" ]; then
  echo "Error: the staged repo has no version files."
  exit 1
fi

# An RC or a release version never changes after its first upload.
# Before any upload, the script compares each staged file with the file on the remote repo.
# An identical file is skipped, so a rerun after a broken upload can continue.
# A file with other bytes stops the job before any upload.
check_remote_files() {
  skipped=""
  remote_copy="$work_dir/version-file"
  differ=false
  while IFS= read -r file; do
    path="${file#"$repo_dir"/}"
    status=$(auth_curl --silent --show-error --location --retry 3 --output "$remote_copy" \
      --write-out '%{http_code}' "$repo_url/$path") || status=000
    if [[ "$status" == "200" ]]; then
      if cmp -s "$file" "$remote_copy"; then
        skipped="$skipped$path"$'\n'
      else
        echo "Error: $repo_url already has $path with other content."
        differ=true
      fi
    elif [[ "$status" != "404" ]]; then
      rm -f "$remote_copy"
      echo "Error: the check of $path on $repo_url failed with HTTP $status."
      exit 1
    fi
  done <<< "$staged_files"
  rm -f "$remote_copy"
  if [[ "$differ" == "true" ]]; then
    echo "Error: an RC or a release file must not change. The script did not upload anything to $repo_url."
    exit 1
  fi
}

# The maven-metadata.xml file of an artifact lists all its versions on the remote repo.
# Gradle reads it for dynamic versions (for example "+" or "latest.release").
# As Gradle does, the script adds the staged versions to the remote list and uploads the merged file.

# Downloads the maven-metadata.xml file of an artifact to <target>. Removes <target> if the file does not exist.
download_metadata() {
  local artifact_path="$1"
  local target="$2"
  local status
  status=$(auth_curl --silent --show-error --location --retry 3 --output "$target" \
    --write-out '%{http_code}' "$repo_url/$artifact_path/maven-metadata.xml") || status=000
  if [[ "$status" == "404" ]]; then
    rm -f "$target"
  elif [[ "$status" != "200" ]]; then
    echo "Error: the download of $artifact_path/maven-metadata.xml from $repo_url failed with HTTP $status."
    exit 1
  fi
}

# Writes <out> with the versions of <remote> plus the new versions. Without <remote>, it lists only the new versions.
merge_metadata() {
  python3 - "$scripts_dir" "$work_dir" "$@" <<'PY'
import json, os, subprocess, sys, time
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape

scripts_dir, work_dir, remote, out, artifact_path, *new_versions = sys.argv[1:]
parts = artifact_path.split("/")
versions = []
if os.path.exists(remote):
    versions = [v.text for v in ET.parse(remote).getroot().findall("versioning/versions/version")]
for version in new_versions:
    if version not in versions:
        versions.append(version)
versions_input = os.path.join(work_dir, "versions-input.json")
versions_output = os.path.join(work_dir, "versions-output.json")
with open(versions_input, "w") as f:
    json.dump(versions, f)
subprocess.run([
    "bash", os.path.join(scripts_dir, "..", "gradlew"),
    "--project-dir", os.path.join(scripts_dir, "maven-metadata"),
    "--quiet", "--console=plain", "orderVersions",
    "-PversionsInput=" + versions_input, "-PversionsOutput=" + versions_output,
], check=True)
with open(versions_output) as f:
    versions = json.load(f)
newest = versions[-1]
release = next((v for v in reversed(versions) if not v.upper().endswith("-SNAPSHOT")), None)
lines = [
    '<?xml version="1.0" encoding="UTF-8"?>',
    "<metadata>",
    "  <groupId>%s</groupId>" % escape(".".join(parts[:-1])),
    "  <artifactId>%s</artifactId>" % escape(parts[-1]),
    "  <versioning>",
    "    <latest>%s</latest>" % escape(newest),
] + (["    <release>%s</release>" % escape(release)] if release else []) + [
    "    <versions>",
] + ["      <version>%s</version>" % escape(v) for v in versions] + [
    "    </versions>",
    "    <lastUpdated>%s</lastUpdated>" % time.strftime("%Y%m%d%H%M%S", time.gmtime()),
    "  </versioning>",
    "</metadata>",
]
with open(out, "w") as f:
    f.write("\n".join(lines) + "\n")
PY
}

# Prints each expected version that <remote> does not list, including older releases.
missing_versions() {
  python3 - "$@" <<'PY'
import os, sys
import xml.etree.ElementTree as ET

expected, remote = sys.argv[1:]
expected_versions = {v.text for v in ET.parse(expected).getroot().findall("versioning/versions/version")}
listed = set()
if os.path.exists(remote):
    listed = {v.text for v in ET.parse(remote).getroot().findall("versioning/versions/version")}
print(" ".join(sorted(expected_versions - listed)))
PY
}

# Registries can regenerate XML formatting/timestamps and omit optional fields.
# Verify its identity and version pointers, then hash the actual served XML.
verify_metadata() {
  python3 - "$metadata" "$remote_metadata" <<'PY'
import sys
import xml.etree.ElementTree as ET
expected, actual = (ET.parse(path).getroot() for path in sys.argv[1:])
for path in ("groupId", "artifactId", "versioning/latest", "versioning/release"):
    value = actual.findtext(path)
    if path == "versioning/release" and value is None:
        continue  # Optional in Maven metadata; GitHub Packages does not emit it.
    if value != expected.findtext(path):
        raise SystemExit("Error: repository metadata differs at " + path)
PY
  local algorithm status expected_checksum actual_checksum served=0
  for algorithm in md5 sha1 sha256 sha512; do
    status=$(auth_curl --silent --show-error --location --retry 3 \
      --output "$work_dir/metadata-checksum" --write-out '%{http_code}' \
      "$repo_url/$artifact_path/maven-metadata.xml.$algorithm") || status=000
    if [[ "$status" == 404 ]]; then continue; fi
    if [[ "$status" != 200 ]]; then
      echo "Error: metadata checksum lookup failed with HTTP $status."
      exit 1
    fi
    expected_checksum=$(openssl dgst -"$algorithm" -r "$remote_metadata" | cut -d' ' -f1)
    actual_checksum=$(tr -d '[:space:]' < "$work_dir/metadata-checksum")
    if [[ "$expected_checksum" != "$actual_checksum" ]]; then
      echo "Error: metadata checksum/readback verification failed for $algorithm on $repo_url."
      exit 1
    fi
    served=$((served + 1))
  done
  if [[ "$served" == 0 ]]; then
    echo "Error: repository serves no checksums for its metadata."
    exit 1
  fi
}

upload_repository() {
  count=0
  while IFS= read -r file; do
    if [ -n "$skipped" ] && grep -qxF "${file#"$repo_dir"/}" <<< "$skipped"; then
      continue
    fi
    upload "$file"
  done <<< "$staged_files"
  [ -n "$skipped" ] && echo "Skipped $(printf '%s' "$skipped" | grep -c .) files that $repo_url already has with the same content."

  # Readback checks transfer integrity; the shared lock provides serialization.
  remote_copy="$work_dir/version-file"
  while IFS= read -r file; do
    path="${file#"$repo_dir"/}"
    if ! auth_curl --fail --silent --show-error --location --retry 3 --output "$remote_copy" "$repo_url/$path" \
        || ! cmp -s "$file" "$remote_copy"; then
      rm -f "$remote_copy"
      echo "Error: $path on $repo_url is not the staged file after the upload."
      exit 1
    fi
  done <<< "$staged_files"
  rm -f "$remote_copy"
  echo "Checked all $(printf '%s\n' "$staged_files" | grep -c .) files on $repo_url after the upload."
  # Metadata read/merge/write and its checksum uploads all run under the same lock.
  # The downloaded file stays outside the staged repo.
  remote_metadata="$work_dir/maven-metadata.xml"
  while IFS= read -r artifact_dir; do
    artifact_path="${artifact_dir#"$repo_dir"/}"
    metadata="$artifact_dir/maven-metadata.xml"
    versions=()
    while IFS= read -r version_dir; do
      versions+=("$(basename "$version_dir")")
    done < <(find "$artifact_dir" -mindepth 1 -maxdepth 1 -type d | sort)

    download_metadata "$artifact_path" "$remote_metadata"
    merge_metadata "$remote_metadata" "$metadata" "$artifact_path" "${versions[@]}"
    write_checksums "$metadata"
    for file in "$metadata" "$metadata".md5 "$metadata".sha1 "$metadata".sha256 "$metadata".sha512; do
      upload "$file"
    done

    download_metadata "$artifact_path" "$remote_metadata"
    missing=$(missing_versions "$metadata" "$remote_metadata")
    if [ -n "$missing" ]; then
      echo "Error: $artifact_path/maven-metadata.xml on $repo_url misses: $missing"
      exit 1
    fi
    verify_metadata
  done < <(find "$repo_dir" -name '*.pom' -exec dirname {} \; | while IFS= read -r version_dir; do dirname "$version_dir"; done | sort -u)
  echo "Uploaded $count files to $repo_url."
}

# The lock spans BOTH preflights, BOTH uploads, and their checksum verification.
# Check-only is diagnostic and does not reserve either destination.
if [[ "$check_only" != true ]]; then
  acquire_publication_lock
fi
skipped_by_repository=()
for index in 0 1; do
  select_repository "$index"
  check_remote_files
  skipped_by_repository[$index]="$skipped"
done
if [[ "$check_only" == true ]]; then
  echo "Checked both repositories: no staged file conflicts."
  exit 0
fi
pin_release_manifest
for index in 0 1; do
  select_repository "$index"
  skipped="${skipped_by_repository[$index]}"
  upload_repository
done
echo "Published and verified the same staging snapshot on both repositories."
