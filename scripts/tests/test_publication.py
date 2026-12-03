"""Exercise the real uploader against local Maven and GitHub-ref test servers."""

import hashlib
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
REPO = "repos/Incode-Technologies-Example-Repos/JP2ForAndroid/git/"
REF = "tags/jp2-publication-lock"
ARTIFACT = "/maven/com/incode/sdk/jp2-android"
METADATA = ARTIFACT + "/maven-metadata.xml"

# No real GitHub requests: the stub accepts the production helper's CLI arguments
# and forwards them to the local server, including its atomic create-ref endpoint.
GH_STUB = '''#!/usr/bin/env python3
import json, os, sys, urllib.error, urllib.request
args = iter(sys.argv[1:])
assert next(args) == "api"
method, endpoint, fields, query = "GET", None, {}, None
for arg in args:
    if arg == "--hostname":
        assert next(args) == "github.com"
    elif arg == "-H":
        next(args)
    elif arg == "--method":
        method = next(args)
    elif arg == "-f":
        key, value = next(args).split("=", 1)
        fields[key] = value
    elif arg == "--jq":
        query = next(args)
    else:
        assert endpoint is None, arg
        endpoint = arg
payload = json.dumps(fields).encode() if fields else None
request = urllib.request.Request(os.environ["JP2_TEST_SERVER"] + "/github/" + endpoint,
                                 data=payload, method=method)
try:
    with urllib.request.urlopen(request, timeout=10) as response:
        data = json.loads(response.read() or b"{}")
except (urllib.error.HTTPError, urllib.error.URLError) as error:
    print(str(error), file=sys.stderr)
    sys.exit(1)
if query == ".sha":
    print(data["sha"])
elif query == ".object.sha":
    print(data["object"]["sha"])
elif query == ".message":
    print(data["message"])
else:
    print(json.dumps(data))
'''


def metadata(versions):
    root = ET.Element("metadata")
    versioning = ET.SubElement(root, "versioning")
    entries = ET.SubElement(versioning, "versions")
    for version in versions:
        ET.SubElement(entries, "version").text = version
    return ET.tostring(root)


def versions(data):
    return {v.text for v in ET.fromstring(data).findall("versioning/versions/version")}


