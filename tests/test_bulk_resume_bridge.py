"""Frozen bulk-resume bridge requests for all supported download engines."""

import configparser
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gui_bridge


YT_ID = "a" * 64
BT_ID = "b" * 16
ED2K_ID = "c" * 32


class BulkResumeBridgeTests(unittest.TestCase):
    def target(self, backend, identifier, status="paused"):
        return {"backend": backend, "id": identifier, "status": status}

    def test_validation_rejects_non_paused_status_and_conflicting_ids(self):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp)
            with self.assertRaisesRegex(ValueError, "暂停或可重试"):
                gui_bridge.handle(state, {
                    "action": "resumePaused",
                    "tasks": [self.target("youtube", YT_ID, "active")],
                })
            with self.assertRaisesRegex(ValueError, "无效"):
                gui_bridge.handle(state, {
                    "action": "resumePaused",
                    "tasks": [self.target("youtube", YT_ID), self.target("youtube", YT_ID, "error")],
                })

    def test_youtube_queue_is_called_once_and_response_counts_are_preserved(self):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp)
            request = {
                "action": "resumePaused",
                "tasks": [self.target("youtube", YT_ID), self.target("youtube", "d" * 64)],
            }
            response = {"queued": 1, "skipped": 1, "failed": 0,
                        "errors": ["d：目录不可用"], "message": "fixture"}
            with patch.object(gui_bridge.youtube_queue, "enqueue_paused", return_value=response) as resume:
                result = gui_bridge.handle(state, request)
            resume.assert_called_once_with(state, [YT_ID, "d" * 64], expected_statuses={YT_ID: "paused", "d" * 64: "paused"})
            self.assertEqual(result["queued"], 1)
            self.assertEqual(result["skipped"], 1)
            self.assertEqual(result["errors"], response["errors"])

    def test_bt_paused_task_is_resumed_once_and_stale_active_is_skipped(self):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp)
            paused = {"gid": BT_ID, "status": "paused", "dir": str(state),
                      "files": [{"path": str(state / "file.bin"), "length": 10, "selected": "true"}],
                      "totalLength": 10, "completedLength": 2}
            with patch.object(gui_bridge, "rpc", return_value=paused), \
                 patch.object(gui_bridge, "control_bt", return_value="已恢复") as control:
                result = gui_bridge.handle(state, {
                    "action": "resumePaused",
                    "tasks": [self.target("bt", BT_ID)],
                })
            control.assert_called_once_with(state, BT_ID, "resume")
            self.assertEqual(result["queued"], 1)

            active = dict(paused, status="active")
            with patch.object(gui_bridge, "rpc", return_value=active), \
                 patch.object(gui_bridge, "control_bt") as stale_control:
                result = gui_bridge.handle(state, {
                    "action": "resumePaused",
                    "tasks": [self.target("bt", BT_ID)],
                })
            stale_control.assert_not_called()
            self.assertEqual(result["queued"], 0)
            self.assertEqual(result["skipped"], 1)

    def test_incomplete_file_cleanup_does_not_resume_engine(self):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp)
            plan = gui_bridge.cleanup_plan_path(state, "bt", BT_ID)
            gui_bridge.save_json(plan, {"task": self.target("bt", BT_ID), "records": []})
            with patch.object(gui_bridge, "rpc") as rpc:
                result = gui_bridge.handle(state, {"action":"resumePaused", "tasks":[self.target("bt", BT_ID)]})
            self.assertEqual((result["queued"], result["skipped"]), (0, 1))
            rpc.assert_not_called()

    def test_ed2k_resume_checks_directory_and_client_ack(self):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp)
            config = configparser.ConfigParser()
            config.read_dict({"eMule": {"IncomingDir": str(state)}})
            calls = []

            def ec(_state, command):
                calls.append(command)
                return "Operation was successful" if command.startswith("resume ") else "queue"

            with patch.object(gui_bridge.cli, "config", return_value=config), \
                 patch.object(gui_bridge.engine, "ec", side_effect=ec), \
                 patch.object(gui_bridge.engine, "existing_output_dir", return_value=state), \
                 patch.object(gui_bridge, "parse_queue", return_value=[{"id": ED2K_ID, "status": "paused"}]):
                result = gui_bridge.handle(state, {
                    "action": "resumePaused",
                    "tasks": [self.target("ed2k", ED2K_ID)],
                })
            self.assertEqual(result["queued"], 1)
            self.assertEqual(calls, ["show dl", "resume " + ED2K_ID])

    def test_mixed_batch_reports_one_failure_without_repeating_successful_controls(self):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp)
            paused = {"gid": BT_ID, "status": "paused", "dir": str(state), "files": [],
                      "totalLength": 0, "completedLength": 0}
            with patch.object(gui_bridge.youtube_queue, "enqueue_paused",
                              return_value={"queued": 1, "skipped": 0, "failed": 0, "errors": []}), \
                 patch.object(gui_bridge, "rpc", return_value=paused), \
                 patch.object(gui_bridge, "control_bt", side_effect=RuntimeError("engine unavailable")):
                result = gui_bridge.handle(state, {
                    "action": "resumePaused",
                    "tasks": [self.target("youtube", YT_ID), self.target("bt", BT_ID)],
                })
            self.assertEqual(result["queued"], 1)
            self.assertEqual(result["failed"], 1)
            self.assertIn(BT_ID[-8:], result["errors"][0])


if __name__ == "__main__":
    unittest.main()
