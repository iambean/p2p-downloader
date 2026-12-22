"""Resuming after macOS assigns a different device number to the same volume."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import engine
import gui_bridge
import youtube_queue as queue


class RemountedDownloadTests(unittest.TestCase):
    def test_same_volume_new_device_keeps_stage_and_partial_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "videos"
            folder.mkdir()
            entry, = queue._validated_entries([{"id": "01234567890", "title": "Fixture"}])
            job, record = queue._new_record(root / "state", entry, folder)
            stage = Path(record["stage"])
            part = stage / "fixture.part"
            part.write_bytes(b"prior progress")
            record["stageIdentity"][0] += 1
            record.update(status="paused", completedBytes=part.stat().st_size)
            queue.save(job, record)
            with patch.object(engine, "download_volume_uuid", return_value="volume-a"), \
                 patch.object(queue, "_schedule_locked", return_value={}):
                self.assertEqual(queue.checked_stage(record), stage)
                queue.control(root/"state", {"action":"resume", "id":record["id"]})
                record["volumeUUID"] = "volume-a"
                self.assertEqual(queue.checked_stage(record, deleting=True), stage)
            saved = json.loads((job/"task.json").read_text())
            self.assertEqual(saved["completedBytes"], len(b"prior progress"))
            self.assertEqual(part.read_bytes(), b"prior progress")
            with patch.object(engine, "download_volume_uuid", return_value="other-volume"):
                with self.assertRaisesRegex(RuntimeError, "已更换"):
                    queue.checked_stage(record)
            record.pop("volumeUUID")
            with patch.object(engine, "download_volume_uuid", return_value="volume-a"):
                with self.assertRaises(RuntimeError):
                    queue.checked_stage(record, deleting=True)

    def test_completed_file_reveals_after_remount_but_not_after_replacement(self):
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "movie.mp4"
            file.write_bytes(b"completed")
            original = queue.identity(file)
            original[0] += 1
            with patch.object(engine, "download_volume_uuid", return_value="volume-a"):
                self.assertEqual(gui_bridge._reveal_location(file, completed=True, file_identity=original), str(file))
                self.assertEqual(gui_bridge._reveal_location(file, completed=True, file_identity=original, volume_uuid="volume-a"), str(file))
                file.rename(file.with_suffix(".old"))
                file.write_bytes(b"completed")
                with self.assertRaisesRegex(RuntimeError, "已被移动或替换"):
                    gui_bridge._reveal_location(file, completed=True, file_identity=original)
