"""Closed-loop Google account switching tests, fully offline."""

import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_download
import youtube_queue
import youtube_session


COOKIES = [
    {"domain": ".youtube.com", "path": "/", "name": "SID", "value": "candidate",
     "secure": True, "expires": 0, "httpOnly": True},
]
PROFILE_ID = "00000000-0000-0000-0000-000000000001"


from tests.frame_fixture import isolate_frame as setUpModule

class AccountSwitchTests(unittest.TestCase):
    def make_job(self, root, status="error"):
        state, directory = root / "state", root / "videos"
        directory.mkdir()
        entry, = youtube_queue._validated_entries([{"id": "jNQXAC9IVRw", "title": "Fixture"}])
        job, record = youtube_queue._new_record(state, entry, directory, batch_id="batch")
        record.update(status=status, progress=42, completedBytes=42, size=100,
                      detail="需要登录" if status == "error" else "")
        youtube_queue.save(job, record)
        return state, job, record

    def make_playlist(self, root, statuses=("error", "waiting", "complete")):
        state, directory = root / "state", root / "videos"
        directory.mkdir()
        records = []
        for order, (identifier, status) in enumerate(zip(
            ("jNQXAC9IVRw", "dQw4w9WgXcQ", "9bZkp7q19f0"), statuses
        )):
            entry, = youtube_queue._validated_entries([{
                "id": identifier, "title": "Fixture " + identifier,
            }])
            job, record = youtube_queue._new_record(
                state, entry, directory, order=order, batch_id="playlist-account-switch"
            )
            record.update(
                status=status,
                progress=42 if status != "complete" else 100,
                completedBytes=42 if status != "complete" else 100,
                size=100,
                detail="需要登录" if status == "error" else "",
            )
            youtube_queue.save(job, record)
            records.append((job, record))
        return state, records

    def test_candidate_is_verified_before_marker_rotation_and_requeues_selected_task(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, job, record = self.make_job(Path(temporary))
            old = youtube_session.enable(state)
            checks = []
            scheduled = []

            def probe(source, browser_args=()):
                checks.append((source, list(browser_args)))
                return {"sampleBytes": 10, "videoCodec": "h264"}

            def schedule(_state, **_options):
                scheduled.append(True)
                return {}

            with patch.object(youtube_download, "check_session_media", side_effect=probe), \
                 patch.object(youtube_queue, "_schedule_locked", side_effect=schedule):
                result = youtube_queue.switch_account(
                    state, record["id"], COOKIES, profile_id=PROFILE_ID)
            self.assertTrue(result["switched"])
            self.assertEqual(result["queued"], 1)
            self.assertEqual(checks[0][0], record["source"])
            self.assertEqual(checks[0][1][0], "--cookies")
            self.assertEqual(youtube_session.status(state)["profileID"], PROFILE_ID)
            self.assertGreater(youtube_session.status(state)["generation"], old["generation"])
            saved = json.loads((job / "task.json").read_text())
            self.assertEqual(saved["status"], "waiting")
            self.assertEqual(saved["completedBytes"], 42)
            self.assertNotIn("youtubeAccessMode", saved)
            self.assertEqual(scheduled, [True])

    def test_failed_candidate_probe_keeps_old_marker_and_record(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, job, record = self.make_job(Path(temporary))
            old = youtube_session.enable(state)
            before = (job / "task.json").read_bytes()
            error = youtube_download.YouTubeError(
                "candidate rejected", code="youtube_login_required", stage="preview")
            with patch.object(youtube_download, "check_session_media", side_effect=error):
                with self.assertRaises(youtube_download.YouTubeError):
                    youtube_queue.switch_account(state, record["id"], COOKIES)
            self.assertEqual(youtube_session.status(state)["profileID"], old["profileID"])
            self.assertEqual((job / "task.json").read_bytes(), before)

    def test_failed_candidate_probe_keeps_an_active_account_worker_running(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, job, record = self.make_job(Path(temporary), status="active")
            record["youtubeAccessMode"] = "account"
            youtube_queue.save(job, record)
            youtube_session.enable(state)
            error = youtube_download.YouTubeError("candidate rejected", code="youtube_login_required", stage="preview")
            with patch.object(youtube_download, "check_session_media", side_effect=error), \
                 patch.object(youtube_queue, "pause", side_effect=AssertionError("must not pause before probe")):
                with self.assertRaises(youtube_download.YouTubeError):
                    youtube_queue.switch_account(state, record["id"], COOKIES)
            self.assertEqual(json.loads((job / "task.json").read_text())["status"], "active")

    def test_generation_cas_rejects_after_candidate_probe_without_rotating(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, job, record = self.make_job(Path(temporary))
            old = youtube_session.enable(state)
            with patch.object(youtube_download, "check_session_media", return_value={"sampleBytes": 1, "videoCodec": "h264"}), \
                 patch.object(youtube_session, "status", return_value=dict(old, generation=old["generation"] + 1)):
                with self.assertRaisesRegex(RuntimeError, "登录状态已变化"):
                    youtube_queue.switch_account(state, record["id"], COOKIES, expected_generation=old["generation"])
            self.assertEqual(youtube_session.status(state)["profileID"], old["profileID"])

    def test_completed_task_switches_marker_without_restarting_video(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, job, record = self.make_job(Path(temporary), status="complete")
            old = youtube_session.enable(state)
            with patch.object(youtube_download, "check_session_media", return_value={"sampleBytes": 1, "videoCodec": "h264"}), \
                 patch.object(youtube_queue, "_schedule_locked", side_effect=AssertionError("must not schedule")):
                result = youtube_queue.switch_account(state, record["id"], COOKIES)
            self.assertTrue(result["switched"])
            self.assertEqual(result["queued"], 0)
            self.assertEqual(youtube_queue.current(job)["status"], "complete")
            self.assertNotEqual(youtube_session.status(state)["generation"], old["generation"])

    def test_visitor_only_cookie_set_cannot_commit_account(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, _, record = self.make_job(Path(temporary))
            visitor = [{"domain": ".youtube.com", "path": "/", "name": "PREF", "value": "x"}]
            with self.assertRaisesRegex(ValueError, "Google 页面"):
                youtube_queue.switch_account(state, record["id"], visitor)
            self.assertFalse(youtube_session.status(state)["enabled"])

    def test_switch_commits_before_dispatch_and_leaves_completed_playlist_items_untouched(self):
        """The account-selection flow must close through marker, queue, and history."""
        with tempfile.TemporaryDirectory() as temporary:
            state, records = self.make_playlist(Path(temporary))
            old = youtube_session.enable(state)
            selected_job, selected = records[0]
            completed_job, completed = records[2]
            observed = []

            def probe(source, browser_args=()):
                observed.append(("probe", source, list(browser_args), youtube_session.status(state)["profileID"]))
                return {"sampleBytes": 10, "videoCodec": "h264"}

            def schedule(_state, **_options):
                # This is the handoff boundary. A worker admitted after the
                # commit must see the new generation, while the completed row
                # remains a historical record and is never scheduled.
                persisted_statuses = [
                    json.loads((job / "task.json").read_text())["status"]
                    for job, _ in records
                ]
                observed.append(("schedule", youtube_session.status(state)["profileID"],
                                 youtube_session.status(state)["generation"],
                                 persisted_statuses))
                return {}

            with patch.object(youtube_download, "check_session_media", side_effect=probe), \
                 patch.object(youtube_queue, "_schedule_locked", side_effect=schedule):
                result = youtube_queue.switch_account(
                    state, selected["id"], COOKIES, profile_id=PROFILE_ID,
                    expected_generation=old["generation"]
                )

            self.assertTrue(result["switched"])
            self.assertEqual(result["queued"], 1)
            self.assertEqual([event[0] for event in observed], ["probe", "schedule"])
            self.assertEqual(observed[0][3], old["profileID"])
            self.assertEqual(observed[1][1], PROFILE_ID)
            self.assertGreater(observed[1][2], old["generation"])
            self.assertEqual(observed[1][3], ["waiting", "waiting", "complete"])
            self.assertEqual(json.loads((completed_job / "task.json").read_text())["status"], "complete")
            self.assertEqual(youtube_queue.current(selected_job)["status"], "waiting")

    def test_candidate_failure_does_not_touch_next_playlist_job_or_rotate_account(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, records = self.make_playlist(Path(temporary))
            old = youtube_session.enable(state)
            selected_job, selected = records[0]
            next_job, next_record = records[1]
            before_selected = (selected_job / "task.json").read_bytes()
            before_next = (next_job / "task.json").read_bytes()
            error = youtube_download.YouTubeError(
                "candidate rejected", code="youtube_login_required", stage="preview"
            )
            with patch.object(youtube_download, "check_session_media", side_effect=error), \
                 patch.object(youtube_queue, "_schedule_locked", side_effect=AssertionError("must not dispatch")):
                with self.assertRaises(youtube_download.YouTubeError):
                    youtube_queue.switch_account(
                        state, selected["id"], COOKIES,
                        profile_id=PROFILE_ID, expected_generation=old["generation"]
                    )
            self.assertEqual(youtube_session.status(state)["profileID"], old["profileID"])
            self.assertEqual((selected_job / "task.json").read_bytes(), before_selected)
            self.assertEqual((next_job / "task.json").read_bytes(), before_next)

    def test_new_grant_reaches_all_slots_admitted_after_account_commit(self):
        """The verified candidate must be available to every worker admitted by the refill."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, records = self.make_playlist(root, statuses=("error", "waiting", "waiting"))
            (state / "gui/transfer-settings.json").parent.mkdir(parents=True, exist_ok=True)
            (state / "gui/transfer-settings.json").write_text(
                json.dumps({"max_concurrent": 2, "http_connections": 1})
            )
            youtube_session.enable(state)
            launches = []

            def capture_launch(job, record):
                inherited = youtube_session.inherited_fds(state)
                self.assertEqual(len(inherited), 1)
                data = __import__("os").pread(inherited[0], 8192, 0)
                launches.append((record["id"], youtube_session.status(state)["profileID"], data))

            with patch.object(youtube_download, "check_session_media",
                              return_value={"sampleBytes": 1, "videoCodec": "h264"}), \
                 patch.object(youtube_queue, "launch", side_effect=capture_launch):
                result = youtube_queue.switch_account(
                    state, records[0][1]["id"], COOKIES, profile_id=PROFILE_ID
                )

            self.assertEqual(result["failed"], 0, result)
            self.assertEqual(len(launches), 2)
            self.assertEqual({profile for _, profile, _ in launches}, {PROFILE_ID})
            self.assertTrue(all(b"SID\tcandidate" in data for _, _, data in launches))
            self.assertTrue(all((b"Mora profile " + PROFILE_ID.encode()) in data for _, _, data in launches))


if __name__ == "__main__":
    unittest.main()
