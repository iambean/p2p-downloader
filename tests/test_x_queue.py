import json
from pathlib import Path
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

import x_transfer
import youtube_queue
import engine


class _MediaHandler(BaseHTTPRequestHandler):
    payload = b'x-media-fixture-' * 4096

    def do_GET(self):
        start = 0
        value = self.headers.get('Range', '')
        if value.startswith('bytes=') and value.endswith('-'):
            start = int(value[6:-1])
        data = self.payload[start:]
        self.send_response(206 if start else 200)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Content-Range', f'bytes {start}-{len(self.payload) - 1}/{len(self.payload)}')
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        return


class XQueueTests(unittest.TestCase):
    def test_confirmed_x_job_uses_shared_queue_root_and_platform_marker(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / 'state'
            output = Path(directory) / 'media'
            entry = {'id': '123456', 'source': 'https://x.com/u/status/123',
                     'media_url': 'https://video.twimg.com/media.mp4', 'title': 'X clip',
                     'metadata': {'provider': 'fxtwitter'}}
            with patch.object(youtube_queue, '_schedule_locked', return_value={}):
                result = youtube_queue.add_confirmed(state, [entry], str(output), platform='x')
            self.assertEqual(result['queued'], 1)
            rows = list((state / 'gui/youtube').glob('*/task.json'))
            self.assertEqual(len(rows), 1)
            record = json.loads(rows[0].read_text())
            self.assertEqual(record['backend'], 'youtube')
            self.assertEqual(record['platform'], 'x')
            self.assertEqual(record['transferProtocol'], 'X')
            self.assertEqual(record['mediaURL'], entry['media_url'])
            self.assertEqual(record['sourceMetadata']['provider'], 'fxtwitter')
            task, = youtube_queue.tasks(state)
            self.assertEqual(task['downloadAddress'], entry['source'])

    def test_x_transfer_resumes_confirmed_cdn_url(self):
        server = ThreadingHTTPServer(('127.0.0.1', 0), _MediaHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as directory:
                stage = Path(directory) / '.mora-youtube-test'
                stage.mkdir()
                record = {'mediaURL': f'http://127.0.0.1:{server.server_port}/media.mp4', 'name': 'X clip.mp4'}
                events = []
                result = x_transfer.run(record, stage, on_event=events.append,
                                         pause_file=Path(directory) / 'pause', verify=False,
                                         allow_hosts={'127.0.0.1'})
                self.assertEqual(Path(result['path']).read_bytes(), _MediaHandler.payload)
                self.assertTrue(events)
                self.assertEqual(events[-1]['completedBytes'], len(_MediaHandler.payload))
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)

    def test_x_and_youtube_waiters_ignore_the_youtube_verification_hold_separately(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / 'state'
            output = Path(directory) / 'media'
            output.mkdir(parents=True)
            yt_entry = {'id': 'A' * 11, 'source': 'https://www.youtube.com/watch?v=' + 'A' * 11,
                        'name': 'YouTube'}
            x_entry = {'id': '12345678901234567890', 'source': 'https://x.com/u/status/123',
                       'media_url': 'https://video.twimg.com/media.mp4', 'title': 'X'}
            with (
                patch.object(youtube_queue.youtube_download, 'find_executable', return_value='/tmp/yt-dlp'),
                patch.object(youtube_queue, '_schedule_locked', return_value={}),
            ):
                youtube_queue.add_confirmed(state, [yt_entry], str(output))
                youtube_queue.add_confirmed(state, [x_entry], str(output), platform='x')
            youtube_queue._write_hold(state, {'active': True, 'code': youtube_queue.BOT_CODE})
            launched = []
            with patch.object(youtube_queue, 'launch', side_effect=lambda job, record: launched.append(record['platform'])):
                with youtube_queue._queue_lock(state):
                    youtube_queue._schedule_locked(state)
            self.assertEqual(launched, ['x'])
            rows = youtube_queue.tasks(state)
            self.assertEqual({row['platform'] for row in rows}, {'youtube', 'x'})
            self.assertTrue(all(not row.get('verificationHeld') for row in rows if row['platform'] == 'x'))

    def test_x_publish_accepts_long_media_id_and_preserves_collision(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            stage = root / 'stage'
            out = root / 'out'
            stage.mkdir(); out.mkdir()
            source = stage / 'X clip.mp4'
            source.write_bytes(b'x')
            long_id = '12345678901234567890'
            first = youtube_queue.publish(source, out, long_id, platform='x')
            self.assertEqual(first.name, 'X clip.mp4')
            source.write_bytes(b'y')
            second = youtube_queue.publish(source, out, long_id, platform='x')
            self.assertEqual(second.name, f'X clip [{long_id}].mp4')
            self.assertEqual(first.read_bytes(), b'x')
            self.assertEqual(second.read_bytes(), b'y')

    def test_x_reconfirmation_refreshes_expired_media_url_without_new_task(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / 'state'
            output = Path(directory) / 'media'
            entry = {'id': '99887766554433221100', 'source': 'https://x.com/u/status/123',
                     'media_url': 'https://video.twimg.com/expired.mp4', 'title': 'Old title'}
            with patch.object(youtube_queue, '_schedule_locked', return_value={}):
                youtube_queue.add_confirmed(state, [entry], str(output), platform='x')
                job_file = next((state / 'gui/youtube').glob('*/task.json'))
                record = json.loads(job_file.read_text())
                record.update(status='error', detail='媒体直链已过期。')
                job_file.write_text(json.dumps(record), encoding='utf-8')
                refreshed = dict(entry, media_url='https://video.twimg.com/refreshed.mp4', title='New title',
                                 metadata={'provider': 'fxtwitter', 'post_title': 'New title'})
                youtube_queue.add_confirmed(state, [refreshed], str(output), platform='x')
            records = list((state / 'gui/youtube').glob('*/task.json'))
            self.assertEqual(len(records), 1)
            updated = json.loads(records[0].read_text())
            self.assertEqual(updated['mediaURL'], refreshed['media_url'])
            self.assertEqual(updated['sourceTitle'], 'New title')

