"""A saved BT cleanup plan must remain actionable while aria2 is stopped."""
import socket
import tempfile
import unittest
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gui_bridge as bridge


class OfflineRemovalTests(unittest.TestCase):
    gid = '60cbd7147c1f4ca2'

    def fixture(self, state, directory, *, wrong_device=False):
        file = directory / 'video.mp4'
        device = state.stat().st_dev + int(wrong_device)
        records = [{'root': str(directory), 'path': str(file), 'device': device}]
        plan = bridge.cleanup_plan_path(state, 'bt', self.gid)
        bridge.save_json(plan, {'records': records, 'task': bridge.task(self.gid, 'old', 'bt', 'error')})
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        bridge.save_json(state / 'aria2-gui/rpc.json', {'port': port, 'secret': 'fixture'})
        session = state / 'aria2-gui/session.txt'
        other = b'/some/other.torrent\n gid=1111111111111111\n dir=/keep\n'
        session.write_bytes(other + b'/gone.torrent\n gid=' + self.gid.encode() + b'\n dir=/gone\n')
        return plan, session, other

    def remove(self, state, files):
        return bridge.handle(state, {'action': 'remove', 'backend': 'bt', 'id': self.gid,
                                     'delete_files': 'true' if files else 'false'})

    def test_missing_directory_on_same_disk_finishes_historical_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            plan, session, other = self.fixture(state, state / 'old-download-folder')
            self.assertEqual(bridge.snapshot(state)['tasks'][0]['id'], self.gid)
            self.assertIn('没有可定位的文件', self.remove(state, True)['message'])
            self.assertFalse(plan.exists())
            self.assertEqual(bridge.snapshot(state)['tasks'], [])
            self.assertEqual(session.read_bytes(), other)

    def test_missing_disk_retains_cleanup_but_allows_remove_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            plan, session, other = self.fixture(state, state / 'gone', wrong_device=True)
            with self.assertRaisesRegex(RuntimeError, '磁盘|目录'):
                self.remove(state, True)
            self.assertTrue(plan.exists())
            self.remove(state, False)
            self.assertFalse(plan.exists())
            self.assertEqual(session.read_bytes(), other)

    def test_offline_engine_does_not_trash_files_that_other_saved_tasks_could_use(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            directory = state / 'videos'
            directory.mkdir()
            target = directory / 'video.mp4'
            target.write_bytes(b'keep')
            plan, session, other = self.fixture(state, directory)
            original_session = session.read_bytes()
            with self.assertRaisesRegex(RuntimeError, '检查文件占用'):
                self.remove(state, True)
            self.assertTrue(plan.is_file())
            self.assertEqual(session.read_bytes(), original_session)
            self.remove(state, False)
            self.assertEqual(target.read_bytes(), b'keep')
            self.assertEqual(session.read_bytes(), other)


if __name__ == '__main__':
    unittest.main()
