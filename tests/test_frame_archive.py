import json
import os
from pathlib import Path
import shlex
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch

import frame_archive


def command_for(response, log_path=None):
    script = (
        "import json,sys; payload=json.loads(sys.stdin.read()); "
        + (f"open({str(log_path)!r},'a').write(json.dumps(payload)+'\\n'); " if log_path else "")
        + f"print(json.dumps({response!r}))"
    )
    return shlex.join([sys.executable, "-c", script])


class FrameArchiveTests(unittest.TestCase):
    def test_waiting_for_frame_does_not_lock_new_download_intents(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "state"
            media = root / "finished.mp4"
            media.write_bytes(b"fixture")
            task = {"backend": "bt", "id": "finished", "status": "complete", "path": str(media), "order": 1}
            entered, release = threading.Event(), threading.Event()
            real_run = frame_archive.subprocess.run

            def wait_for_frame(*args, **kwargs):
                entered.set()
                release.wait(5)
                return real_run(*args, **kwargs)

            command = command_for({"ok": True, "result": {"status": "registered"}})
            with patch.dict(os.environ, {"MORA_FRAME_ARCHIVE_COMMAND": command}), \
                    patch.object(frame_archive.subprocess, "run", side_effect=wait_for_frame), ThreadPoolExecutor(2) as pool:
                finished = pool.submit(frame_archive.archive_task, task, state)
                try:
                    self.assertTrue(entered.wait(2))
                    queued = pool.submit(frame_archive.register_intent, state, {"backend": "bt", "id": "next"})
                    self.assertEqual(queued.result(timeout=1.0)["status"], "pending")
                    frame_archive.register_intent(state, {"backend": "bt", "id": "finished", "order": 2})
                finally:
                    release.set()
                self.assertTrue(finished.result(timeout=2.0)["ok"])
            self.assertEqual(frame_archive.ledger_snapshot(state)["intents"]["bt:next"]["status"], "pending")
            self.assertEqual(frame_archive.ledger_snapshot(state)["intents"]["bt:finished"]["status"], "pending")

    def test_conflict_response_never_marks_a_download_archived(self):
        import subprocess
        for result in ({"status": "conflict"}, {"status": "offline"}, None):
            reply = subprocess.CompletedProcess([], 0, json.dumps({"ok": True, "result": result}), "")
            self.assertFalse(frame_archive._parse_response(reply, "example")["ok"])

    def test_archive_is_explicit_idempotent_and_retries_failures(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "state"
            media = root / "finished.mp4"
            media.write_bytes(b"fixture-media")
            task = {"backend": "youtube", "id": "job-1", "status": "complete",
                    "path": str(media), "size": media.stat().st_size,
                    "name": "Fixture", "source": "https://youtu.be/abcdefghijk",
                    "video_id": "abcdefghijk", "fileIdentity": [media.stat().st_dev, media.stat().st_ino, media.stat().st_size, media.stat().st_mtime_ns]}
            log = root / "calls.jsonl"
            with patch.dict(os.environ, {"MORA_FRAME_ARCHIVE_COMMAND": command_for({"ok": True, "result": {"status": "registered", "asset": {"asset_uuid": "asset-1"}}}, log)}):
                first = frame_archive.archive_task(task, state)
                second = frame_archive.archive_task(task, state)
            self.assertTrue(first["ok"])
            self.assertTrue(second["idempotent"])
            self.assertEqual(len(log.read_text().splitlines()), 1)
            self.assertIs(json.loads(log.read_text())["params"]["prepare_video_cover"], True)
            ledger = frame_archive.ledger_snapshot(state)
            self.assertEqual(ledger["intents"]["youtube:job-1"]["status"], "archived")

            with patch.dict(os.environ, {"MORA_FRAME_ARCHIVE_COMMAND": command_for({"ok": False, "error": {"message": "temporarily unavailable"}})}):
                failure = frame_archive.archive_task({**task, "id": "job-2"}, state, retry=True)
            self.assertFalse(failure["ok"])
            self.assertIn("temporarily unavailable", failure["error"])

    def test_finished_file_validation_rejects_symlink_and_non_complete(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            media = root / "finished.mp4"
            media.write_bytes(b"fixture")
            with self.assertRaises(ValueError):
                frame_archive.archive_task({"status": "active", "path": str(media)}, root / "state")
            skipped = frame_archive.archive_task({"status": "complete", "path": str(root / "notes.txt")}, root / "state")
            self.assertEqual(skipped["status"], "skipped")
            link = root / "link.mp4"
            link.symlink_to(media)
            with self.assertRaises(ValueError):
                frame_archive.archive_task({"status": "complete", "path": str(link)}, root / "state")


if __name__ == "__main__":
    unittest.main()
