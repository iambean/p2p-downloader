"""A disconnected destination is visible and never scheduled as a phantom path."""

import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_queue


VIDEO = "jNQXAC9IVRw"


def record(state, directory, status="waiting"):
    entry = youtube_queue._validated_entries([{"id": VIDEO, "title": "fixture"}])[0]
    job, value = youtube_queue._new_record(state, entry, directory)
    value["status"] = status
    youtube_queue.save(job, value)
    return job, value


class YouTubeQueueReconciliationTests(unittest.TestCase):
    def test_completed_and_interrupted_history_on_disconnected_drive_without_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "state"
            destination = root / "videos"
            destination.mkdir()
            jobs = []
            for index in range(46):
                entry = youtube_queue._validated_entries([{
                    "id": f"{index + 1:011d}", "title": f"fixture-{index + 1}"
                }])[0]
                job, value = youtube_queue._new_record(state, entry, destination, order=index)
                value["status"] = "waiting" if index < 42 else "complete"
                if index == 42:
                    value["status"] = "active"
                    value["completedBytes"] = 42
                    value["size"] = 100
                if value["status"] == "complete":
                    output = destination / f"finished-{index}.mp4"
                    output.write_bytes(b"finished")
                    value["path"] = str(output)
                    value["fileIdentity"] = youtube_queue.identity(output)
                youtube_queue.save(job, value)
                jobs.append((job, value))

            # The mounted-volume helper is patched at its owning boundary. A
            # snapshot must classify the records without persisting changes.
            with patch.object(youtube_queue.engine, "volume_offline", return_value=True), \
                 patch.object(youtube_queue, "alive", return_value=False):
                offline_rows = youtube_queue.tasks(state)
            self.assertEqual({r["status"]: sum(x["status"] == r["status"] for x in offline_rows)
                              for r in offline_rows},
                             {"waiting": 42, "error": 1, "complete": 3})
            self.assertEqual(sum(row.get("volumeOffline", False) for row in offline_rows), 46)
            self.assertTrue(all(row["canStartWaiting"] for row in offline_rows if row["status"] == "waiting"))
            self.assertEqual(json.loads((jobs[0][0] / "task.json").read_text())["status"], "waiting")
            self.assertEqual(json.loads((jobs[42][0] / "task.json").read_text())["status"], "active")

            # Reconnecting does not silently revive an interrupted process or
            # reset its progress. Waiting records become schedulable again,
            # complete files revalidate, and the stale active record remains a
            # retryable interruption with its byte counters intact.
            with patch.object(youtube_queue.engine, "volume_offline", return_value=False), \
                 patch.object(youtube_queue, "alive", return_value=False):
                online_rows = youtube_queue.tasks(state)
            self.assertEqual(sum(row["status"] == "waiting" for row in online_rows), 42)
            self.assertEqual(sum(row["status"] == "complete" for row in online_rows), 3)
            interrupted = next(row for row in online_rows if row["id"] == jobs[42][1]["id"])
            self.assertEqual(interrupted["status"], "error")
            self.assertEqual(interrupted["completedBytes"], 42)
            self.assertEqual(json.loads((jobs[42][0] / "task.json").read_text())["status"], "active")

    def test_explicit_resume_preserves_partial_progress_and_reports_dispatch_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            destination = Path(tmp)
            state = destination / "state"
            job, value = record(state, destination, "paused")
            value.update(size=100, completedBytes=42, progress=42)
            youtube_queue.save(job, value)
            command = {"action": "resume", "id": value["id"]}
            with patch.object(youtube_queue, "launch", side_effect=RuntimeError("fixture worker failed")):
                response = youtube_queue.control(state, command)
            self.assertIn("fixture worker failed", response["errors"][0])
            row, = youtube_queue.tasks(state)
            self.assertEqual((row["status"], row["completedBytes"], row["progress"]), ("error", 42, 42))

    def test_changed_staging_directory_exposes_actionable_status_and_record_only_removal(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            state = directory / "state"
            job, value = record(state, directory)
            original = Path(value["stage"])
            original.rename(directory / "original")
            original.mkdir()
            unrelated = original / "unrelated"
            unrelated.write_bytes(b"keep")
            row, = youtube_queue.tasks(state)
            self.assertEqual(row["status"], "waiting")
            self.assertEqual(row["attentionCode"], "download_stage_unavailable")
            self.assertTrue(row["canStartWaiting"])
            with self.assertRaisesRegex(RuntimeError, r"续传数据位置已更换"):
                youtube_queue.control(state, {"action": "resume", "id": value["id"]})
            saved = json.loads((job / "task.json").read_text())
            self.assertEqual(saved["status"], "waiting")
            youtube_queue.control(state, {"action": "remove", "id": value["id"], "delete_files": "false"})
            self.assertFalse((job / "task.json").exists())
            self.assertEqual(unrelated.read_bytes(), b"keep")

    def test_waiting_task_on_unmounted_volume_stays_waiting_and_exposes_reason(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            destination = Path("/Volumes/OfflineFixture/YouTube")
            job, value = record(state, Path(tmp))
            value["directory"] = str(destination)
            value["stage"] = str(destination / Path(value["stage"]).name)
            youtube_queue.save(job, value)

            with patch("youtube_queue.os.path.ismount", return_value=False):
                row = youtube_queue.tasks(state)[0]
                self.assertEqual(row["status"], "waiting")
                self.assertTrue(row["volumeOffline"])
                self.assertEqual(row["attentionCode"], "download_volume_missing")
                self.assertTrue(row["canStartWaiting"])
                self.assertEqual(row["detail"], "")

    def test_scheduler_skips_mounted_missing_directory_without_mutating_waiting_row(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "state"
            destination = root / "videos"
            destination.mkdir()
            job, value = record(state, destination)
            destination.rename(root / "renamed-videos")
            with patch.object(youtube_queue, "launch") as launch:
                self.assertEqual(youtube_queue.schedule(state), {})
                launch.assert_not_called()
            row, = youtube_queue.tasks(state)
            self.assertEqual(row["status"], "waiting")
            self.assertTrue(row["canStartWaiting"])
            self.assertEqual(row["detail"], "")
            with self.assertRaisesRegex(RuntimeError, str(destination)):
                youtube_queue.control(state, {"action": "resume", "id": row["id"]})
            self.assertEqual(json.loads((job / "task.json").read_text())["status"], "waiting")

    def test_resume_unmounted_directory_reports_original_path_without_resetting_progress(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "state"
            destination = root / "videos"
            destination.mkdir()
            job, value = record(state, destination, "paused")
            value.update(progress=44.5, completedBytes=219, size=492)
            youtube_queue.save(job, value)
            destination.rename(root / "renamed-videos")
            with self.assertRaisesRegex(RuntimeError, str(destination)):
                youtube_queue.control(state, {"action": "resume", "id": value["id"]})
            saved = json.loads((job / "task.json").read_text())
            self.assertEqual(saved["status"], "paused")
            self.assertEqual(saved["completedBytes"], 219)

    def test_bridge_reports_missing_directory_before_attaching_an_empty_session(self):
        import subprocess
        import youtube_session

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, value = record(state, destination, "paused")
            youtube_session.enable(state)
            saved = (job / "task.json").read_bytes()
            destination.rename(root / "renamed")
            request = {"action": "resume", "backend": "youtube", "id": value["id"], "_youtubeCookies": []}
            bridge = Path(youtube_queue.__file__).with_name("gui_bridge.py")
            response = subprocess.run([sys.executable, str(bridge), "--state-dir", str(state)],
                                      input=json.dumps(request), capture_output=True, text=True, timeout=10)
            self.assertNotEqual(response.returncode, 0)
            self.assertIn(str(destination), json.loads(response.stdout)["error"])
            self.assertEqual((job / "task.json").read_bytes(), saved)
            self.assertFalse(destination.exists())

    def test_scheduler_skips_unmounted_waiting_tasks_without_turning_them_into_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            destination = Path("/Volumes/OfflineFixture/YouTube")
            job, value = record(state, Path(tmp))
            value["directory"] = str(destination)
            value["stage"] = str(destination / Path(value["stage"]).name)
            youtube_queue.save(job, value)

            mount_patch = patch("youtube_queue.os.path.ismount", return_value=False)
            launch_patch = patch.object(youtube_queue, "launch")
            with mount_patch, launch_patch as launch:
                self.assertEqual(youtube_queue.schedule(state), {})
                launch.assert_not_called()
            self.assertEqual(json.loads((job / "task.json").read_text())["status"], "waiting")

    def test_missing_file_on_mounted_destination_is_attention_with_different_reason(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            destination = Path(tmp) / "videos"
            destination.mkdir()
            job, value = record(state, destination, "complete")
            value["path"] = str(destination / "missing.mp4")
            value["fileIdentity"] = [destination.stat().st_dev, 1, 1, 1]
            youtube_queue.save(job, value)
            row = youtube_queue.tasks(state)[0]
            self.assertEqual(row["status"], "complete")
            self.assertFalse(row["volumeOffline"])
            self.assertNotIn("attentionCode", row)


if __name__ == "__main__":
    unittest.main()
