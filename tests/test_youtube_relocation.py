"""Batch relocation tests for YouTube jobs whose saved directory disappeared.

These tests use only isolated task records. They never mount or write to a
user's real download volume and never invoke yt-dlp over the network.
"""

import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_queue
import gui_bridge
import frame_archive


IDS = ["jNQXAC9IVRw", "dQw4w9WgXcQ", "9bZkp7q19f0", "M7lc1UVf-VE"]


def make_record(state, directory, identifier, *, batch, status="waiting", order=0,
                completed=0, size=0):
    entry = youtube_queue._validated_entries([{"id": identifier, "title": "Fixture " + identifier}])[0]
    job, record = youtube_queue._new_record(state, entry, directory, order=order, batch_id=batch)
    record.update(status=status, completedBytes=completed, size=size,
                  progress=(100 * completed / size if size else 0), path=str(directory))
    youtube_queue.save(job, record)
    return job, record


def saved_records(state):
    result = {}
    for path in (state / "gui/youtube").glob("*/task.json"):
        result[path.parent.name] = json.loads(path.read_text())
    return result


from tests.frame_fixture import isolate_frame as setUpModule

class YouTubeRelocationTests(unittest.TestCase):
    def setUp(self):
        self.worker_stub = patch.object(youtube_queue, "launch")
        self.worker_stub.start()
        self.addCleanup(self.worker_stub.stop)

    def make_playlist(self, root):
        state = root / "state"
        old = root / "old-playlist"
        old.mkdir()
        jobs = []
        for order, status in enumerate(("complete", "paused", "waiting", "error")):
            job, record = make_record(state, old, IDS[order], batch="playlist-1",
                                      status=status, order=order,
                                      completed=100 if status == "complete" else 42,
                                      size=100)
            jobs.append((job, record))
        unrelated, other = make_record(state, old, "abcdefghijk", batch="playlist-2",
                                       status="paused", order=20, completed=9, size=100)
        jobs.append((unrelated, other))
        old.rename(root / "old-playlist-moved")
        return state, old, root / "old-playlist-moved", jobs

    def preview(self, state, identifier):
        return youtube_queue.preview_relocation(state, identifier)

    def relocate(self, state, identifier, destination, targets):
        return youtube_queue.relocate(state, identifier, targets, str(destination.resolve()))

    def test_preview_is_scoped_to_playlist_and_excludes_completed_and_unrelated(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, original, moved, jobs = self.make_playlist(Path(temporary))
            plan = self.preview(state, jobs[1][1]["id"])
            self.assertEqual(plan["scope"], "playlist")
            self.assertEqual(Path(plan["originalDirectory"]), original.resolve())
            self.assertEqual(plan["taskIDs"], [jobs[1][1]["id"], jobs[2][1]["id"], jobs[3][1]["id"]])
            self.assertEqual(plan["partialCount"], 3)
            self.assertNotIn(jobs[0][1]["id"], plan["taskIDs"])
            self.assertNotIn(jobs[4][1]["id"], plan["taskIDs"])

    def test_cancelled_relocation_does_not_touch_records_or_create_destination(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, original, moved, jobs = self.make_playlist(root)
            before = saved_records(state)
            destination = root / "new-playlist"
            plan = self.preview(state, jobs[1][1]["id"])
            self.assertEqual(len(plan["taskIDs"]), 3)
            self.assertFalse(destination.exists())
            self.assertEqual(saved_records(state), before)

    def test_relocation_resets_unavailable_partial_progress_and_keeps_completed(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, original, moved, jobs = self.make_playlist(root)
            destination = root / "new-playlist"
            destination.mkdir()
            plan = self.preview(state, jobs[1][1]["id"])
            result = self.relocate(state, jobs[1][1]["id"], destination, plan["taskIDs"])
            self.assertEqual(result["failed"], 0, result)
            rows = saved_records(state)
            complete = rows[jobs[0][0].name]
            self.assertEqual(complete["status"], "complete")
            self.assertEqual(Path(complete["directory"]), original.resolve())
            for job, old_record in jobs[1:4]:
                current = rows[job.name]
                self.assertEqual(Path(current["directory"]), destination.resolve())
                self.assertIn(current["status"], ("waiting", "active"))
                self.assertEqual(current["completedBytes"], 0)
                self.assertEqual(current["progress"], 0)
                self.assertTrue(Path(current["stage"]).is_dir())
            self.assertEqual(Path(rows[jobs[4][0].name]["directory"]), original.resolve())

    def test_relocation_preserves_job_ids_and_is_safe_to_repeat(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, original, moved, jobs = self.make_playlist(root)
            destination = root / "new-playlist"
            destination.mkdir()
            plan = self.preview(state, jobs[1][1]["id"])
            first = self.relocate(state, jobs[1][1]["id"], destination, plan["taskIDs"])
            self.assertEqual(first["failed"], 0, first)
            job_ids = set(saved_records(state))
            with self.assertRaises((RuntimeError, ValueError)):
                self.relocate(state, jobs[1][1]["id"], destination, plan["taskIDs"])
            self.assertEqual(set(saved_records(state)), job_ids)
            self.assertEqual(len(saved_records(state)), 5)

    def test_invalid_destination_fails_before_mutating_any_record(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, original, moved, jobs = self.make_playlist(root)
            destination_file = root / "destination-file"
            destination_file.write_bytes(b"keep")
            before = saved_records(state)
            plan = self.preview(state, jobs[1][1]["id"])
            with self.assertRaises((OSError, RuntimeError, ValueError)):
                self.relocate(state, jobs[1][1]["id"], destination_file, plan["taskIDs"])
            self.assertEqual(saved_records(state), before)
            self.assertEqual(destination_file.read_bytes(), b"keep")

    def test_relocation_dispatch_respects_one_file_concurrency(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, original, moved, jobs = self.make_playlist(root)
            destination = root / "new-playlist"
            destination.mkdir()
            (state / "gui").mkdir(parents=True, exist_ok=True)
            (state / "gui/transfer-settings.json").write_text(json.dumps({"max_concurrent": 1}))
            launched = []

            def launch(job, record):
                launched.append(record["id"])
                record["status"] = "active"
                youtube_queue.save(job, record)

            plan = self.preview(state, jobs[1][1]["id"])
            with patch.object(youtube_queue, "launch", side_effect=launch):
                result = self.relocate(state, jobs[1][1]["id"], destination, plan["taskIDs"])
            self.assertEqual(result["failed"], 0, result)
            self.assertLessEqual(len(launched), 1)
            self.assertEqual(sum(1 for r in saved_records(state).values() if r["status"] == "active"), 1)

    def test_relocated_remaining_playlist_finishes_with_local_downloader(self):
        fake_program = r'''#!/usr/bin/env python3
import json
from pathlib import Path
import sys
from urllib.parse import parse_qs, urlsplit

identifier = parse_qs(urlsplit(sys.argv[-1]).query).get("v", ["fixture-id"])[0]
template = sys.argv[sys.argv.index("--output") + 1].replace("%%", "%")
target = Path(template.replace("%(title).150B", "Fixture " + identifier)
                    .replace("%(id)s", identifier).replace("%(ext)s", "mp4"))
target.parent.mkdir(parents=True, exist_ok=True)
print("MORA_PROGRESS\t0\t12\t12\tNA\t0.0%\tNA", flush=True)
target.write_bytes((identifier + " fixture").encode())
print("MORA_OUTPUT\t" + json.dumps(str(target)) + "\t" + identifier + "\tFixture\tmp4", flush=True)
print("MORA_PROGRESS\t12\t12\t12\tNA\t100.0%\tNA", flush=True)
'''
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, original, moved, jobs = self.make_playlist(root)
            destination = root / "new-playlist"
            destination.mkdir()
            fake = root / "yt-dlp"
            fake.write_text(fake_program)
            fake.chmod(0o700)
            (state / "gui").mkdir(parents=True, exist_ok=True)
            (state / "gui/transfer-settings.json").write_text(json.dumps({"max_concurrent": 1}))
            plan = self.preview(state, jobs[1][1]["id"])
            self.worker_stub.stop()
            with patch.dict(os.environ, {"P2P_YTDLP_BIN": str(fake)}, clear=False):
                result = self.relocate(state, jobs[1][1]["id"], destination, plan["taskIDs"])
                self.assertEqual(result["failed"], 0, result)
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    rows = saved_records(state)
                    # The download slot is released before Frame persists the handoff.
                    # Only the three relocated tasks have new archive entries.
                    if sum(row["status"] == "complete" for row in rows.values()) == 4:
                        ledger = frame_archive.ledger_snapshot(state)
                        if all((frame_archive.result_for_task(rows[job.name], state, ledger=ledger) or {}).get("ok")
                               for job, _ in jobs[1:4]):
                            break
                    time.sleep(0.05)
                else:
                    self.fail("Relocated downloads or Frame registrations did not complete")
                self.assertEqual(sum(row["status"] == "complete" for row in rows.values()), 4)
            self.assertEqual(len(list(destination.glob("*.mp4"))), 3)
            self.assertEqual(Path(rows[jobs[0][0].name]["directory"]), original.resolve())
            self.assertEqual(Path(rows[jobs[4][0].name]["directory"]), original.resolve())

    def test_conflicts_and_stale_confirmations_leave_both_folders_alone(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            state, old, _, jobs = self.make_playlist(root)
            selected = jobs[1][1]["id"]
            plan = self.preview(state, selected)
            new = root / "new"
            new.mkdir()
            make_record(state, new, IDS[2], batch="other")
            before = saved_records(state)
            with self.assertRaisesRegex(RuntimeError, "相同视频"):
                self.relocate(state, selected, new, plan["taskIDs"])
            with self.assertRaisesRegex(RuntimeError, "已变化"):
                youtube_queue.relocate(state, selected, plan["taskIDs"], str(new),
                                       original_directory=str(old), partial_count=0)
            with self.assertRaisesRegex(RuntimeError, "已变化"):
                self.relocate(state, selected, new, plan["taskIDs"][:-1])
            self.assertEqual(before, saved_records(state))

    def test_same_folder_under_new_name_reuses_proven_stages_and_deduplicates(self):
        with tempfile.TemporaryDirectory() as temp:
            state, old, renamed, jobs = self.make_playlist(Path(temp))
            job, selected = jobs[1]
            stage = renamed / Path(selected["stage"]).name
            partial = stage / "movie.part"
            partial.write_bytes(b"remaining data")
            plan = self.preview(state, selected["id"])
            self.relocate(state, selected["id"], renamed, plan["taskIDs"])
            moved = json.loads((job / "task.json").read_text())
            self.assertEqual(moved["completedBytes"], selected["completedBytes"])
            self.assertEqual(Path(moved["stage"]), stage.resolve())
            self.assertEqual(partial.read_bytes(), b"remaining data")
            entry = {"id":selected["video_id"], "title":"same"}
            with patch.object(youtube_queue.youtube_download, "find_executable", return_value="/fake"):
                self.assertEqual(youtube_queue.add_confirmed(state,[entry],renamed)["duplicates"],1)
                old.mkdir()
                self.assertEqual(youtube_queue.add_confirmed(state,[entry],old)["queued"],1)
            tasks = [r for r in saved_records(state).values() if r["video_id"] == selected["video_id"]]
            self.assertEqual({Path(r["directory"]) for r in tasks}, {renamed.resolve(),old.resolve()})
            self.assertEqual(len(tasks),2)

    def test_interrupted_metadata_transaction_recovers_before_next_dispatch(self):
        with tempfile.TemporaryDirectory() as temp:
            state, _, _, jobs = self.make_playlist(Path(temp))
            new = Path(temp) / "new"
            new.mkdir()
            before = saved_records(state)
            plan = self.preview(state, jobs[1][1]["id"])
            write = youtube_queue.save
            def interrupt(job, record):
                write(job, record)
                raise KeyboardInterrupt()
            with patch.object(youtube_queue, "save", side_effect=interrupt), self.assertRaises(KeyboardInterrupt):
                self.relocate(state, plan["id"], new, plan["taskIDs"])
            self.assertTrue((state / "gui/youtube/relocation-pending.json").exists())
            youtube_queue.schedule(state)
            self.assertEqual(before,saved_records(state))
            self.assertEqual(list(new.iterdir()),[])

    def test_confirm_pauses_only_an_active_member_before_relocation(self):
        with tempfile.TemporaryDirectory() as tmp:
            state, _, _, jobs = self.make_playlist(Path(tmp))
            job, record = jobs[1]
            record.update(status="active")
            youtube_queue.save(job, record)
            destination = Path(tmp) / "new"
            destination.mkdir()
            active = {job}
            def stop(selected):
                self.assertTrue((selected / "pause").exists())
                r = json.loads((selected / "task.json").read_text())
                r["status"] = "paused"
                youtube_queue.save(selected, r)
                active.remove(selected)
            with patch.object(youtube_queue,"alive",side_effect=lambda j:j in active), \
                 patch.object(youtube_queue,"pause",side_effect=stop) as pause:
                plan = self.preview(state, record["id"])
                self.assertEqual(plan["activeCount"], 1)
                pause.assert_not_called()
                result = self.relocate(state, plan["id"], destination, plan["taskIDs"])
                pause.assert_called_once_with(job)
                self.assertEqual(result["queued"], 3)
            self.assertEqual(json.loads((jobs[-1][0] / "task.json").read_text())["status"], "paused")

    def test_bridge_relocation_action_uses_the_frozen_plan(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, original, moved, jobs = self.make_playlist(root)
            destination = root / "new-playlist"
            destination.mkdir()
            plan = self.preview(state, jobs[1][1]["id"])
            reply = gui_bridge.handle(state, {
                "action": "relocateYouTube",
                "id": jobs[1][1]["id"],
                "taskIDs": plan["taskIDs"],
                "originalDirectory": plan["originalDirectory"],
                "partialCount": plan["partialCount"],
                "output": str(destination),
            })
            self.assertEqual(reply["failed"], 0, reply)
            self.assertEqual(reply["acceptedDirectory"], str(destination.resolve()))
            self.assertEqual(len(saved_records(state)), 5)

    def test_legacy_row_without_playlist_batch_id_is_limited_to_one_task(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, original, moved, jobs = self.make_playlist(root)
            task_path = jobs[1][0] / "task.json"
            record = json.loads(task_path.read_text())
            record.pop("batchID", None)
            task_path.write_text(json.dumps(record))
            plan = self.preview(state, record["id"])
            self.assertEqual(plan["scope"], "single")
            self.assertEqual(plan["taskIDs"], [record["id"]])
            self.assertNotIn(jobs[2][1]["id"], plan["taskIDs"])


if __name__ == "__main__":
    unittest.main()
