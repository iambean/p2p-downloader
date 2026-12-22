"""Exercise anonymous-first behavior through detached workers with a local extractor."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
PUBLIC, CHALLENGE, SHORT = "abcdefghijk", "01234567890", "ABCDEFGHIJK"
PLAYLIST = "PLabcdefghijk123"
MOCK_EXTRACTOR = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
from urllib.parse import urlsplit, parse_qs
args = sys.argv[1:]
url = urlsplit(args[-1])
params = parse_qs(url.query)
video = params.get("v", params.get("list", [url.path.rsplit("/", 1)[-1]]))[0]
preview = "--dump-single-json" in args
auth = "--cookies" in args
assert "MORA_YOUTUBE_SESSION_FD" not in os.environ
if auth:
    jar = Path(args[args.index("--cookies")+1])
    assert jar.parent == Path("/dev/fd") and jar.stat().st_size > 0
with open(os.environ["ATTEMPTS"],"a") as out:
    print(json.dumps([video, preview, auth]), file=out)
failure = os.environ.get("FAILURE") or ""
if video == "01234567890" and (not auth or failure):
    print("ERROR: " + (failure or "Sign in to confirm you are not a bot"), flush=True)
    sys.exit(1)
if preview:
    row = dict(id=video, title="Fixture",duration=30)
    if "list" in params:
        row.update(_type="playlist",entries=[dict(id=v,title="Fixture") for v in ("abcdefghijk","01234567890","ABCDEFGHIJK")])
    print(json.dumps(row))
else:
    output = Path(f"Fixture [{video}].mp4")
    output.write_bytes(b"offline fixture")
    print("MORA_OUTPUT\t"+json.dumps(output.name)+"\t"+video+"\tFixture\tmp4")
'''


import frame_archive
from tests.frame_fixture import isolate_frame as setUpModule

class AnonymousQueueTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.state = self.root / "state"
        fake = self.root / "yt-dlp"
        fake.write_text(MOCK_EXTRACTOR)
        fake.chmod(0o700)
        self.trace = self.root / "attempts.jsonl"
        self.env = dict(os.environ, ATTEMPTS=str(self.trace), P2P_YTDLP_BIN=str(fake), PYTHONDONTWRITEBYTECODE="1")
        self.env.pop("MORA_YOUTUBE_SESSION_FD", None)
        self.cookies = [dict(domain=".youtube.com", path="/", name="fixture", value="local-test")]
        self.bridge(action="youtubeEnable")

    def bridge(self, **request):
        p = subprocess.run([sys.executable, "-B", str(ROOT / "gui_bridge.py"), "--state-dir", str(self.state)],
                           input=json.dumps(request), text=True, capture_output=True, timeout=15, env=self.env)
        return json.loads(p.stdout)

    def log(self):
        return [tuple(json.loads(line)) for line in self.trace.read_text().splitlines()]

    def test_mixed_playlist_detached_each_video_starts_anonymous(self):
        folder = self.root / "out"
        self.bridge(action="configure", max_concurrent="1", http_connections="1")
        result = self.bridge(action="preview", source=f"https://www.youtube.com/playlist?list={PLAYLIST}",
                             _youtubeCookies=self.cookies)
        entries = result["preview"]["entries"]
        result = self.bridge(action="confirmYouTube", entries=entries, output=str(folder), _youtubeCookies=self.cookies)
        self.assertEqual(result["queued"], 3)
        for _ in range(100):
            records = [json.loads(p.read_text()) for p in (self.state/"gui/youtube").glob("*/task.json")]
            if len(records) == 3 and all(r["status"] == "complete" for r in records):
                # Workers publish "complete" before their detached Frame handoff.
                # Do not remove the job directory while the ledger is still being updated.
                ledger = frame_archive.ledger_snapshot(self.state)
                if all((frame_archive.result_for_task(r, self.state, ledger=ledger) or {}).get("ok") for r in records):
                    break
            time.sleep(.08)
        else: self.fail("Queue or isolated Frame handoff did not complete locally")
        self.assertEqual(self.log(), [(PLAYLIST,True,False), (PUBLIC,False,False),
                                     (CHALLENGE,False,False), (CHALLENGE,False,True), (SHORT,False,False)])

    def test_empty_or_unusable_grant_does_not_block_public_shorts(self):
        for grant in ([], [{"domain": ".invalid.example", "path": "/", "name": "fixture", "value":"test"}]):
            v = self.bridge(action="preview", source=f"https://www.youtube.com/shorts/{SHORT}", _youtubeCookies=grant)
            self.assertEqual(v["preview"]["kind"], "shorts")
        self.assertEqual(self.log(), [(SHORT,True,False)]*2)

    def test_expired_grant_preserves_the_challenge_without_an_authenticated_request(self):
        expired = [dict(self.cookies[0], expires=1)]
        result = self.bridge(action="preview", source=f"https://youtu.be/{CHALLENGE}", _youtubeCookies=expired)
        self.assertEqual(result["diagnostic"]["code"], "youtube_bot_verification")
        self.assertEqual(self.log(), [(CHALLENGE, True, False)])

    def test_second_challenge_exposes_final_error_and_does_not_loop(self):
        self.env["FAILURE"] = "Sign in to confirm your age"
        v = self.bridge(action="preview", source=f"https://youtu.be/{CHALLENGE}", _youtubeCookies=self.cookies)
        self.assertEqual(v["diagnostic"]["code"], "youtube_age_restricted")
        self.assertEqual(self.log(), [(CHALLENGE,True,False),(CHALLENGE,True,True)])

    def test_generic_errors_do_not_retry_with_session(self):
        for failure, code in [("HTTP Error 403: Forbidden","youtube_http_403"),
                              ("HTTP Error 429: Too Many Requests","youtube_rate_limited"),
                              ("Connection timed out","youtube_network"), ("Did not get any data blocks","youtube_no_data_blocks")]:
            self.env["FAILURE"] = failure
            result = self.bridge(action="preview", source=f"https://youtu.be/{CHALLENGE}", _youtubeCookies=self.cookies)
            self.assertEqual(result["diagnostic"]["code"],code)
        self.assertEqual(self.log(), [(CHALLENGE,True,False)]*4)