class State:
    def __init__(self):
        self.mutex = threading.Lock()
        self.files = {}
        self.ref = None
        self.tags = {}
        self.manifest_refs = {}
        self.requests = []
        self.pause_path = None
        self.paused = threading.Event()
        self.resume = threading.Event()
        self.fail_path = None
        self.replace_owner_after_put = False
        self.lose_create_response = False
        self.deny_create = False
        self.drop_old_version = False
        self.metadata_written = False
        self.deny_delete = False
        self.defer_put_path = None
        self.defer_put_response = None
        self.committed = threading.Event()
        self.corrupt_get_path = None
        self.regenerated_metadata = None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, status, body=b""):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def handle_request(self):
        state = self.server.state
        path = self.path
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        with state.mutex:
            state.requests.append((self.command, path))
        if path.startswith("/github/" + REPO):
            endpoint = path.removeprefix("/github/" + REPO)
            with state.mutex:
                if self.command == "GET" and endpoint == "ref/heads/master":
                    return self.reply(200, {"object": {"sha": "a" * 40}})
                if self.command == "POST" and endpoint == "tags":
                    sha = hashlib.sha1(raw).hexdigest()
                    state.tags[sha] = json.loads(raw)
                    return self.reply(201, {"sha": sha})
                if self.command == "GET" and endpoint.startswith("tags/"):
                    return self.reply(200, state.tags[endpoint.removeprefix("tags/")])
                if self.command == "GET" and endpoint.startswith("matching-refs/"):
                    prefix = "refs/" + endpoint.removeprefix("matching-refs/")
                    return self.reply(200, [{"ref": ref, "object": {"sha": sha}}
                                            for ref, sha in state.manifest_refs.items() if ref.startswith(prefix)])
                if self.command == "POST" and endpoint == "refs":
                    value = json.loads(raw)
                    if value["ref"].startswith("refs/tags/jp2-release-manifest-"):
                        if value["ref"] in state.manifest_refs:
                            return self.reply(422)
                        state.manifest_refs[value["ref"]] = value["sha"]
                        return self.reply(201)
                    assert value["ref"] == "refs/" + REF
                    if state.deny_create:
                        return self.reply(403)
                    if state.ref is not None:
                        return self.reply(422)
                    state.ref = value["sha"]
                    return self.reply(500 if state.lose_create_response else 201)
                if self.command == "GET" and endpoint == "ref/" + REF:
                    return self.reply(200, {"object": {"sha": state.ref}}) if state.ref else self.reply(404)
                if self.command == "DELETE" and endpoint == "refs/" + REF:
                    if state.deny_delete:
                        return self.reply(403)
                    state.ref = None
                    return self.reply(204)
            return self.reply(404)
        if not path.startswith(("/maven/", "/packages/")):
            return self.reply(404)
        if self.command == "GET":
            with state.mutex:
                body = state.files.get(path)
                package_metadata = METADATA.replace("/maven/", "/packages/")
                if state.regenerated_metadata and path.startswith(package_metadata + "."):
                    algorithm = path.removeprefix(package_metadata + ".")
                    body = (hashlib.new(algorithm, state.files[package_metadata]).hexdigest().encode()
                            if algorithm in ("md5", "sha1") and package_metadata in state.files else None)
                if body is not None and path == state.corrupt_get_path:
                    body = b"corrupt checksum"
                if body is not None and path == METADATA and state.drop_old_version and state.metadata_written:
                    body = metadata(versions(body) - {"0.9"})
            return self.reply(200, body) if body is not None else self.reply(404)
        if self.command == "PUT":
            if path == state.defer_put_path:
                # Model a lost response: curl fails while the server still owns
                # an accepted write that can commit later.
                if state.defer_put_response:
                    self.reply(state.defer_put_response)
                else:
                    self.close_connection = True
                    self.connection.shutdown(socket.SHUT_RDWR)
                    self.connection.close()
                state.paused.set()
                if state.resume.wait(15):
                    with state.mutex:
                        state.files[path] = raw
                    state.committed.set()
                return
            if path == state.pause_path:
                state.paused.set()
                if not state.resume.wait(15):
                    return self.reply(403)
            with state.mutex:
                if path == state.fail_path:
                    return self.reply(403)
                state.files[path] = raw
                if state.regenerated_metadata and path == METADATA.replace("/maven/", "/packages/"):
                    state.files[path] = state.regenerated_metadata
                if path == METADATA:
                    state.metadata_written = True
                if state.replace_owner_after_put:
                    state.ref = "f" * 40
                    state.replace_owner_after_put = False
            return self.reply(201)
        return self.reply(405)

    do_GET = handle_request
    do_POST = handle_request
    do_PUT = handle_request
    do_DELETE = handle_request


class PublicationTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="jp2 publication tests ")
        self.addCleanup(self.tmp.cleanup)
        self.directory = Path(self.tmp.name)
        binary = self.directory / "bin"
        binary.mkdir()
        gh = binary / "gh"
        gh.write_text(GH_STUB)
        gh.chmod(0o755)
        self.state = State()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.state = self.state
        self.server.daemon_threads = True
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop_server)
        self.base = "http://127.0.0.1:" + str(self.server.server_port)
        self.env = dict(os.environ, PATH=str(binary) + os.pathsep + os.environ["PATH"],
                        JP2_TEST_SERVER=self.base, JP2_TEST_USER="test-user", JP2_TEST_PASSWORD="test-password")
        self.processes = []
        self.addCleanup(self.stop_processes)

    def stop_server(self):
        self.state.resume.set()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)

    def stop_processes(self):
        self.state.resume.set()
        for process in self.processes:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
            process.communicate(timeout=10)

    def stage(self, version="1.0", content=b"first decoder", label="first"):
        repo = self.directory / (label + " staging repo")
        target = repo / "com/incode/sdk/jp2-android" / version
        target.mkdir(parents=True)
        (target / ("jp2-android-" + version + ".aar")).write_bytes(content)
        (target / ("jp2-android-" + version + ".pom")).write_bytes(b"<project/>")
        return repo

    def start(self, stage, flag="--immutable"):
        command = ["bash", str(ROOT / "scripts/uploadStagedRepo.sh"), str(stage),
                   self.base + "/maven", "JP2_TEST_USER", "JP2_TEST_PASSWORD",
                   self.base + "/packages", "JP2_TEST_USER", "JP2_TEST_PASSWORD"]
        if flag:
            command.append(flag)
        process = subprocess.Popen(command, env=self.env, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, text=True, start_new_session=True)
        self.processes.append(process)
        return process

    def finish(self, process, success=True):
        output, _ = process.communicate(timeout=120)
        if success:
            self.assertEqual(process.returncode, 0, output)
        else:
            self.assertNotEqual(process.returncode, 0, output)
        return output

    def puts(self):
        return [path for method, path in self.state.requests if method == "PUT"]

    def test_publish_and_retry_preserve_bytes_metadata_and_spaces(self):
        self.state.files[METADATA] = metadata(["0.9"])
        stage = self.stage()
        self.finish(self.start(stage))
        self.assertEqual(versions(self.state.files[METADATA]), {"0.9", "1.0"})
        self.assertIsNone(self.state.ref)
        for algorithm in ("md5", "sha1", "sha256", "sha512"):
            expected = hashlib.new(algorithm, self.state.files[METADATA]).hexdigest().encode()
            self.assertEqual(self.state.files[METADATA + "." + algorithm], expected)
        version_puts = [p for p in self.puts() if "/1.0/" in p]
        self.finish(self.start(stage))
        self.assertEqual([p for p in self.puts() if "/1.0/" in p], version_puts)

    def test_existing_different_version_bytes_are_rejected_by_default(self):
        path = ARTIFACT + "/1.0/jp2-android-1.0.aar"
        self.state.files[path] = b"already published"
        self.finish(self.start(self.stage(), flag=None), success=False)
        self.assertEqual(self.state.files[path], b"already published")
        self.assertEqual(self.puts(), [])
        self.assertIsNone(self.state.ref)

    def test_conflict_on_second_repository_prevents_all_uploads(self):
        path = ARTIFACT.replace("/maven/", "/packages/") + "/1.0/jp2-android-1.0.aar"
        self.state.files[path] = b"already published elsewhere"
        self.finish(self.start(self.stage()), success=False)
        self.assertEqual(self.puts(), [])
        self.assertEqual(self.state.files[path], b"already published elsewhere")
        self.assertIsNone(self.state.ref)

    def test_lock_remains_held_through_second_repository(self):
        path = ARTIFACT.replace("/maven/", "/packages/") + "/1.0/jp2-android-1.0.aar"
        self.state.pause_path = path
        first = self.start(self.stage())
        self.assertTrue(self.state.paused.wait(90))
        owner = self.state.ref
        before = list(self.puts())
        self.finish(self.start(self.stage(content=b"other build", label="other")), success=False)
        self.assertEqual(self.puts(), before)
        self.assertEqual(self.state.ref, owner)
        self.state.resume.set()
        self.finish(first)
        self.assertEqual(self.state.files[path], b"first decoder")
        self.assertEqual(self.state.files[path.replace("/packages/", "/maven/")], b"first decoder")
        self.assertIsNone(self.state.ref)

    def test_partial_two_repository_release_rejects_other_bytes_then_resumes(self):
        stage = self.stage()
        path = ARTIFACT.replace("/maven/", "/packages/") + "/1.0/jp2-android-1.0.aar"
        self.state.fail_path = path
        self.finish(self.start(stage), success=False)
        self.assertIsNotNone(self.state.ref)
        self.state.fail_path = None
        self.state.ref = None  # Operator confirms the rejected PUT finished.
        before = list(self.puts())
        self.finish(self.start(self.stage(content=b"other build", label="other")), success=False)
        self.assertEqual(self.puts(), before)
        self.assertNotIn(path, self.state.files)
        self.finish(self.start(stage))
        self.assertEqual(self.state.files[path], self.state.files[path.replace("/packages/", "/maven/")])

    def test_single_destination_command_is_rejected_without_uploading(self):
        result = subprocess.run([
            "bash", str(ROOT / "scripts/uploadStagedRepo.sh"), str(self.stage()),
            self.base + "/maven", "JP2_TEST_USER", "JP2_TEST_PASSWORD",
        ], env=self.env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.state.requests, [])

    def test_recovery_rejects_changed_missing_file_even_when_uploaded_files_match(self):
        stage = self.stage()
        path = ARTIFACT + "/1.0/jp2-android-1.0.pom"
        self.state.fail_path = path
        self.finish(self.start(stage), success=False)
        self.assertNotIn(path, self.state.files)
        self.assertEqual(len(self.state.manifest_refs), 1)
        self.state.fail_path = None
        self.state.ref = None  # Operator confirms the rejected PUT finished.
        other = self.stage(label="other")  # Same AAR, different not-yet-uploaded POM.
        (other / path.removeprefix("/maven/")).write_bytes(b"<project>different build</project>")
        before = list(self.puts())
        output = self.finish(self.start(other), success=False)
        self.assertIn("permanent release manifest", output)
        self.assertEqual(self.puts(), before)
        self.finish(self.start(stage))
        self.assertEqual(self.state.files[path], b"<project/>")
        self.assertEqual(self.state.files[path.replace("/maven/", "/packages/")], b"<project/>")

    def test_retry_cannot_add_new_files_to_reserved_version(self):
        stage = self.stage()
        self.finish(self.start(stage))
        (stage / "com/incode/sdk/jp2-android/1.0/extra.jar").write_bytes(b"another artifact")
        before = list(self.puts())
        output = self.finish(self.start(stage), success=False)
        self.assertIn("permanent release manifest", output)
        self.assertEqual(self.puts(), before)

    def test_registry_generated_metadata_uses_served_xml_and_available_checksums(self):
        self.state.regenerated_metadata = (
            b"<metadata><groupId>com.incode.sdk</groupId><artifactId>jp2-android</artifactId>"
            b"<versioning><latest>1.0</latest><versions><version>0.9</version><version>1.0</version>"
            b"</versions><lastUpdated>20261203173107</lastUpdated></versioning></metadata>"
        )
        self.state.files[METADATA.replace("/maven/", "/packages/")] = metadata(["0.9"])
        self.finish(self.start(self.stage()))
        served = self.state.files[METADATA.replace("/maven/", "/packages/")]
        self.assertEqual(versions(served), {"0.9", "1.0"})
        self.assertIsNone(ET.fromstring(served).find("versioning/release"))
        self.assertIsNone(self.state.ref)

    def test_second_repository_checksum_mismatch_fails_publication(self):
        self.state.corrupt_get_path = METADATA.replace("/maven/", "/packages/") + ".sha256"
        output = self.finish(self.start(self.stage()), success=False)
        self.assertIn("checksum/readback verification", output)
        self.assertIsNone(self.state.ref)

    def test_staging_changes_do_not_change_the_second_repository_bytes(self):
        stage = self.stage()
        path = ARTIFACT + "/1.0/jp2-android-1.0.aar"
        self.state.pause_path = path
        first = self.start(stage)
        self.assertTrue(self.state.paused.wait(10))
        (stage / "com/incode/sdk/jp2-android/1.0/jp2-android-1.0.aar").write_bytes(b"rebuilt during release")
        self.state.resume.set()
        self.finish(first)
        self.assertEqual(self.state.files[path], b"first decoder")
        self.assertEqual(self.state.files[path.replace("/maven/", "/packages/")], b"first decoder")

    def test_check_only_needs_no_lock_and_writes_nothing(self):
        self.state.ref = "e" * 40
        self.finish(self.start(self.stage(), flag="--check-only"))
        self.assertEqual(self.puts(), [])
        self.assertFalse(any(path.startswith("/github/") for _method, path in self.state.requests))
        self.assertEqual(self.state.ref, "e" * 40)

    def test_concurrent_same_version_cannot_overwrite_first_publisher(self):
        path = ARTIFACT + "/1.0/jp2-android-1.0.aar"
        self.state.pause_path = path
        first = self.start(self.stage())
        self.assertTrue(self.state.paused.wait(90))
        owner = self.state.ref
        self.finish(self.start(self.stage(content=b"different bytes", label="second")), success=False)
        self.assertEqual(self.state.ref, owner)
        self.assertEqual(self.puts(), [path])
        self.state.resume.set()
        self.finish(first)
        self.assertEqual(self.state.files[path], b"first decoder")
        self.assertIsNone(self.state.ref)

    def test_metadata_lock_blocks_other_version_until_complete_then_retry_merges_all(self):
        self.state.files[METADATA] = metadata(["0.9"])
        self.state.pause_path = METADATA
        first = self.start(self.stage())
        self.assertTrue(self.state.paused.wait(90))
        second_stage = self.stage(version="2.0", label="second")
        before = list(self.puts())
        self.finish(self.start(second_stage), success=False)
        self.assertEqual(self.puts(), before)
        self.state.resume.set()
        self.finish(first)
        self.finish(self.start(second_stage))
        self.assertEqual(versions(self.state.files[METADATA]), {"0.9", "1.0", "2.0"})
        self.assertIsNone(self.state.ref)

    def test_failed_upload_retains_lock_until_manual_recovery_then_can_resume(self):
        stage = self.stage()
        self.state.fail_path = ARTIFACT + "/1.0/jp2-android-1.0.pom"
        self.finish(self.start(stage), success=False)
        self.assertIsNotNone(self.state.ref)
        before = list(self.puts())
        self.finish(self.start(stage), success=False)
        self.assertEqual(self.puts(), before)
        self.state.fail_path = None
        self.state.ref = None  # Operator confirms the failed PUT is finished.
        self.finish(self.start(stage))
        self.assertEqual(versions(self.state.files[METADATA]), {"1.0"})

    def assert_delayed_put_keeps_lock(self, path):
        self.state.defer_put_path = path
        stage = self.stage()
        first = self.start(stage)
        self.assertTrue(self.state.paused.wait(90))
        owner = self.state.ref
        output = self.finish(first, success=False)
        self.assertIn("Keeping the publication lock", output)
        self.assertEqual(self.state.ref, owner)
        self.finish(self.start(self.stage(version="2.0", label="second")), success=False)
        self.assertEqual(self.puts().count(path), 1)  # No automatic PUT retry.
        self.state.resume.set()
        self.assertTrue(self.state.committed.wait(5))
        self.assertEqual(self.state.ref, owner)
        self.state.ref = None  # Recover only after the delayed write completes.
        self.state.defer_put_path = None
        self.finish(self.start(stage))

    def test_lost_version_put_response_blocks_publishers_until_server_finishes(self):
        self.assert_delayed_put_keeps_lock(ARTIFACT + "/1.0/jp2-android-1.0.aar")

    def test_lost_metadata_put_response_blocks_publishers_until_server_finishes(self):
        self.assert_delayed_put_keeps_lock(METADATA)

    def test_accepted_but_pending_put_retains_lock(self):
        self.state.defer_put_response = 202
        self.assert_delayed_put_keeps_lock(ARTIFACT + "/1.0/jp2-android-1.0.aar")

    def test_terminated_put_retains_lock_until_server_finishes(self):
        path = ARTIFACT + "/1.0/jp2-android-1.0.aar"
        self.state.pause_path = path
        first = self.start(self.stage())
        self.assertTrue(self.state.paused.wait(10))
        owner = self.state.ref
        os.killpg(first.pid, signal.SIGTERM)
        self.finish(first, success=False)
        self.assertEqual(self.state.ref, owner)
        self.finish(self.start(self.stage(label="second")), success=False)
        self.assertEqual(self.puts(), [path])

    def test_older_retry_keeps_latest_and_release_at_newer_version(self):
        old_stage = self.stage()
        self.finish(self.start(old_stage))
        self.finish(self.start(self.stage(version="2.0", label="newer")))
        self.finish(self.start(old_stage))
        root = ET.fromstring(self.state.files[METADATA])
        self.assertEqual(root.findtext("versioning/latest"), "2.0")
        self.assertEqual(root.findtext("versioning/release"), "2.0")
        self.assertEqual(versions(self.state.files[METADATA]), {"1.0", "2.0"})

    def test_numeric_and_qualifier_ordering_uses_all_versions(self):
        old_versions = ["1.9", "1.10", "1.10-alpha1", "1.10-rc1",
                        "1.10-incode.2", "1.10-incode.10"]
        self.state.files[METADATA] = metadata(old_versions)
        self.finish(self.start(self.stage(version="1.10-incode.3")))
        root = ET.fromstring(self.state.files[METADATA])
        self.assertEqual(root.findtext("versioning/latest"), "1.10-incode.10")
        self.assertEqual(root.findtext("versioning/release"), "1.10-incode.10")
        ordered = [v.text for v in root.findall("versioning/versions/version")]
        self.assertEqual(ordered, ["1.9", "1.10-alpha1", "1.10-rc1", "1.10",
                                   "1.10-incode.2", "1.10-incode.3", "1.10-incode.10"])

    def test_snapshot_can_be_latest_but_not_release(self):
        self.state.files[METADATA] = metadata(["1.0", "2.0-SNAPSHOT"])
        self.finish(self.start(self.stage()))
        root = ET.fromstring(self.state.files[METADATA])
        self.assertEqual(root.findtext("versioning/latest"), "2.0-SNAPSHOT")
        self.assertEqual(root.findtext("versioning/release"), "1.0")

    def test_changed_owner_stops_writes_and_is_not_deleted(self):
        self.state.replace_owner_after_put = True
        self.finish(self.start(self.stage()), success=False)
        self.assertEqual(len(self.puts()), 1)
        self.assertEqual(self.state.ref, "f" * 40)

    def test_lost_create_response_cleans_up_only_our_lock(self):
        self.state.lose_create_response = True
        self.finish(self.start(self.stage()), success=False)
        self.assertEqual(self.puts(), [])
        self.assertIsNone(self.state.ref)

    def test_lock_permission_failure_uploads_nothing(self):
        self.state.deny_create = True
        self.finish(self.start(self.stage()), success=False)
        self.assertEqual(self.puts(), [])
        self.assertIsNone(self.state.ref)

    def test_metadata_readback_checks_older_versions_too(self):
        self.state.files[METADATA] = metadata(["0.9"])
        self.state.drop_old_version = True
        output = self.finish(self.start(self.stage()), success=False)
        self.assertIn("misses: 0.9", output)
        self.assertIsNone(self.state.ref)

    def test_release_failure_is_reported_and_leaves_lock_in_place(self):
        self.state.deny_delete = True
        output = self.finish(self.start(self.stage()), success=False)
        self.assertIn("could not release the publication lock", output)
        self.assertIsNotNone(self.state.ref)
        self.assertEqual(versions(self.state.files[METADATA]), {"1.0"})

    def test_killed_publisher_leaves_lock_for_explicit_recovery(self):
        path = ARTIFACT + "/1.0/jp2-android-1.0.aar"
        self.state.pause_path = path
        first = self.start(self.stage())
        self.assertTrue(self.state.paused.wait(10))
        owner = self.state.ref
        os.killpg(first.pid, signal.SIGKILL)
        self.finish(first, success=False)
        self.state.resume.set()
        self.finish(self.start(self.stage(label="second")), success=False)
        self.assertEqual(self.state.ref, owner)
        self.assertEqual(self.puts(), [path])


if __name__ == "__main__":
    unittest.main()
