"""Exercise account handoff across actual detached workers with offline media."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import youtube_download

EXTRACTOR = r'''#!/usr/bin/env python3
from pathlib import Path
from urllib.parse import urlsplit,parse_qs
import json,os,shutil,sys,time
args=sys.argv[1:]
vid=parse_qs(urlsplit(args[-1]).query)['v'][0]
mode='anonymous'
if '--cookies' in args:
    jar=Path(args[args.index('--cookies')+1]).read_bytes()
    mode='new' if b'fixture-new' in jar else 'old'
out=args[args.index('--output')+1]
probe=Path(out).name=='probe.%(ext)s'
with open(os.environ['TRACE'],'a') as stream:
    print(json.dumps([vid,'probe' if probe else 'fetch',mode]),file=stream)
if mode=='anonymous':
    print('ERROR: Sign in to watch this video',flush=True);sys.exit(1)
if probe:
    if mode!='new':sys.exit(1)
    shutil.copyfile(os.environ['FIXTURE'],out.replace('%(ext)s','mp4'));sys.exit(0)
if mode=='old':
    print('MORA_PROGRESS\t4\t20\t20\tNA\t20%\tNA',flush=True)
    time.sleep(15);sys.exit(1)
target=Path(f'Video [{vid}].mp4')
shutil.copyfile(os.environ['FIXTURE'],target)
print('MORA_OUTPUT\t'+json.dumps(target.name)+'\t'+vid+'\tVideo\tmp4',flush=True)
'''

from tests.frame_fixture import isolate_frame as setUpModule

class AccountSwitchHandoffTests(unittest.TestCase):
    @unittest.skipUnless(youtube_download._find_ffprobe() and youtube_download._find_ffmpeg(), 'local FFmpeg fixture')
    def test_two_running_workers_and_next_video_switch_through_packaged_bridge(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state, dest = root / "state", root / "videos"
            fake, trace, sample = root / "yt-dlp", root / "trace", root / "sample.mp4"
            fake.write_text(EXTRACTOR)
            fake.chmod(0o700)
            subprocess.run([youtube_download._find_ffmpeg(), "-nostdin", "-v", "error", "-f", "lavfi",
                            "-i", "color=c=blue:s=16x16:r=2", "-frames:v", "2", "-c:v", "mpeg4", str(sample)], check=True)
            env = dict(os.environ, P2P_YTDLP_BIN=str(fake), TRACE=str(trace), FIXTURE=str(sample),
                       PYTHONDONTWRITEBYTECODE="1")
            env.pop("MORA_YOUTUBE_SESSION_FD", None)
            def call(**request):
                p = subprocess.run([sys.executable, "-B", str(ROOT / "gui_bridge.py"), "--state-dir", str(state)],
                                   input=json.dumps(request), text=True, capture_output=True, env=env, timeout=35)
                response = json.loads(p.stdout)
                self.assertNotIn("error", response)
                return response
            def cookies(which):
                return [dict(domain=".youtube.com",path="/",name="SID",value="fixture-"+which,secure=True)]
            def records():
                return [json.loads(path.read_text()) for path in (state / "gui/youtube").glob("*/task.json")]
            ids = ["abcdefghijk","01234567890","ABCDEFGHIJK"]
            old = call(action="youtubeEnable")
            call(action="confirmYouTube", entries=[dict(id=i,title=i) for i in ids], output=str(dest),
                 _youtubeCookies=cookies("old"))
            for _ in range(120):
                if trace.exists() and trace.read_text().count('"old"') == 2: break
                time.sleep(.05)
            else: self.fail("Two isolated workers did not enter their old authenticated attempts.")
            original = next(r for r in records() if r["video_id"] == ids[0])
            result = call(action="youtubeSwitchAccount", id=original["id"], profileID=str(uuid.uuid4()),
                          expectedGeneration=old["generation"], expectedEpoch=old["epoch"],
                          _youtubeCookies=cookies("new"))
            self.assertTrue(result["switched"])
            self.assertEqual(result["failed"],0)
            for _ in range(200):
                if all(r["status"]=="complete" for r in records()):break
                time.sleep(.05)
            else: self.fail("The switched queue did not complete with the new grant.")
            attempts = [json.loads(x) for x in trace.read_text().splitlines()]
            n = attempts.index([ids[0],"probe","new"])
            for i in ids:
                self.assertEqual([mode for v,stage,mode in attempts[n+1:] if v==i and stage=="fetch"],["anonymous","new"])
            self.assertEqual(len(list(dest.glob("*.mp4"))),3)
