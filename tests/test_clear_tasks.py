"""Dispatch a user-confirmed selection through the native JSON bridge."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gui_bridge as bridge


def row(backend, identifier, status):
    return dict(backend=backend, id=identifier, status=status)


class ClearTasksTests(unittest.TestCase):
    def test_whole_selection_is_validated_before_any_removal(self):
        valid = row('youtube', 'a' * 64, 'error')
        for invalid in (row('bt', 'all', 'error'), row('unknown', 'a' * 32, 'complete'),
                        row('youtube', 'a' * 64, 'active'), dict(backend='bt', id='a' * 16)):
            with self.subTest(invalid=invalid), tempfile.TemporaryDirectory() as tmp, \
                 patch.object(bridge.youtube_queue, 'clear_tasks') as clear, patch.object(bridge, 'rpc') as rpc:
                with self.assertRaises(ValueError):
                    bridge.handle(Path(tmp), {'action': 'clearTasks', 'tasks': [valid, invalid]})
                clear.assert_not_called()
                rpc.assert_not_called()

    def test_mixed_backends_clear_only_confirmed_records_and_keep_payloads(self):
        bt_gid, ed_hash, video_key = 'a' * 16, 'b' * 32, 'c' * 64
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / 'state'
            file = Path(tmp) / 'keep.mp4'
            file.write_bytes(b'keep')
            job = state / 'gui/youtube' / video_key
            job.mkdir(parents=True)
            job.joinpath('task.json').write_text(json.dumps(dict(id=video_key, status='error', detail='fixture',
                  directory=str(file.parent), stage=str(Path(tmp) / 'missing-stage'))))
            def ec(_state, command):
                return '' if command == 'show dl' else f'> {ed_hash} {file}'
            def rpc(_state, method, params=None):
                if method == 'tellStatus':
                    return dict(gid=bt_gid, status='complete', files=[dict(path=str(file), length='4')])
                if method in ('removeDownloadResult', 'saveSession'):
                    return 'OK'
                self.fail('unexpected RPC ' + method)
            selections = [row('ed2k', ed_hash, 'complete'), row('youtube', video_key, 'error'),
                          row('bt', bt_gid, 'complete'), row('bt', bt_gid.upper(), 'complete')]
            with patch.object(bridge.engine, 'ec', side_effect=ec), patch.object(bridge, 'rpc', side_effect=rpc), \
                 patch.object(bridge.file_actions, 'trash_records', side_effect=AssertionError('trash')):
                result = bridge.handle(state, {'action': 'clearTasks', 'tasks': selections, 'delete_files': 'true'})
            self.assertEqual((result['cleared'], result['skipped'], result['failed']), (3, 0, 0))
            self.assertIn(ed_hash, json.loads((state / 'gui/hidden-completed.json').read_text()))
            self.assertFalse(job.exists())
            self.assertEqual(file.read_bytes(), b'keep')

    def test_changed_missing_and_failed_engine_rows_are_reported_independently(self):
        changed, missing, refused, gone = (ch * 16 for ch in 'abcd')
        def rpc(_state, method, params=None):
            if method == 'tellStatus':
                gid, = params
                if gid == changed:
                    return dict(gid=gid, status='active', downloadSpeed='1234')
                if gid == missing:
                    raise bridge.RPCError(method, 1, f'GID {gid} is not found')
                if gid == refused:
                    raise RuntimeError('fixture control failure')
                return dict(gid=gid, status='error')
            if method == 'removeDownloadResult':
                self.assertEqual(params, [gone])
            else:
                self.assertEqual(method, 'saveSession')
            return 'OK'
        with tempfile.TemporaryDirectory() as tmp, patch.object(bridge, 'rpc', side_effect=rpc):
            result = bridge.handle(Path(tmp), {'action': 'clearTasks',
                    'tasks': [row('bt', gid, 'error') for gid in (changed, missing, refused, gone)]})
        self.assertEqual((result['cleared'], result['skipped'], result['failed']), (1, 2, 1))
        self.assertIn('fixture control failure', result['errors'][0])
