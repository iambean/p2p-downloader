"""Offline regression checks for Mora's YouTube adapter."""

import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import youtube_download as youtube


VIDEO = "jNQXAC9IVRw"
WATCH = "https://www.youtube.com/watch?v=" + VIDEO
PLAYLIST = "https://www.youtube.com/playlist?list=PLfixture123"


def write_probe_video(path):
    subprocess.run([youtube._find_ffmpeg(), "-nostdin", "-v", "error", "-f", "lavfi",
                    "-i", "color=c=blue:s=16x16:r=2", "-frames:v", "2",
                    "-c:v", "mpeg4", "-movflags", "+faststart", str(path)], check=True)


class YouTubeTests(unittest.TestCase):
    @unittest.skipUnless(youtube._find_ffprobe() and youtube._find_ffmpeg(), "local FFmpeg media fixture")
    def test_check_session_media_receives_nonempty_video_in_temporary_directory(self):
        captured = {}
        def runner(command, **kwargs):
            captured["command"] = command
            captured["kwargs"] = kwargs
            template = command[command.index("--output") + 1]
            write_probe_video(Path(template.replace("%(ext)s", "mp4")))
            return subprocess.CompletedProcess(command, 0, "", "")

        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value="/tmp/deno"):
            result = youtube.check_session_media(WATCH, runner=runner)
        self.assertEqual(result["message"], "已实际收到视频数据，可以重试下载。")
        self.assertGreater(result["sampleBytes"], 0)
        self.assertEqual(result["videoCodec"], "mpeg4")
        command = captured["command"]
        self.assertIn("--download-sections", command)
        self.assertEqual(command[command.index("--download-sections") + 1], "*0-5")
        self.assertIn("--no-playlist", command)
        self.assertIn("best[ext=mp4]/best/bestvideo", command)
        self.assertIn("--retries", command)
        self.assertEqual(command[command.index("--retries") + 1], "0")
        self.assertFalse(Path(command[command.index("--output") + 1]).parent.exists())

    @unittest.skipUnless(youtube._find_ffprobe() and youtube._find_ffmpeg(), "local FFmpeg media fixture")
    def test_check_session_media_resolves_first_available_playlist_entry(self):
        captured = {}
        def fake_preview(source, **kwargs):
            return {"kind": "playlist", "entries": [{"id": "dQw4w9WgXcQ", "title": "First"}],
                    "source": source, "title": "Playlist", "skipped": 0}
        def runner(command, **kwargs):
            captured["url"] = command[-1]
            template = command[command.index("--output") + 1]
            write_probe_video(Path(template.replace("%(ext)s", "mp4")))
            return subprocess.CompletedProcess(command, 0, "", "")

        with patch.object(youtube, "preview", side_effect=fake_preview), \
                patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None):
            result = youtube.check_session_media(PLAYLIST, runner=runner)
        self.assertGreater(result["sampleBytes"], 0)

    @unittest.skipUnless(youtube._find_ffprobe(), "ffprobe is needed to verify video packets")
    def test_check_session_media_rejects_non_media_payload_when_ffprobe_available(self):
        def runner(command, **kwargs):
            template = command[command.index("--output") + 1]
            Path(template.replace("%(ext)s", "mp4")).write_bytes(b"not a video")
            return subprocess.CompletedProcess(command, 0, "", "")

        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None), \
                self.assertRaisesRegex(youtube.YouTubeError, "无法解析"):
            youtube.check_session_media(WATCH, runner=runner)

    def test_check_session_media_is_inconclusive_when_ffprobe_is_unavailable(self):
        def runner(command, **kwargs):
            template = command[command.index("--output") + 1]
            Path(template.replace("%(ext)s", "mp4")).write_bytes(b"opaque media bytes")
            return subprocess.CompletedProcess(command, 0, "", "")

        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_ffprobe", return_value=None), \
                self.assertRaises(youtube.YouTubeError) as error:
            youtube.check_session_media(WATCH, runner=runner)
        self.assertEqual(error.exception.diagnostic["code"], "youtube_session_check_inconclusive")

    def test_check_session_media_passes_inherited_dev_fd_and_forwards_structured_error(self):
        args = ["--cookies", "/dev/fd/17"]
        captured = {}
        def runner(command, **kwargs):
            captured.update(kwargs)
            return subprocess.CompletedProcess(
                command, 1, "", "ERROR: [youtube] abc: Sign in to confirm you're not a bot")

        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None), \
                patch.object(youtube, "_find_ffprobe", return_value="/tmp/ffprobe"), \
                self.assertRaises(youtube.YouTubeError) as raised:
            youtube.check_session_media(WATCH, browser_args=args, runner=runner)
        self.assertEqual(captured["pass_fds"], (17,))
        self.assertEqual(raised.exception.diagnostic["code"], "youtube_bot_verification")
        self.assertEqual(raised.exception.diagnostic["stage"], "preview")

    def test_preview_and_download_pass_the_same_explicit_browser_profile(self):
        args = ['--cookies', '/dev/fd/123']
        calls = []
        def runner(command, **kwargs):
            calls.append(command)
            return subprocess.CompletedProcess(command, 0, json.dumps({'id': VIDEO, 'title': 'Fixture'}), '')
        with patch.object(youtube, 'find_executable', return_value='/tmp/yt-dlp'):
            youtube.preview(WATCH, browser_args=args, runner=runner)
            calls.append(youtube._build_command(WATCH, args))
            for command in calls:
                i = command.index('--cookies')
                self.assertEqual(command[i:i+2], args)
            self.assertNotIn('--cookies', youtube._build_command(WATCH))

    def test_terminal_error_takes_precedence_over_warnings_and_numeric_video_ids(self):
        warning = "WARNING: [youtube] Sign in to confirm your age on other videos\n"
        for raw, code in [
            ("ERROR: [youtube] some429id: HTTP Error 403: Forbidden", "youtube_http_403"),
            ("ERROR: [youtube] some429id: ffmpeg not found", "ffmpeg_missing"),
            ("ERROR: [youtube] sample: HTTP Error 429: Too Many Requests", "youtube_rate_limited"),
            ("ERROR: new extractor failure", "youtube_extractor_failed"),
        ]:
            with self.subTest(raw=raw):
                error = youtube._friendly_error(warning + raw, 1, stage="preview")
                self.assertEqual(error.diagnostic["code"], code)
                self.assertEqual(error.diagnostic["upstream"], raw)

    def test_structured_bot_error_is_distinct_from_age_and_keeps_preview_stage(self):
        error = youtube._friendly_error(
            "ERROR: [youtube] jNQXAC9IVRw: Sign in to confirm you're not a bot. "
            "Use --cookies-from-browser or --cookies for the authentication.",
            1, stage="preview")
        self.assertEqual(error.diagnostic["code"], "youtube_bot_verification")
        self.assertEqual(error.diagnostic["stage"], "preview")
        self.assertEqual(error.diagnostic["exitCode"], 1)
        self.assertNotIn("年龄", str(error))
        self.assertIn("not a bot", error.diagnostic["upstream"])

    def test_structured_age_login_and_unrelated_sign_in_errors_are_separate(self):
        age = youtube._friendly_error(
            "ERROR: [youtube] abc: Sign in to confirm your age. age-restricted",
            1)
        self.assertEqual(age.diagnostic["code"], "youtube_age_restricted")
        login = youtube._friendly_error(
            "ERROR: [youtube] abc: Sign in to watch this video", 1)
        self.assertEqual(login.diagnostic["code"], "youtube_login_required")
        unrelated = youtube._friendly_error(
            "WARNING: visit https://example.com/sign-in for documentation\n"
            "debug: sign in to the unrelated service", 1)
        self.assertEqual(unrelated.diagnostic["code"], "youtube_process_failed")

    def test_authenticated_session_fallback_requires_explicit_structured_code(self):
        for raw, expected in [
            ("ERROR: Sign in to confirm you're not a bot", True),
            ("ERROR: Sign in to watch this video", True),
            ("ERROR: Sign in to confirm your age", True),
            ("ERROR: Private video", True),
            ("ERROR: HTTP Error 403: Forbidden; sign in may help", False),
            ("ERROR: unable to extract formats; signing in might help with private videos", False),
            ("ERROR: unable to extract formats; sign in may help", False),
            ("ERROR: video unavailable in your country; try signing in", False),
            ("ERROR: HTTP Error 429; try signing in to confirm your age", False),
            ("ERROR: timed out; try signing in to confirm your age", False),
            ("ERROR: HTTP Error 429: Too Many Requests", False),
            ("ERROR: timed out while requesting media", False),
            ("ERROR: Did not get any data blocks", False),
        ]:
            with self.subTest(raw=raw):
                error = youtube._friendly_error(raw, 1)
                self.assertEqual(error.requires_authenticated_session, expected)
                self.assertEqual(
                    youtube.requires_authenticated_session(error.diagnostic), expected
                )

        self.assertFalse(youtube.requires_authenticated_session({"code": "youtube_http_403"}))
        self.assertFalse(youtube.requires_authenticated_session(None))

    def test_upstream_diagnostics_redact_credentials_and_signed_urls(self):
        error = youtube._friendly_error(
            "ERROR: [youtube] abc: request https://cdn.example/video.mp4?sig=secret&token=abc "
            "Cookie: SID=secret_cookie Authorization: Bearer secret_bearer", 1)
        upstream = error.diagnostic["upstream"]
        self.assertEqual(error.diagnostic["code"], "youtube_extractor_failed")
        self.assertNotIn("secret", upstream)
        self.assertNotIn("secret_cookie", upstream)
        self.assertNotIn("secret_bearer", upstream)
        self.assertIn("cdn.example", upstream)
        self.assertLessEqual(len(upstream), 1200)

    def test_preview_process_error_exposes_structured_diagnostic(self):
        def runner(command, **kwargs):
            return subprocess.CompletedProcess(
                command, 1, "", "ERROR: [youtube] abc: Sign in to confirm you're not a bot")

        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None), \
                self.assertRaises(youtube.YouTubeError) as raised:
            youtube.preview(WATCH, runner=runner)
        self.assertEqual(raised.exception.diagnostic["code"], "youtube_bot_verification")
        self.assertEqual(raised.exception.diagnostic["stage"], "preview")

    def test_classify_source_distinguishes_video_shorts_and_playlist(self):
        self.assertEqual(youtube.classify_source(WATCH)["kind"], "video")
        shorts = youtube.classify_source("https://www.youtube.com/shorts/" + VIDEO)
        self.assertEqual(shorts["kind"], "shorts")
        self.assertEqual(shorts["source"], "https://www.youtube.com/shorts/" + VIDEO)
        playlist = youtube.classify_source(PLAYLIST + "&si=tracking")
        self.assertEqual(playlist["kind"], "playlist")
        self.assertEqual(playlist["id"], "PLfixture123")
        self.assertEqual(playlist["source"], PLAYLIST)
        # A watch link shared from inside a playlist still points at one video.
        scoped = youtube.classify_source(WATCH + "&list=PLfixture123")
        self.assertEqual(scoped["kind"], "video")
        self.assertEqual(scoped["playlistSource"], PLAYLIST)
        short_scoped = youtube.classify_source(
            "https://youtu.be/" + VIDEO + "?list=PLfixture123")
        self.assertEqual(short_scoped["playlistSource"], PLAYLIST)
        malformed = youtube.classify_source(WATCH + "&list=a&list=b")
        self.assertNotIn("playlistSource", malformed)

    def test_preview_is_read_only_and_deduplicates_unavailable_playlist_entries(self):
        metadata = {
            "title": "Fixture playlist", "uploader": "Fixture channel",
            "entries": [
                {"id": VIDEO, "title": "First", "duration": 12.9},
                {"id": VIDEO, "title": "Duplicate"},
                {"id": "otherVideo01", "title": "Invalid ID"},
                {"id": "abcdefghijk", "title": "Private", "availability": "private"},
                None,
            ],
        }

        class NoNetworkMutation:
            def __call__(self, command, **kwargs):
                self.command = command
                return subprocess.CompletedProcess(command, 0, json.dumps(metadata), "")

        runner = NoNetworkMutation()
        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None):
            result = youtube.preview(PLAYLIST, runner=runner)
        self.assertEqual(result["kind"], "playlist")
        self.assertEqual(result["source"], PLAYLIST)
        self.assertEqual(result["title"], "Fixture playlist")
        self.assertEqual(result["channel"], "Fixture channel")
        self.assertEqual([entry["id"] for entry in result["entries"]], [VIDEO])
        self.assertEqual(result["entries"][0]["duration"], 12)
        self.assertEqual(result["skipped"], 4)
        self.assertIn("--skip-download", runner.command)
        self.assertIn("--flat-playlist", runner.command)
        self.assertNotIn("--no-playlist", runner.command)

    def test_preview_video_uses_one_entry_and_no_playlist(self):
        metadata = {"id": VIDEO, "title": "A video", "channel": "Channel", "duration": 3.5}
        calls = []
        def runner(command, **kwargs):
            calls.append(command)
            return subprocess.CompletedProcess(command, 0, json.dumps(metadata), "")
        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None):
            result = youtube.preview("https://www.youtube.com/shorts/" + VIDEO, runner=runner)
        self.assertEqual(result["kind"], "shorts")
        self.assertEqual(result["source"], "https://www.youtube.com/shorts/" + VIDEO)
        self.assertEqual(result["entries"][0]["id"], VIDEO)
        self.assertEqual(result["duration"], 3)
        self.assertIn("--no-playlist", calls[0])

        scoped = "https://www.youtube.com/shorts/" + VIDEO + "?list=PLfixture123"
        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None):
            scoped_result = youtube.preview(scoped, runner=runner)
        self.assertEqual(scoped_result["playlistSource"], PLAYLIST)

    def test_preview_rejects_mismatched_video_metadata_and_empty_playlist(self):
        def mismatched(command, **kwargs):
            return subprocess.CompletedProcess(
                command, 0, json.dumps({"id": "abcdefghijk", "title": "Other"}), "")

        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None), \
                self.assertRaisesRegex(youtube.YouTubeError, "不一致"):
            youtube.preview(WATCH, runner=mismatched)

        def empty(command, **kwargs):
            return subprocess.CompletedProcess(
                command, 0, json.dumps({"_type": "playlist", "id": "PLfixture123", "entries": []}), "")

        with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_js_runtime", return_value=None), \
                self.assertRaisesRegex(youtube.YouTubeError, "没有找到"):
            youtube.preview(PLAYLIST, runner=empty)
    def test_supported_single_video_forms_keep_case_and_reject_playlists(self):
        for source in (
            WATCH,
            "https://youtu.be/" + VIDEO + "?si=tracking",
            "https://www.youtube.com/shorts/" + VIDEO,
            "https://www.youtube.com/embed/" + VIDEO,
            "https://music.youtube.com/watch?v=" + VIDEO + "&list=ignored",
        ):
            self.assertEqual(youtube.video_id(source), VIDEO)
        for source in (
            "https://www.youtube.com/playlist?list=abc",
            "https://www.youtube.com/watch?v=short",
            "https://youtu.be/" + VIDEO + "/extra",
            "https://evil.example/watch?v=" + VIDEO,
            "https://user:pass@youtube.com/watch?v=" + VIDEO,
            "https://youtube.com:444/watch?v=" + VIDEO,
            WATCH + "\nshutdown",
        ):
            with self.subTest(source=source), self.assertRaises(ValueError):
                youtube.video_id(source)

    def test_run_uses_one_process_and_machine_readable_events(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp) / "Series | YouTube 100%"
            output = directory / ("Example [" + VIDEO + "].mp4")
            stdout = io.StringIO(
                "MORA_TITLE\t" + VIDEO + "\t" + json.dumps("Example") + "\n"
                "MORA_PROGRESS\t1048576\t2097152\tNA\t1.00MiB/s\t50.0%\t00:01\n"
                "MORA_OUTPUT\t" + json.dumps(output.name) + "\t" + VIDEO + "\t" +
                json.dumps("Example") + "\tmp4\n"
            )

            class FakeProcess:
                def __init__(self, command, **kwargs):
                    assert kwargs["cwd"] == directory
                    assert not Path(command[command.index("--output") + 1]).is_absolute()
                    self.command = command
                    self.stdout = stdout

                def wait(self):
                    output.write_bytes(b"video")
                    return 0

            events = []
            with patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                    patch.object(youtube, "_find_ffmpeg", return_value="/tmp/ffmpeg"), \
                    patch.object(youtube, "_find_js_runtime", return_value="/tmp/deno"):
                result = youtube.run(WATCH, directory, on_event=events.append, popen=FakeProcess)

            self.assertEqual(result["id"], VIDEO)
            self.assertEqual(Path(result["path"]).read_bytes(), b"video")
            self.assertEqual(result["completedBytes"], 5)
            self.assertEqual([event["status"] for event in events], ["active", "active", "verifying"])
            self.assertEqual(events[0]["title"], "Example")
            self.assertEqual(events[1]["completedBytes"], 1048576)
            self.assertNotIn("complete", [event["status"] for event in events])

    def test_run_command_contains_safe_single_video_options(self):
        captured = {}

        class FailingProcess:
            def __init__(self, command, **kwargs):
                captured["command"] = command
                self.stdout = io.StringIO("MORA_PROGRESS\t1\t2\tNA\t1B/s\t50%\t00:01\n")

            def wait(self):
                return 1

        with tempfile.TemporaryDirectory() as temp, \
                patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_ffmpeg", return_value=None), \
                patch.object(youtube, "_find_js_runtime", return_value=None), \
                self.assertRaises(youtube.YouTubeError):
            youtube.run(WATCH, Path(temp) / "staging", popen=FailingProcess)
        command = captured["command"]
        self.assertEqual(command[-1], WATCH)
        for option in ("--ignore-config", "--no-playlist", "--no-simulate", "--no-overwrites",
                       "--continue", "--progress", "--progress-template", "--print"):
            self.assertIn(option, command)
        self.assertIn("best[ext=mp4]/best", command)
        self.assertNotIn("shell", command)

    def test_run_requires_exact_nonempty_output_marker(self):
        class MissingOutput:
            def __init__(self, command, **kwargs):
                self.stdout = io.StringIO("MORA_PROGRESS\t2\t2\tNA\t1B/s\t100%\tNA\n")

            def wait(self):
                return 0

        with tempfile.TemporaryDirectory() as temp, \
                patch.object(youtube, "find_executable", return_value="/tmp/yt-dlp"), \
                patch.object(youtube, "_find_ffmpeg", return_value=None), \
                patch.object(youtube, "_find_js_runtime", return_value=None), \
                self.assertRaisesRegex(youtube.YouTubeError, "没有找到已完成"):
            youtube.run(WATCH, temp, popen=MissingOutput)


if __name__ == "__main__":
    unittest.main()
