"""YouTube workers obey the shared GUI concurrency setting."""

import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_queue
import gui_bridge
import youtube_session


IDS = ["jNQXAC9IVRw", "dQw4w9WgXcQ", "9bZkp7q19f0", "M7lc1UVf-VE"]


class YouTubeSchedulerLimitTests(unittest.TestCase):
    def test_configure_dispatches_only_on_increase_without_sending_a_session(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            (state / "gui/youtube").mkdir(parents=True)
            youtube_session.enable(state)
            def configure(limit, connections=4):
                gui_bridge.handle(state, {"action": "configure", "max_concurrent": str(limit),
                                          "http_connections": str(connections)})
            with patch.object(youtube_queue, "schedule", return_value={}) as schedule:
                configure(1)
                configure(1, 8)
                configure(2)
                schedule.assert_called_once_with(state)
                # A saved session is unrelated to queue admission. Raising the
                # limit again dispatches the newly available slot even when no
                # WebKit grant has been attached to this process.
                configure(4)
                self.assertEqual(schedule.call_count, 2)

    def make_records(self, state, destination, statuses):
        records = []
        for index, (identifier, status) in enumerate(zip(IDS, statuses)):
            entry = youtube_queue._validated_entries([{"id": identifier, "title": identifier}])[0]
            job, record = youtube_queue._new_record(state, entry, destination, order=index)
            record["status"] = status
            youtube_queue.save(job, record)
            records.append((job, record))
        return records

    @staticmethod
    def set_limit(state, value):
        path = state / "gui/transfer-settings.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"max_concurrent": value, "http_connections": 4}))

    def test_one_setting_starts_one_waiting_job(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            self.set_limit(state, 1)
            self.make_records(state, destination, ["waiting", "waiting", "waiting"])
            started = []

            def launch(job, record):
                started.append(record["video_id"])
                record["status"] = "active"
                youtube_queue.save(job, record)

            with patch.object(youtube_queue, "launch", side_effect=launch), \
                    patch.object(youtube_queue, "alive", return_value=True):
                self.assertEqual(youtube_queue.schedule(state), {})
                self.assertEqual(started, [IDS[0]])
                self.assertEqual(sorted(row["status"] for row in youtube_queue.tasks(state)),
                                 ["active", "waiting", "waiting"])

    def test_increasing_limit_fills_one_new_slot_without_restarting_active_jobs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            self.set_limit(state, 1)
            records = self.make_records(state, destination, ["active", "waiting", "waiting"])
            started = []

            def launch(job, record):
                started.append(record["video_id"])
                record["status"] = "active"
                youtube_queue.save(job, record)

            with patch.object(youtube_queue, "launch", side_effect=launch), \
                    patch.object(youtube_queue, "alive", return_value=True):
                youtube_queue.schedule(state)
                self.assertEqual(started, [])
                self.set_limit(state, 2)
                youtube_queue.schedule(state)
            self.assertEqual(started, [IDS[1]])
            self.assertEqual(records[0][1]["status"], "active")

    def test_lowering_limit_does_not_stop_existing_jobs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            self.set_limit(state, 4)
            records = self.make_records(state, destination, ["active", "active", "waiting"])
            started = []

            with patch.object(youtube_queue, "launch", side_effect=lambda job, record: started.append(record["video_id"])), \
                    patch.object(youtube_queue, "alive", return_value=True):
                self.set_limit(state, 1)
                youtube_queue.schedule(state)
                self.assertEqual(started, [])
                self.assertEqual([youtube_queue.current(job)["status"] for job, _ in records[:2]],
                                 ["active", "active"])

    def test_invalid_or_missing_setting_uses_safe_default(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            self.assertEqual(youtube_queue.engine.transfer_settings(state)['max_concurrent'], 2)
            self.set_limit(state, 3)
            self.assertEqual(youtube_queue.engine.transfer_settings(state)['max_concurrent'], 2)
            self.set_limit(state, 8)
            self.assertEqual(youtube_queue.engine.transfer_settings(state)['max_concurrent'], 8)

    def test_worker_started_by_old_limit_returns_to_waiting_after_lowering(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            self.set_limit(state, 2)
            records = self.make_records(state, destination, ["active", "active", "active"])
            current_job, current_record = records[-1]
            self.set_limit(state, 1)
            with patch.object(youtube_queue, "alive", return_value=True):
                self.assertTrue(youtube_queue._defer_worker_if_over_limit(current_job, current_record, os.open(os.devnull, os.O_RDONLY)))
                self.assertEqual(youtube_queue.current(current_job)["status"], "waiting")
                self.assertEqual(youtube_queue.current(records[0][0])["status"], "active")


if __name__ == "__main__":
    unittest.main()
