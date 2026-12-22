"""Durable queue behaviour for confirmed YouTube playlist entries."""

import json
import os
from pathlib import Path
import stat
import tempfile
import time
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_queue


IDS = ["jNQXAC9IVRw", "dQw4w9WgXcQ", "9bZkp7q19f0", "M7lc1UVf-VE"]


FAKE_YTDLP = r'''#!/usr/bin/env python3
import os
from pathlib import Path
import sys
import time
from urllib.parse import parse_qs, urlsplit

source = sys.argv[-1]
identifier = parse_qs(urlsplit(source).query).get("v", [""])[0]
title = "Fixture " + identifier
template = sys.argv[sys.argv.index("--output") + 1].replace("%%", "%")
target = Path(template.replace("%(title).150B", title)
                    .replace("%(id)s", identifier).replace("%(ext)s", "mp4"))
target.parent.mkdir(parents=True, exist_ok=True)
print("MORA_TITLE\t" + identifier + "\t\"" + title + "\"", flush=True)
print("MORA_PROGRESS\t0\t12\t12\tNA\t0.0%\tNA", flush=True)
time.sleep(float(os.environ.get("FAKE_YTDLP_SLEEP", "0.1")))
target.write_bytes((identifier + " fixture").encode())
print("MORA_OUTPUT\t" + __import__("json").dumps(str(target)) + "\t" + identifier + "\t\"" + title + "\"\tmp4", flush=True)
print("MORA_PROGRESS\t12\t12\t12\tNA\t100.0%\tNA", flush=True)
'''


from tests.frame_fixture import isolate_frame as setUpModule

class YouTubePlaylistQueueTests(unittest.TestCase):
    def fake_backend(self, root, sleep="0.1"):
        executable = root / "yt-dlp"
        executable.write_text(FAKE_YTDLP)
        executable.chmod(executable.stat().st_mode | stat.S_IXUSR)
        return patch.dict(os.environ, {"P2P_YTDLP_BIN": str(executable),
                                       "FAKE_YTDLP_SLEEP": sleep}, clear=False)

    @staticmethod
    def entries(ids=IDS):
        return [{"id": identifier, "title": "Entry " + identifier}
                for identifier in ids]

    @staticmethod
    def wait_for(predicate, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            result = predicate()
            if result:
                return result
            time.sleep(0.05)
        return predicate()

    def test_invalid_entry_is_rejected_before_any_job_or_directory(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp)):
            root = Path(tmp)
            state, destination = root / "state", root / "playlist"
            invalid = [{"id": IDS[0]}, {"id": "not-a-video-id"}]
            with self.assertRaises(ValueError):
                youtube_queue.add_confirmed(state, invalid, destination)
            self.assertFalse(state.exists())
            self.assertFalse(destination.exists())

    def test_confirmation_deduplicates_input_and_existing_jobs(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp), sleep="1"):
            root = Path(tmp)
            state, destination = root / "state", root / "playlist"
            first = youtube_queue.add_confirmed(state, self.entries(IDS[:2] + [IDS[0]]), destination)
            self.assertEqual((first["queued"], first["duplicates"]), (2, 1))
            second = youtube_queue.add_confirmed(state, self.entries(IDS[:2]), destination)
            self.assertEqual((second["queued"], second["duplicates"]), (0, 2))

    def test_playlist_workers_are_bounded_and_drain_waiting_entries(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp), sleep="0.8"):
            root = Path(tmp)
            state, destination = root / "state", root / "playlist"
            result = youtube_queue.add_confirmed(state, self.entries(), destination)
            self.assertEqual(result["queued"], 4)

            def snapshot():
                return youtube_queue.tasks(state)

            active = self.wait_for(lambda: [task for task in snapshot()
                                            if task["status"] == "active"])
            self.assertLessEqual(len(active), youtube_queue.engine.transfer_settings(state)['max_concurrent'])
            self.assertGreaterEqual(sum(task["status"] == "waiting" for task in snapshot()), 2)
            completed = self.wait_for(lambda: len([task for task in snapshot()
                                                  if task["status"] == "complete"]) == 4,
                                      timeout=12)
            self.assertTrue(completed)
            self.assertEqual(len(list(destination.glob("*.mp4"))), 4)

    def test_dispatcher_keeps_confirmation_order(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp)):
            root = Path(tmp)
            state, destination = root / "state", root / "playlist"
            destination.mkdir()
            records = []
            for index, entry in enumerate(youtube_queue._validated_entries(self.entries())):
                job, record = youtube_queue._new_record(state, entry, destination, index)
                youtube_queue.save(job, record)
                records.append((job, record))
            started = []

            def fake_launch(job, record):
                started.append(record["video_id"])
                record["status"] = "active"
                youtube_queue.save(job, record)

            with patch.object(youtube_queue, "launch", side_effect=fake_launch):
                youtube_queue.schedule(state)
            self.assertEqual(started, IDS[:youtube_queue.engine.transfer_settings(state)['max_concurrent']])

    def test_partial_creation_failure_keeps_successful_jobs_and_reports_it(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp)):
            root = Path(tmp)
            state, destination = root / "state", root / "playlist"
            real_new_record = youtube_queue._new_record

            def fail_first(state_value, entry, directory, order=None, **options):
                if entry["id"] == IDS[0]:
                    raise OSError("fixture disk full")
                return real_new_record(state_value, entry, directory, order, **options)

            with patch.object(youtube_queue, "_new_record", side_effect=fail_first):
                result = youtube_queue.add_confirmed(state, self.entries(IDS[:2]), destination)
            self.assertEqual(result["queued"], 1)
            self.assertEqual(result["failed"], 1)
            self.assertIn(IDS[0], result["errors"][0])
            self.assertEqual(result["failedEntryIDs"], [IDS[0]])
            self.assertEqual(len(youtube_queue.tasks(state)), 1)

    def test_waiting_task_can_be_recovered_after_a_crash(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp), sleep="0.5"):
            root = Path(tmp)
            state, destination = root / "state", root / "playlist"
            destination.mkdir()
            entry = youtube_queue._validated_entries(self.entries(IDS[:1]))[0]
            job, record = youtube_queue._new_record(state, entry, destination, 0)
            youtube_queue.save(job, record)
            self.assertEqual(youtube_queue.tasks(state)[0]["status"], "waiting")
            response = youtube_queue.control(state, {"action": "resume", "id": record["id"]})
            self.assertIn("恢复", response["message"])
            self.assertEqual(self.wait_for(lambda: youtube_queue.tasks(state)[0]["status"] == "complete"), True)


if __name__ == "__main__":
    unittest.main()
