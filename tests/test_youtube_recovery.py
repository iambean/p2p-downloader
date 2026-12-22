"""Verification hold and explicit playlist recovery tests."""

import os
import json
from contextlib import nullcontext
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_download
import youtube_queue
import youtube_session


IDS = ["jNQXAC9IVRw", "dQw4w9WgXcQ", "9bZkp7q19f0"]


from tests.frame_fixture import isolate_frame as setUpModule

class YouTubeRecoveryTests(unittest.TestCase):
    def make_record(self, state, destination, identifier, *, order=0, batch="batch"):
        entry = youtube_queue._validated_entries([{
            "id": identifier,
            "title": "Fixture " + identifier,
        }])[0]
        job, record = youtube_queue._new_record(state, entry, destination, order, batch)
        youtube_queue.save(job, record)
        return job, record

    def bot_error(self):
        return youtube_download.YouTubeError(
            "YouTube 要求人机验证",
            code="youtube_bot_verification",
            stage="download",
            upstream="ERROR: Sign in to confirm you're not a bot",
            exit_code=1,
        )

    def test_anonymous_first_uses_saved_session_only_after_explicit_auth_error(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            attempts = []

            def attempt(browser_args):
                attempts.append(list(browser_args))
                if not browser_args:
                    raise self.bot_error()
                return "authenticated result"

            with patch.object(youtube_session, "inherited_fds", return_value=(88,)), \
                    patch.object(youtube_session, "extraction",
                                 return_value=nullcontext(["--cookies", "/dev/fd/88"])):
                result = youtube_session.anonymous_first(state, attempt)

            self.assertEqual(result, "authenticated result")
            self.assertEqual(attempts, [[], ["--cookies", "/dev/fd/88"]])

    def test_anonymous_first_does_not_use_saved_session_without_grant_or_for_generic_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            generic = youtube_download.YouTubeError(
                "YouTube 请求失败", code="youtube_http_403", stage="download",
                upstream="ERROR: HTTP Error 403: Forbidden")
            for error, inherited in ((self.bot_error(), ()), (generic, (88,))):
                attempts = []

                def attempt(browser_args, error=error):
                    attempts.append(list(browser_args))
                    raise error

                with patch.object(youtube_session, "inherited_fds", return_value=inherited):
                    with self.assertRaises(youtube_download.YouTubeError):
                        youtube_session.anonymous_first(state, attempt)
                self.assertEqual(attempts, [[]])

    def test_one_bot_error_holds_remaining_waiting_jobs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            first_job, first = self.make_record(state, destination, IDS[0])
            _, second = self.make_record(state, destination, IDS[1], order=1)
            with patch.object(youtube_queue.youtube_download, "run", side_effect=self.bot_error()):
                descriptor = os.open(os.devnull, os.O_RDONLY)
                youtube_queue.work(first_job, descriptor)
            self.assertEqual(youtube_queue.verification_hold(state)["code"], "youtube_bot_verification")
            rows = {row["id"]: row for row in youtube_queue.tasks(state)}
            self.assertEqual(rows[first["id"]]["status"], "error")
            self.assertEqual(rows[second["id"]]["status"], "waiting")
            self.assertTrue(rows[first["id"]]["verificationHeld"])

            with patch.object(youtube_queue, "launch") as launch:
                youtube_queue.schedule(state)
            launch.assert_not_called()

    def test_selected_failed_job_retries_its_batch_with_one_probe(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            jobs = []
            for order, identifier in enumerate(IDS):
                job, record = self.make_record(state, destination, identifier, order=order)
                record.update(status="error", detail="YouTube 要求人机验证",
                              diagnostic=self.bot_error().diagnostic)
                youtube_queue.save(job, record)
                jobs.append((job, record))
            unrelated_job, unrelated = self.make_record(state, destination, "M7lc1UVf-VE",
                                                        order=4, batch="other")
            unrelated.update(status="error", detail="YouTube 要求人机验证",
                             diagnostic=self.bot_error().diagnostic)
            youtube_queue.save(unrelated_job, unrelated)

            started = []
            def fake_launch(job, record):
                started.append(record["id"])
                record["status"] = "active"
                youtube_queue.save(job, record)

            with patch.object(youtube_queue, "launch", side_effect=fake_launch), \
                    patch.object(youtube_queue, "alive", return_value=True):
                result = youtube_queue.retry_failed(state, jobs[0][1]["id"])
                self.assertEqual(result["eligible"], True)
                self.assertEqual(result["queued"], 3)
                self.assertEqual(started, [jobs[0][1]["id"]])
                rows = {row["id"]: row for row in youtube_queue.tasks(state)}
                self.assertEqual(rows[unrelated["id"]]["status"], "error")
                self.assertTrue(rows[jobs[0][1]["id"]]["verificationProbe"])

    def test_successful_probe_releases_hold_and_starts_waiting_jobs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            probe_job, probe = self.make_record(state, destination, IDS[0], order=0)
            _, waiting = self.make_record(state, destination, IDS[1], order=1)
            probe["verification_probe"] = True
            youtube_queue.save(probe_job, probe)
            youtube_queue._write_hold(state, {"active": True, "code": "youtube_bot_verification"})
            started = []

            def successful_run(source, stage, **kwargs):
                output = Path(stage) / "Fixture.mp4"
                output.write_bytes(b"video")
                return {"path": str(output), "size": output.stat().st_size,
                        "name": output.name, "title": "Fixture"}

            def fake_launch(job, record):
                started.append(record["id"])
                record["status"] = "active"
                youtube_queue.save(job, record)

            with patch.object(youtube_queue.youtube_download, "run", side_effect=successful_run), \
                    patch.object(youtube_queue, "launch", side_effect=fake_launch):
                descriptor = os.open(os.devnull, os.O_RDONLY)
                youtube_queue.work(probe_job, descriptor)

            self.assertIsNone(youtube_queue.verification_hold(state))
            self.assertEqual(started, [waiting["id"]])
            rows = {row["id"]: row for row in youtube_queue.tasks(state)}
            self.assertEqual(rows[probe["id"]]["status"], "complete")

    def test_unrelated_success_does_not_release_verification_hold(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_record(state, destination, IDS[0])
            youtube_queue._write_hold(state, {"active": True, "code": "youtube_bot_verification"})

            def successful_run(source, stage, **kwargs):
                output = Path(stage) / "Fixture.mp4"
                output.write_bytes(b"video")
                return {"path": str(output), "size": output.stat().st_size,
                        "name": output.name, "title": "Fixture"}

            with patch.object(youtube_queue.youtube_download, "run", side_effect=successful_run):
                descriptor = os.open(os.devnull, os.O_RDONLY)
                youtube_queue.work(job, descriptor)
            self.assertIsNotNone(youtube_queue.verification_hold(state))

    def test_worker_starts_anonymous_then_passes_session_browser_args_after_auth_error(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_record(state, destination, IDS[0])
            captured = []

            def failed_run(source, stage, **kwargs):
                captured.append(kwargs["browser_args"])
                raise self.bot_error()

            def anonymous_first(state_value, attempt, cancelled=None):
                with self.subTest(attempt="anonymous"):
                    with self.assertRaises(youtube_download.YouTubeError):
                        attempt([])
                return attempt(["--cookies", "/dev/fd/88"])

            session = types.SimpleNamespace(
                extraction=lambda value: nullcontext(["--cookies", "/dev/fd/88"]),
                inherited_fds=lambda value: [88],
                anonymous_first=anonymous_first,
            )
            with patch.dict(sys.modules, {"youtube_session": session}), \
                    patch.object(youtube_queue.youtube_download, "run", side_effect=failed_run):
                descriptor = os.open(os.devnull, os.O_RDONLY)
                youtube_queue.work(job, descriptor)
            self.assertEqual(captured, [[], ["--cookies", "/dev/fd/88"]])

    def test_worker_retries_with_session_and_unions_extractor_file_descriptors(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_record(state, destination, IDS[0])
            captured = []

            def failed_run(source, stage, **kwargs):
                captured.append(kwargs["browser_args"])
                kwargs["popen"](["/bin/true"], pass_fds=(88, 99))
                raise self.bot_error()

            def anonymous_first(state_value, attempt, cancelled=None):
                with self.assertRaises(youtube_download.YouTubeError):
                    attempt([])
                return attempt(["--cookies", "/dev/fd/88"])

            session = types.SimpleNamespace(
                extraction=lambda value: nullcontext(["--cookies", "/dev/fd/88"]),
                inherited_fds=lambda value: [88],
                anonymous_first=anonymous_first,
            )
            process = types.SimpleNamespace(poll=lambda: 0, wait=lambda: 0)
            with patch.dict(sys.modules, {"youtube_session": session}), \
                    patch.object(youtube_queue.youtube_download, "run", side_effect=failed_run), \
                    patch.object(youtube_queue.subprocess, "Popen", return_value=process) as popen:
                descriptor = os.open(os.devnull, os.O_RDONLY)
                youtube_queue.work(job, descriptor)
            self.assertEqual(captured, [[], ["--cookies", "/dev/fd/88"]])
            self.assertEqual(set(popen.call_args.kwargs["pass_fds"]), {descriptor, 88, 99})

    def test_detached_worker_inherits_session_descriptors(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_record(state, destination, IDS[0])
            session = types.SimpleNamespace(inherited_fds=lambda value: [88, 99])
            process = types.SimpleNamespace(pid=12345, wait=lambda: 0)
            with patch.dict(sys.modules, {"youtube_session": session}), \
                    patch.object(youtube_queue.youtube_download, "find_executable", return_value="/tmp/yt-dlp"), \
                    patch.object(youtube_queue.subprocess, "Popen", return_value=process) as popen:
                youtube_queue.launch(job, record)
            self.assertEqual(set(popen.call_args.kwargs["pass_fds"]),
                             {popen.call_args.kwargs["pass_fds"][0], 88, 99})

    def test_tasks_expose_group_scope_without_a_directory_path(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            jobs = []
            for order, identifier in enumerate(IDS[:2]):
                job, record = self.make_record(state, destination, identifier, order=order, batch="playlist")
                record.update(status="error", detail="YouTube 要求人机验证",
                              diagnostic=self.bot_error().diagnostic)
                youtube_queue.save(job, record)
                jobs.append(record)
            rows = {row["id"]: row for row in youtube_queue.tasks(state)}
            self.assertEqual(rows[jobs[0]["id"]]["retryGroupKind"], "playlist")
            self.assertEqual(rows[jobs[0]["id"]]["retryGroupCount"], 2)
            self.assertNotIn(str(destination), json.dumps(rows[jobs[0]["id"]]))

    def test_held_waiting_job_can_be_selected_as_the_next_single_probe(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state, destination = root / "state", root / "videos"
            destination.mkdir()
            job, record = self.make_record(state, destination, IDS[0])
            youtube_queue._write_hold(state, {"active": True, "code": "youtube_bot_verification"})
            started = []

            def fake_launch(launch_job, launch_record):
                started.append(launch_record["id"])
                launch_record["status"] = "active"
                youtube_queue.save(launch_job, launch_record)

            with patch.object(youtube_queue, "launch", side_effect=fake_launch), \
                    patch.object(youtube_queue, "alive", return_value=True):
                result = youtube_queue.control(state, {"action": "retry", "id": record["id"]})
            self.assertIn("试运行", result["message"])
            self.assertEqual(started, [record["id"]])


if __name__ == "__main__":
    unittest.main()
