"""Per-attempt YouTube access mode is observable without exposing cookies."""

import json
import os
from pathlib import Path
import tempfile
import types
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_download
import youtube_queue


from tests.frame_fixture import isolate_frame as setUpModule

class YouTubeAccessModeTests(unittest.TestCase):
    def make_job(self, root):
        state, destination = root / "state", root / "videos"
        destination.mkdir()
        entry, = youtube_queue._validated_entries([{
            "id": "jNQXAC9IVRw", "title": "Fixture"
        }])
        job, record = youtube_queue._new_record(state, entry, destination)
        youtube_queue.save(job, record)
        return state, job, record

    def run_worker(self, root, *, authenticated_fallback):
        state, job, record = self.make_job(root)
        calls = []
        process = types.SimpleNamespace(pid=1234, poll=lambda: 0, wait=lambda: 0)

        def extractor(source, stage, **kwargs):
            args = list(kwargs["browser_args"])
            calls.append(args)
            kwargs["popen"](["yt-dlp", *args], pass_fds=())
            if not args and authenticated_fallback:
                raise youtube_download.YouTubeError(
                    "login required", code="youtube_login_required", stage="download"
                )
            output = Path(stage) / "Fixture [jNQXAC9IVRw].mp4"
            output.write_bytes(b"fixture")
            return {"path": str(output), "size": output.stat().st_size, "name": output.name, "title": "Fixture"}

        def anonymous_first(state_value, attempt, cancelled=None):
            try:
                return attempt([])
            except youtube_download.YouTubeError as error:
                if not authenticated_fallback or not error.requires_authenticated_session:
                    raise
                return attempt(["--cookies", "/dev/fd/88"])

        session = types.SimpleNamespace(anonymous_first=anonymous_first)
        descriptor = os.open(os.devnull, os.O_RDONLY)
        real_popen = youtube_queue.subprocess.Popen

        def popen(command, *args, **kwargs):
            return process if command[0] == "yt-dlp" else real_popen(command, *args, **kwargs)

        try:
            with patch.dict(sys.modules, {"youtube_session": session}), \
                 patch.object(youtube_queue.youtube_download, "run", side_effect=extractor), \
                 patch.object(youtube_queue.subprocess, "Popen", side_effect=popen):
                youtube_queue.work(job, descriptor)
        finally:
            # work() owns and closes the worker lease descriptor.
            pass
        return state, job, calls

    def test_anonymous_attempt_then_authenticated_fallback_persists_last_mode(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, job, calls = self.run_worker(Path(temporary), authenticated_fallback=True)
            self.assertEqual(calls, [[], ["--cookies", "/dev/fd/88"]])
            saved = json.loads((job / "task.json").read_text())
            self.assertEqual(saved["youtubeAccessMode"], "account")
            self.assertEqual(saved["status"], "complete")
            row, = youtube_queue.tasks(state)
            self.assertEqual(row["youtubeAccessMode"], "account")

    def test_generic_failure_persists_anonymous_mode_and_does_not_fallback(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, job, calls = self.make_job(Path(temporary))
            process = types.SimpleNamespace(pid=1234, poll=lambda: 0, wait=lambda: 0)

            def extractor(source, stage, **kwargs):
                self.assertEqual(kwargs["browser_args"], [])
                kwargs["popen"](["yt-dlp"], pass_fds=())
                raise youtube_download.YouTubeError(
                    "forbidden", code="youtube_http_403", stage="download"
                )

            session = types.SimpleNamespace(
                anonymous_first=lambda state_value, attempt, cancelled=None: attempt([])
            )
            descriptor = os.open(os.devnull, os.O_RDONLY)
            try:
                with patch.dict(sys.modules, {"youtube_session": session}), \
                     patch.object(youtube_queue.youtube_download, "run", side_effect=extractor), \
                     patch.object(youtube_queue.subprocess, "Popen", return_value=process):
                    youtube_queue.work(job, descriptor)
            finally:
                # work() owns and closes the worker lease descriptor.
                pass
            self.assertEqual(youtube_queue.tasks(state)[0]["youtubeAccessMode"], "anonymous")

    def test_legacy_record_without_mode_stays_unknown(self):
        with tempfile.TemporaryDirectory() as temporary:
            state, job, _ = self.make_job(Path(temporary))
            row, = youtube_queue.tasks(state)
            self.assertNotIn("youtubeAccessMode", row)


if __name__ == "__main__":
    unittest.main()
