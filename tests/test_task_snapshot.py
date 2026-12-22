"""Task rows retain their identity, file-check reason and supported actions."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gui_bridge as bridge


class TaskSnapshotTests(unittest.TestCase):
    def test_aria2_completion_requires_a_selected_regular_file_with_the_expected_length(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            selected = root / "chosen.mp4"
            selected.write_bytes(b"valid")
            files = [{"path": str(root / "skipped.mp4"), "length": "12", "selected": "false"},
                     {"path": str(selected), "length": "5", "selected": "true"}]
            value = dict(gid="a" * 16, dir=str(root), files=files, status="complete")
            self.assertEqual(bridge.bt_task(value)["path"], str(selected))
            self.assertEqual(bridge.bt_task(value)["status"], "complete")
            selected.write_bytes(b"shorter or longer")
            changed = bridge.bt_task(value)
            self.assertEqual(changed["status"], "complete")
            with self.assertRaisesRegex(RuntimeError, "无法确认文件与记录一致"):
                bridge.remove_bt(root, value["gid"], value=value, delete_files=True)
            self.assertEqual(selected.read_bytes(), b"shorter or longer")
            selected.unlink()
            self.assertEqual(bridge.bt_task(value)["status"], "complete")
            files.pop()
            self.assertEqual(bridge.bt_task(value)["status"], "complete")

    def test_snapshot_counts_one_gid_once_when_it_moves_between_rpc_lists(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            bridge.save_json(state / "aria2-gui/rpc.json", {"port": 1, "secret": "fixture"})
            gid = "b" * 16
            task = dict(gid=gid, status="active", files=[])
            def rpc(_state, method, params=None):
                return {"tellActive": [task], "tellWaiting": [], "tellStopped": [dict(task, status="error")]}[method]
            with patch.object(bridge, "rpc", side_effect=rpc):
                rows = bridge.snapshot(state)["tasks"]
                self.assertEqual([(r["id"], r["status"]) for r in rows], [(gid, "error")])

    def test_friendly_http_error_keeps_engine_response_without_credentials(self):
        value = dict(gid="e" * 16, status="error", errorCode="22", files=[],
                     errorMessage="HTTP 403 at https://example.org/movie?sig=fixture-secret")
        row = bridge.bt_task(value, {"source": "https://example.org/movie", "directory": "/tmp"})
        self.assertIn("拒绝", row["detail"])
        self.assertEqual(row["diagnostic"]["code"], "aria2_22")
        self.assertIn("HTTP 403", row["diagnostic"]["upstream"])
        self.assertNotIn("fixture-secret", str(row))

    def test_http_retry_needs_a_replayable_source_and_cleanup_has_its_own_action(self):
        value = {"gid": "c" * 16, "status": "error", "files": [{"path": "/tmp/video.mp4", "uris": [{"uri": "https://example.org/video.mp4"}]}]}
        self.assertFalse(bridge.bt_task(value)["retryAvailable"])
        self.assertTrue(bridge.bt_task(value, {"source": "https://example.org/video.mp4", "directory": "/tmp"})["retryAvailable"])
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            plan = bridge.cleanup_plan_path(state, "bt", value["gid"])
            bridge.save_json(plan, {"records": [], "task": bridge.bt_task(value)})
            task, = bridge.snapshot(state)["tasks"]
            self.assertTrue(task["pendingCleanup"])
            self.assertFalse(task["retryAvailable"])
