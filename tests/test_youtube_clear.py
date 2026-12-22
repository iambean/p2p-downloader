"""Bulk YouTube task clearing keeps all media and temporary files."""

import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_queue


IDS = ["jNQXAC9IVRw", "dQw4w9WgXcQ", "9bZkp7q19f0"]


class YouTubeClearTests(unittest.TestCase):
    def make_job(self, state, directory, identifier, status):
        entry = {"id": identifier, "title": "Fixture " + identifier}
        entry = youtube_queue._validated_entries([entry])[0]
        job, record = youtube_queue._new_record(state, entry, directory)
        record["status"] = status
        youtube_queue.save(job, record)
        return job, record

    def test_terminal_records_are_cleared_without_touching_media_or_stage(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            jobs = [self.make_job(state, destination, identifier, "error") for identifier in IDS]
            media = destination / "finished.mp4"
            media.write_bytes(b"keep")
            stage = Path(jobs[0][1]["stage"])
            partial = stage / "video.part"
            partial.write_bytes(b"partial")
            result = youtube_queue.clear_tasks(state, [
                {"backend": "youtube", "id": record["id"], "status": "error"}
                for _, record in jobs
            ])
            self.assertEqual((result["cleared"], result["skipped"], result["failed"]), (3, 0, 0))
            self.assertEqual(media.read_bytes(), b"keep")
            self.assertEqual(partial.read_bytes(), b"partial")
            self.assertEqual(list((state / "gui/youtube").glob("*/task.json")), [])

    def test_unknown_stage_and_unrelated_directory_content_are_kept(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            destination = root / "downloads"
            destination.mkdir()
            state = root / "state"
            job, record = self.make_job(state, destination, IDS[0], "error")
            unrelated = job / "user-file"
            unrelated.write_bytes(b"keep")
            stage = Path(record["stage"])
            record.pop("stageIdentity")
            youtube_queue.save(job, record)
            result = youtube_queue.clear_tasks(state, [
                {"backend": "youtube", "id": record["id"], "status": "error"}])
            self.assertEqual(result["cleared"], 1)
            self.assertEqual(unrelated.read_bytes(), b"keep")
            self.assertTrue(stage.is_dir())
            self.assertFalse((job / "task.json").exists())

    def test_waiting_target_that_changed_verification_state_is_skipped(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_job(state, destination, IDS[0], "waiting")
            before = (job / "task.json").read_bytes()
            target = dict(backend="youtube", id=record["id"], status="waiting", verificationBlocked=True)
            self.assertEqual(youtube_queue.clear_tasks(state, [target])["skipped"], 1)
            youtube_queue._write_hold(state, {"active": True})
            self.assertEqual(youtube_queue.clear_tasks(state, [dict(target, verificationBlocked=False)])["skipped"], 1)
            self.assertEqual((job / "task.json").read_bytes(), before)

    def test_terminal_snapshot_that_became_active_is_skipped(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_job(state, destination, IDS[0], "error")
            record["status"] = "active"
            youtube_queue.save(job, record)
            with patch.object(youtube_queue, "alive", return_value=True):
                result = youtube_queue.clear_tasks(state, [{"backend": "youtube", "id": record["id"], "status": "error"}])
            self.assertEqual((result["cleared"], result["skipped"]), (0, 1))
            self.assertTrue((job / "task.json").is_file())

    def test_terminal_snapshot_that_became_complete_is_skipped(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_job(state, destination, IDS[0], "error")
            record["status"] = "complete"
            record["path"] = str(destination / "finished.mp4")
            record["fileIdentity"] = [record["stageIdentity"][0], 1, 1, 1]
            youtube_queue.save(job, record)
            result = youtube_queue.clear_tasks(state, [{"backend": "youtube", "id": record["id"], "status": "error"}])
            self.assertEqual((result["cleared"], result["skipped"]), (0, 1))
            self.assertTrue((job / "task.json").is_file())

    def test_repeated_ids_are_skipped_and_empty_stage_is_cleaned(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_job(state, destination, IDS[0], "error")
            stage = Path(record["stage"])
            result = youtube_queue.clear_tasks(state, [
                {"backend": "youtube", "id": record["id"], "status": "error"},
                {"backend": "youtube", "id": record["id"], "status": "error"},
            ])
            self.assertEqual((result["cleared"], result["skipped"], result["failed"]), (1, 1, 0))
            self.assertFalse(stage.exists())

    def test_hold_is_preserved_until_every_task_record_is_gone(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            first_job, first = self.make_job(state, destination, IDS[0], "error")
            _, second = self.make_job(state, destination, IDS[1], "error")
            youtube_queue._write_hold(state, {"active": True, "code": youtube_queue.BOT_CODE})
            result = youtube_queue.clear_tasks(state, [{"backend": "youtube", "id": first["id"], "status": "error"}])
            self.assertEqual(result["cleared"], 1)
            self.assertTrue(youtube_queue.verification_hold(state))
            youtube_queue.clear_tasks(state, [{"backend": "youtube", "id": second["id"], "status": "error"}])
            self.assertIsNone(youtube_queue.verification_hold(state))

    def test_active_task_is_stopped_then_record_is_cleared_without_scheduler(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_job(state, destination, IDS[0], "active")
            stage = Path(record["stage"])
            partial = stage / "video.part"
            partial.write_bytes(b"keep")
            with patch.object(youtube_queue, "alive", side_effect=[True, False, False]), \
                    patch.object(youtube_queue, "_schedule_locked") as scheduler:
                result = youtube_queue.clear_tasks(state, [{"backend": "youtube", "id": record["id"], "status": "active"}])
            self.assertEqual(result["cleared"], 1)
            scheduler.assert_not_called()
            self.assertEqual(partial.read_bytes(), b"keep")

    def test_missing_external_directory_only_removes_the_control_record(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_job(state, destination, IDS[0], "error")
            stage = Path(record["stage"])
            stage.rmdir()
            destination.rmdir()
            result = youtube_queue.clear_tasks(state, [{"backend": "youtube", "id": record["id"], "status": "error"}])
            self.assertEqual(result["cleared"], 1)
            self.assertFalse(job.exists())

    def test_invalid_request_is_counted_and_does_not_clear_other_jobs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_job(state, destination, IDS[0], "error")
            result = youtube_queue.clear_tasks(state, [
                {"backend": "bt", "id": record["id"], "status": "error"},
                {"backend": "youtube", "id": "bad", "status": "error"},
            ])
            self.assertEqual(result["cleared"], 0)
            self.assertEqual(result["failed"], 2)
            self.assertTrue((job / "task.json").is_file())


if __name__ == "__main__":
    unittest.main()
