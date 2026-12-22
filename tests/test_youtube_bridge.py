"""Real detached YouTube queue tests driven by a local yt-dlp stand-in."""
import hashlib
import os
from pathlib import Path
import stat
import tempfile
import time
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gui_bridge as bridge
import youtube_queue
import youtube_download


SOURCE = 'https://www.youtube.com/watch?v=jNQXAC9IVRw'
VIDEO_ID = 'jNQXAC9IVRw'


# The queue invokes youtube_download.run in a detached process. This fixture
# speaks the progress protocol used by yt-dlp, writes deterministic output,
# and supports long-running, one-shot failure, and collision cases.
FAKE_YTDLP = r'''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys
import time

if '--dump-single-json' in sys.argv:
    print(json.dumps({'id': 'jNQXAC9IVRw', 'title': 'Fixture video'}), flush=True)
    raise SystemExit(0)

sleep_for = os.environ.get('FAKE_YTDLP_SLEEP')
if sleep_for:
    time.sleep(float(sleep_for))

template = sys.argv[sys.argv.index('--output') + 1].replace('%%', '%')
target = Path(template.replace('%(title).150B', 'Fixture video')
                    .replace('%(id)s', 'jNQXAC9IVRw')
                    .replace('%(ext)s', 'mp4'))
target.parent.mkdir(parents=True, exist_ok=True)

fail_once = os.environ.get('FAKE_YTDLP_FAIL_ONCE')
if fail_once and Path(fail_once).exists():
    Path(fail_once).unlink()
    print('ERROR: transient fixture failure', flush=True)
    raise SystemExit(1)

if target.exists():
    print('ERROR: file already exists', flush=True)
    raise SystemExit(1)

print('MORA_PROGRESS' + chr(9) + '0' + chr(9) + '12' + chr(9) + '12' + chr(9) + '1.00MiB/s' + chr(9) + '0.0%' + chr(9) + '00:01', flush=True)
target.write_bytes(b'fixture video')
print('MORA_OUTPUT' + chr(9) + str(target) + chr(9) + 'jNQXAC9IVRw' + chr(9) + 'Fixture video' + chr(9) + 'mp4', flush=True)
print('MORA_PROGRESS' + chr(9) + '12' + chr(9) + '12' + chr(9) + '12' + chr(9) + 'NA' + chr(9) + '100.0%' + chr(9) + 'NA', flush=True)
'''


from tests.frame_fixture import isolate_frame as setUpModule

