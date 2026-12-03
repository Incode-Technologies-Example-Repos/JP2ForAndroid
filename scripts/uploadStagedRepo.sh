#!/bin/bash
set -eo pipefail

# Uploads every file of a staged Maven repo to a remote Maven repo with HTTP PUT.
# It does not build anything, so the remote repo gets the exact staged files.
#
# Usage: scripts/uploadStagedRepo.sh <staged repo dir> <remote repo url> <user key> <password key> [--immutable | --check-only]
# The user and the password come from the environment variable with that key name.
# If the variable is empty, they come from the same key in ~/.gradle/gradle.properties.
# Every upload is immutable and holds the shared publication lock through metadata verification.
# --immutable is retained for existing callers. --check-only uploads nothing and does not reserve a version.

if [ $# -lt 4 ] || [ $# -gt 5 ] || { [ $# -eq 5 ] && [ "$5" != "--immutable" ] && [ "$5" != "--check-only" ]; }; then
  echo "Usage: $0 <staged repo dir> <remote repo url> <user key> <password key> [--immutable | --check-only]"
  exit 1
fi

repo_dir="${1%/}"
repo_url="${2%/}"
user_key="$3"
password_key="$4"
immutable=true
check_only=false
[ "${5:-}" == "--immutable" ] && immutable=true
[ "${5:-}" == "--check-only" ] && immutable=true && check_only=true

source "$(dirname "$0")/mavenRepoCredentials.sh"
source "$(dirname "$0")/publicationLock.sh"
scripts_dir=$(cd "$(dirname "$0")" && pwd)

user=$(read_credential "$user_key")
password=$(read_credential "$password_key")
if [ -z "$user" ] || [ -z "$password" ]; then
  echo "Error: there are no credentials for $repo_url. Set $user_key and $password_key."
  exit 1
fi

if [ ! -d "$repo_dir" ]; then
  echo "Error: the staged repo $repo_dir does not exist."
  exit 1
fi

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

# Acquire before reading the remote versions, and keep the lock until all version
# files, merged metadata, checksums, and readback checks are complete.
if [[ "$check_only" != true ]]; then
  acquire_publication_lock
fi

# An RC or a release version never changes after its first upload.
# Before any upload, the script compares each staged file with the file on the remote repo.
# An identical file is skipped, so a rerun after a broken upload can continue.
# A file with other bytes stops the job before any upload.
skipped=""
if [[ "$immutable" == "true" ]]; then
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
fi
if [[ "$check_only" == "true" ]]; then
  echo "Checked $repo_url: no staged file differs from a file that it already has."
  exit 0
fi

count=0
while IFS= read -r file; do
  if [ -n "$skipped" ] && grep -qxF "${file#"$repo_dir"/}" <<< "$skipped"; then
    continue
  fi
  upload "$file"
done <<< "$staged_files"
[ -n "$skipped" ] && echo "Skipped $(printf '%s' "$skipped" | grep -c .) files that $repo_url already has with the same content."

# Readback checks transfer integrity; the shared lock provides serialization.
if [[ "$immutable" == "true" ]]; then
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
fi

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
done < <(find "$repo_dir" -name '*.pom' -exec dirname {} \; | while IFS= read -r version_dir; do dirname "$version_dir"; done | sort -u)

echo "Uploaded $count files to $repo_url."
