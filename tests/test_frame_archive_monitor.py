import json
import os
from pathlib import Path
import shlex
import sys
import tempfile
import unittest
from unittest.mock import patch

import frame_archive
import frame_archive_monitor
import gui_bridge


def success_command():
    script = "import json,sys; json.loads(sys.stdin.read()); print(json.dumps({'ok':True,'result':{'status':'registered','asset':{'id':'asset'}}}))"
    return shlex.join([sys.executable, "-c", script])


class FrameArchiveMonitorTests(unittest.TestCase):
    def test_snapshot_queues_completion_without_waiting_for_frame(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "state"
            media = root / "clip.mp4"
            media.write_bytes(b"fixture")
            task = {"backend": "bt", "id": "clip", "status": "active", "path": str(media),
                    "completedFiles": [{"path": str(media), "bytes": 7}]}
            gui_bridge._archive_completion_transitions(state, {"tasks": [task]})
            completed = {**task, "status": "complete"}
            with patch.object(frame_archive, "archive_task_files", return_value={"ok": True, "status": "archived"}) as archive, \
                    patch.object(frame_archive, "ensure_monitor_started"):
                result = gui_bridge._archive_completion_transitions(state, {"tasks": [completed]})
                archive.assert_not_called()
            self.assertEqual(result["tasks"][0]["frameArchive"]["status"], "pending")
            with patch.dict(os.environ, {"MORA_FRAME_ARCHIVE_COMMAND": success_command()}):
                archived = frame_archive_monitor.poll_once(state)
            self.assertEqual(archived["archived"], 1)

    def test_monitor_archives_only_explicit_bt_files_and_follows_children(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "state"
            first, second = root / "one.mp4", root / "two.mp4"
            first.write_bytes(b"one")
            second.write_bytes(b"two")
            frame_archive.register_intent(state, {
                "backend": "bt", "id": "gid-1", "source": "magnet:?xt=urn:btih:fixture",
                "name": "Fixture", "status": "waiting",
            })

            def rpc(_state, method, params):
                if params == ["gid-1"]:
                    return {"status": "active", "followedBy": ["child-1"], "files": []}
                return {"status": "complete", "files": [
                    {"selected": "true", "path": str(first), "length": "3"},
                    {"selected": "true", "path": str(second), "length": "3"},
                ]}

            with patch.dict(os.environ, {"MORA_FRAME_ARCHIVE_COMMAND": success_command()}):
                result = frame_archive_monitor.poll_once(state, rpc_fn=rpc)
            self.assertEqual((result["completed"], result["archived"]), (1, 1))
            intent = frame_archive.ledger_snapshot(state)["intents"]["bt:gid-1"]
            self.assertEqual(intent["status"], "archived")

    def test_active_payload_is_not_published_or_timed_out_as_idle(self):
        with tempfile.TemporaryDirectory() as tmp:
            state=Path(tmp)/"state"
            frame_archive.register_intent(state, {"backend":"bt","id":"parent"})
            def rpc(_state, _method, params):
                if params==["parent"]:
                    return {"status":"complete","followedBy":["child"],"files":[]}
                return {"status":"active","files":[]}
            result=frame_archive_monitor.poll_once(state,rpc_fn=rpc)
            self.assertEqual(result["running"],1)
            self.assertEqual(result["completed"],0)

    def test_empty_monitor_pass_does_not_create_state_or_scan_history(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            result = frame_archive_monitor.poll_once(state, rpc_fn=lambda *_: self.fail("RPC should not run"))
            self.assertEqual(result["pending"], 0)
            self.assertFalse(state.exists())


if __name__ == "__main__":
    unittest.main()