class YouTubeBridgeTests(unittest.TestCase):
    def fake_backend(self, root, *, sleep=None, fail_once=False):
        executable = root / 'yt-dlp'
        executable.write_text(FAKE_YTDLP)
        executable.chmod(executable.stat().st_mode | stat.S_IXUSR)
        values = {'P2P_YTDLP_BIN': str(executable)}
        if sleep is not None:
            values['FAKE_YTDLP_SLEEP'] = str(sleep)
        if fail_once:
            marker = root / 'fail-once'
            marker.touch()
            values['FAKE_YTDLP_FAIL_ONCE'] = str(marker)
        return patch.dict(os.environ, values, clear=False)

    @staticmethod
    def classified():
        return {'protocol': 'youtube', 'backend': 'youtube', 'source': SOURCE,
                'id': VIDEO_ID, 'name': '', 'size': 0}

    @staticmethod
    def wait_for(predicate, timeout=8):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            result = predicate()
            if result:
                return result
            time.sleep(0.05)
        return predicate()

    @staticmethod
    def task(state, status=None):
        tasks = bridge.snapshot(state)['tasks']
        if status is None:
            return tasks[0] if tasks else None
        return next((task for task in tasks if task['status'] == status), None)

    def add(self, state, destination, source=SOURCE):
        with patch.object(bridge.engine, 'classify', return_value=self.classified()):
            return bridge.handle(state, {'action': 'add', 'source': source, 'output': str(destination)})

    def test_detached_job_selected_destination_and_duplicate_identity(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp), sleep=2):
            root = Path(tmp)
            state, destination = root / 'state', root / 'videos'
            self.assertIn('加入', self.add(state, destination)['message'])
            active = self.wait_for(lambda: self.task(state, 'active'))
            self.assertIsNotNone(active)
            self.assertRegex(active['id'], r'^[0-9a-f]{64}$')
            self.assertEqual(Path(active['path']), destination.resolve())
            duplicate = self.add(state, destination)
            self.assertIn('已在下载列表', duplicate['message'])
            completed = self.wait_for(lambda: self.task(state, 'complete'))
            self.assertIsNotNone(completed)
            self.assertTrue(Path(completed['path']).is_file())
            self.assertEqual(Path(completed['path']).parent, destination.resolve())

            expected = hashlib.sha256((VIDEO_ID + '\n' + str(destination.resolve())).encode()).hexdigest()
            self.assertEqual(completed['id'], expected)

    def test_pause_resume_and_remove_active_task(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp), sleep=30):
            root = Path(tmp)
            state, destination = root / 'state', root / 'videos'
            self.add(state, destination)
            active = self.wait_for(lambda: self.task(state, 'active'))
            self.assertIsNotNone(active)
            task_id = active['id']
            paused = bridge.handle(state, {'action': 'pause', 'backend': 'youtube', 'id': task_id})
            self.assertIn('暂停', paused['message'])
            self.assertEqual(self.task(state)['status'], 'paused')
            resumed = bridge.handle(state, {'action': 'resume', 'backend': 'youtube', 'id': task_id})
            self.assertIn('恢复', resumed['message'])
            self.assertEqual(self.task(state)['status'], 'active')
            bridge.handle(state, {'action': 'remove', 'backend': 'youtube', 'id': task_id,
                                  'delete_files': 'false'})
            self.assertEqual(bridge.snapshot(state)['tasks'], [])

    def test_non_overwrite_collision_uses_a_new_name_and_preserves_original(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp)):
            root = Path(tmp)
            state, destination = root / 'state', root / 'videos'
            destination.mkdir()
            target = destination / f'Fixture video [{VIDEO_ID}].mp4'
            target.write_bytes(b'original bytes')
            self.add(state, destination)
            completed = self.wait_for(lambda: self.task(state, 'complete'))
            self.assertIsNotNone(completed)
            self.assertEqual(target.read_bytes(), b'original bytes')
            self.assertEqual(Path(completed['path']).name, 'Fixture video.mp4')
            self.assertEqual(Path(completed['path']).read_bytes(), b'fixture video')

    def test_new_filename_adds_video_id_only_when_title_is_occupied(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            destination = root / 'videos'
            destination.mkdir()
            source = root / f'Fixture video [{VIDEO_ID}].mp4'
            for payload, expected in (
                (b'first', 'Fixture video.mp4'),
                (b'second', f'Fixture video [{VIDEO_ID}].mp4'),
                (b'third', f'Fixture video [{VIDEO_ID}] (1).mp4'),
            ):
                source.write_bytes(payload)
                target = youtube_queue.publish(source, destination, VIDEO_ID)
                self.assertEqual(target.name, expected)
                self.assertEqual(target.read_bytes(), payload)
            self.assertEqual((destination / 'Fixture video.mp4').read_bytes(), b'first')
            self.assertEqual((destination / f'Fixture video [{VIDEO_ID}].mp4').read_bytes(), b'second')

    def test_concurrent_same_title_keeps_each_video_and_orphan_finder_metadata(self):
        from concurrent.futures import ThreadPoolExecutor
        from threading import Barrier

        with tempfile.TemporaryDirectory() as tmp:
            destination = Path(tmp) / "target"
            destination.mkdir()
            ids = [VIDEO_ID, "abcdefghijk"]
            barrier = Barrier(len(ids))
            def finish(identifier):
                source = Path(tmp) / f"Title [{identifier}].mp4"
                source.write_bytes(identifier.encode())
                barrier.wait(timeout=5)
                return youtube_queue.publish(source, destination, identifier)
            with ThreadPoolExecutor(max_workers=2) as pool:
                results = list(pool.map(finish, ids))
            self.assertEqual(sum(f.name == "Title.mp4" for f in results), 1)
            for identifier, path in zip(ids, results):
                self.assertIn(path.name, ["Title.mp4", f"Title [{identifier}].mp4"])
                self.assertEqual(path.read_bytes(), identifier.encode())

            sidecar = destination / "._Another.mp4"
            sidecar.write_bytes(b"existing Finder metadata")
            source = Path(tmp) / f"Another [{VIDEO_ID}].mp4"
            source.write_bytes(b"video")
            self.assertEqual(youtube_queue.publish(source, destination, VIDEO_ID).name, source.name)
            self.assertEqual(sidecar.read_bytes(), b"existing Finder metadata")

    def test_only_the_appended_staging_id_is_stripped(self):
        source = Path(f'A title [{VIDEO_ID}] [{VIDEO_ID}].mp4')
        self.assertEqual(next(youtube_queue.publication_names(source, VIDEO_ID)), f'A title [{VIDEO_ID}].mp4')
        with patch.object(youtube_download, "find_executable", return_value="/fixture/yt-dlp"):
            template = youtube_download._build_command(SOURCE)
        self.assertEqual(template[template.index('--output') + 1], '%(title).150B [%(id)s].%(ext)s')

    def test_finished_remove_keeps_output_file(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp)):
            root = Path(tmp)
            state, destination = root / 'state', root / 'videos'
            self.add(state, destination)
            completed = self.wait_for(lambda: self.task(state, 'complete'))
            self.assertIsNotNone(completed)
            output = Path(completed['path'])
            bridge.handle(state, {'action': 'remove', 'backend': 'youtube', 'id': completed['id'],
                                  'delete_files': 'false'})
            self.assertTrue(output.is_file())
            self.assertEqual(bridge.snapshot(state)['tasks'], [])

    def test_failed_task_can_retry_and_finished_path_loss_keeps_history(self):
        with tempfile.TemporaryDirectory() as tmp, self.fake_backend(Path(tmp), fail_once=True):
            root = Path(tmp)
            state, destination = root / 'state', root / 'videos'
            self.add(state, destination)
            failed = self.wait_for(lambda: self.task(state, 'error'))
            self.assertIsNotNone(failed)
            task_id = failed['id']
            retried = bridge.handle(state, {'action': 'retry', 'backend': 'youtube', 'id': task_id})
            self.assertRegex(retried['message'], r'恢复|重新')
            completed = self.wait_for(lambda: self.task(state, 'complete'))
            self.assertIsNotNone(completed)
            output = Path(completed['path'])
            output.unlink()
            observed = self.wait_for(lambda: self.task(state, 'complete'))
            self.assertIsNotNone(observed)

    def test_control_rejects_untrusted_task_id(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ValueError):
                bridge.handle(Path(tmp), {'action': 'pause', 'backend': 'youtube', 'id': 'bad\ncommand'})


if __name__ == '__main__':
    unittest.main()
