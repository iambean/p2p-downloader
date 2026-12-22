"""Offline tests for Mora's app-owned WebKit session transport."""

import os
from pathlib import Path
import tempfile
import subprocess
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_session as session


COOKIES = [{
    "domain": ".youtube.com", "path": "/", "name": "SID", "value": "secret",
    "secure": True, "expires": 0, "httpOnly": True,
}]


class YouTubeSessionTests(unittest.TestCase):
    def test_default_session_is_disabled_without_creating_state(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            self.assertFalse(session.status(state)["enabled"])
            with session.extraction(state) as args:
                self.assertEqual(args, [])
            self.assertFalse(state.exists())

    def test_session_descriptor_survives_exec_for_detached_workers(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            session.enable(state)
            with session.attach(state, COOKIES):
                child = """
import subprocess, sys
from pathlib import Path
import youtube_session
with youtube_session.extraction(Path(sys.argv[1])) as (_, filename):
    fd = int(filename.rsplit('/', 1)[1])
    check = "import sys; assert b'secret' in open(sys.argv[1], 'rb').read()"
    subprocess.run([sys.executable, '-c', check, filename], pass_fds=(fd,), check=True)
"""
                subprocess.run([sys.executable, '-c', child, str(state)], cwd=Path(session.__file__).parent,
                               pass_fds=session.inherited_fds(state), check=True)
            self.assertEqual([p.name for p in (state/'runtime/youtube-session').iterdir()], ['webkit-enabled'])

    def test_enable_only_marks_valid_youtube_cookies(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            result = session.enable(state)
            self.assertTrue(result["enabled"])
            self.assertTrue(session.status(state)["enabled"])
            for invalid in (
                [{**COOKIES[0], "domain": ".google.com"}],
                [{**COOKIES[0], "name": "bad\nname"}],
                [{**COOKIES[0], "path": "relative"}],
            ):
                with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                    with session.attach(state, invalid):
                        self.fail("invalid cookies accepted")

    def test_attach_sets_fd_environment_and_restores_it(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            session.enable(state)
            before = os.environ.get(session.SESSION_FD_ENV)
            with session.attach(state, COOKIES) as fd:
                self.assertEqual(os.environ.get(session.SESSION_FD_ENV), str(fd))
                self.assertEqual(session.inherited_fds(state), (fd,))
                self.assertEqual(os.pread(fd, 1000, 0).splitlines()[0], b"# Netscape HTTP Cookie File")
            self.assertEqual(os.environ.get(session.SESSION_FD_ENV), before)
            self.assertEqual(session.inherited_fds(state), ())

    def test_extraction_uses_ephemeral_dev_fd_and_cleans_up(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            session.enable(state)
            with session.attach(state, COOKIES):
                with session.extraction(state) as args:
                    self.assertEqual(args[0], "--cookies")
                    fd = int(args[1].rsplit("/", 1)[1])
                    self.assertNotIn(fd, session.inherited_fds(state))
                    self.assertIn(b"SID\tsecret", os.pread(fd, 1000, 0))
                self.assertNotIn(fd, session.inherited_fds(state))

    def test_enabled_without_attached_fd_requires_relogin(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            session.enable(state)
            with self.assertRaisesRegex(RuntimeError, "内置验证页"):
                with session.extraction(state):
                    pass

    def test_disconnect_disables_marker_without_deleting_session_data(self):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / "state"
            session.enable(state)
            marker = state / "runtime/youtube-session/webkit-enabled"
            marker.write_bytes(b"enabled")
            self.assertTrue(session.disconnect(state)["enabled"] is False)
            self.assertFalse(marker.exists())
            self.assertTrue(marker.parent.is_dir())

    def test_symlinked_marker_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state = root / "state"
            session_root = state / "runtime/youtube-session"
            session_root.mkdir(parents=True)
            outside = root / "outside"
            outside.write_bytes(b"keep")
            os.symlink(outside, session_root / "webkit-enabled")
            with self.assertRaisesRegex(RuntimeError, "符号链接"):
                session.disconnect(state)
            self.assertEqual(outside.read_bytes(), b"keep")

    def test_build_packages_session_module(self):
        build = Path(__file__).resolve().parents[1] / "mac/scripts/build.sh"
        self.assertIn("youtube_session.py", build.read_text())


if __name__ == "__main__":
    unittest.main()
