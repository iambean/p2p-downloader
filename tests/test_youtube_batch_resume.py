"""Batch resume behavior for the visible paused YouTube state."""

import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_download
import youtube_queue


IDS = ["jNQXAC9IVRw", "dQw4w9WgXcQ", "9bZkp7q19f0", "M7lc1UVf-VE", "abcdefghijk"]


class YouTubeBatchResumeTests(unittest.TestCase):
    def make_job(self, state, folder, index, status="paused", order=None):
        entry, = youtube_queue._validated_entries([{"id": IDS[index], "title": f"Fixture {index}"}])
        job, record = youtube_queue._new_record(state, entry, folder,
                                                order=index if order is None else order,
                                                batch_id="batch")
        record.update(status=status, progress=37.5, completedBytes=375, size=1000,
                      path=str(folder), detail="上次下载中断" if status == "error" else "")
        youtube_queue.save(job, record)
        return job, record

    def test_resumes_selected_rows_once_and_preserves_partial_progress(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, folder = root / "state", root / "videos"
            folder.mkdir()
            paused_job, paused = self.make_job(state, folder, 0, "paused", order=10)
            error_job, error = self.make_job(state, folder, 1, "error", order=11)
            _, waiting = self.make_job(state, folder, 2, "waiting", order=1)
            _, complete = self.make_job(state, folder, 3, "complete", order=2)
            with patch.object(youtube_queue, "launch") as launch:
                result = youtube_queue.enqueue_paused(state, [error["id"], paused["id"], error["id"], waiting["id"], complete["id"]])
            self.assertEqual((result["queued"], result["failed"]), (2, 0), result)
            self.assertEqual(launch.call_count, 2)
            for job, old in ((paused_job, paused), (error_job, error)):
                saved = json.loads((job / "task.json").read_text())
                self.assertIn(saved["status"], ("waiting", "active"))
                self.assertEqual(saved["completedBytes"], old["completedBytes"])
                self.assertEqual(saved["size"], old["size"])
                self.assertEqual(saved["progress"], old["progress"])
            queued_orders = [json.loads((job / "task.json").read_text())["order"] for job in (paused_job, error_job)]
            self.assertGreater(min(queued_orders), waiting["order"])
            self.assertEqual(json.loads((state / "gui/youtube" / complete["id"] / "task.json").read_text())["status"], "complete")

    def test_missing_stage_or_verification_error_is_untouched(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, folder = root / "state", root / "videos"
            folder.mkdir()
            missing_job, missing = self.make_job(state, folder, 0, "paused")
            Path(missing["stage"]).rmdir()
            auth_job, auth = self.make_job(state, folder, 1, "error")
            auth["diagnostic"] = youtube_download.YouTubeError("需要验证", code="youtube_bot_verification", stage="download").diagnostic
            youtube_queue.save(auth_job, auth)
            before = {(path / "task.json").as_posix(): (path / "task.json").read_bytes() for path in (missing_job, auth_job)}
            result = youtube_queue.enqueue_paused(state, [missing["id"], auth["id"]])
            self.assertEqual(result["queued"], 0)
            self.assertGreaterEqual(result["failed"], 1)
            self.assertTrue(result["errors"])
            self.assertEqual(before, {(path / "task.json").as_posix(): (path / "task.json").read_bytes() for path in (missing_job, auth_job)})

    def test_partial_write_failure_keeps_saved_admissions_and_retry_is_idempotent(self):
        with tempfile.TemporaryDirectory() as temp:
            state, folder = Path(temp) / "state", Path(temp) / "videos"
            folder.mkdir()
            first, one = self.make_job(state, folder, 0, "error")
            second, two = self.make_job(state, folder, 1, "paused")
            originals = (second / "task.json").read_bytes()
            ids = [one["id"], two["id"]]
            save = youtube_queue.save
            def fail_second(job, record):
                if job == second:
                    raise OSError("fixture write failed")
                save(job, record)
            with patch.object(youtube_queue, "save", side_effect=fail_second), \
                    patch.object(youtube_queue, "_schedule_locked", return_value={}) as dispatch:
                result = youtube_queue.enqueue_paused(state, ids)
            dispatch.assert_called_once()
            self.assertEqual((result["queued"], result["failed"]), (1, 1))
            self.assertEqual((second / "task.json").read_bytes(), originals)
            self.assertEqual(json.loads((first / "task.json").read_text())["status"], "waiting")
            with patch.object(youtube_queue, "_schedule_locked", return_value={}):
                again = youtube_queue.enqueue_paused(state, ids)
            self.assertEqual((again["queued"], again["skipped"]), (1, 1))

    def test_missing_folder_offers_explicit_relocation_without_mutating_batch(self):
        with tempfile.TemporaryDirectory() as temp:
            state, folder = Path(temp) / "state", Path(temp) / "original"
            folder.mkdir()
            jobs = [self.make_job(state, folder, i, "error") for i in range(2)]
            before = [(job / "task.json").read_bytes() for job, _ in jobs]
            folder.rename(Path(temp) / "renamed")
            ids = [r["id"] for _, r in jobs]
            with patch.object(youtube_queue, "_schedule_locked") as dispatch:
                result = youtube_queue.enqueue_paused(state, ids)
            dispatch.assert_not_called()
            self.assertEqual((result["queued"],result["failed"]), (0, 2))
            self.assertEqual(result["relocation"]["taskIDs"], ids)
            self.assertFalse(folder.exists())
            self.assertEqual([(job / "task.json").read_bytes() for job, _ in jobs], before)

    def test_waiting_active_and_complete_rows_are_skipped(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, folder = root / "state", root / "videos"
            folder.mkdir()
            _, waiting = self.make_job(state, folder, 0, "waiting")
            _, complete = self.make_job(state, folder, 1, "complete")
            active_job, active = self.make_job(state, folder, 2, "active")
            with (active_job / "worker.lock").open("a+b") as worker:
                import fcntl
                fcntl.flock(worker, fcntl.LOCK_EX)
                with patch.object(youtube_queue, "launch") as launch:
                    result = youtube_queue.enqueue_paused(state, [waiting["id"], complete["id"], active["id"]])
                self.assertEqual(result["queued"], 0)
                self.assertEqual(result["skipped"], 3)
                launch.assert_not_called()


if __name__ == "__main__":
    unittest.main()
