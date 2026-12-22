"""Structured YouTube diagnostics survive worker and bridge boundaries."""

import contextlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gui_bridge
import youtube_download
import youtube_queue


VIDEO = "jNQXAC9IVRw"
SOURCE = "https://www.youtube.com/watch?v=" + VIDEO


from tests.frame_fixture import isolate_frame as setUpModule

class DiagnosticTransportTests(unittest.TestCase):
    def test_old_ambiguous_summary_is_identified_without_fabricating_raw_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            path = state / "gui/youtube/example/task.json"
            path.parent.mkdir(parents=True)
            old = {"id": "example", "status": "error", "detail": "此视频需要登录或年龄验证，当前无法下载。"}
            path.write_text(json.dumps(old))
            row, = youtube_queue.tasks(state)
            self.assertIn("未记录具体类型", row["detail"])
            self.assertNotIn("diagnostic", row)
            self.assertEqual(json.loads(path.read_text()), old)

    def test_no_data_blocks_explanation_keeps_original_diagnostic_and_transfer_reading(self):
        raw = "ERROR: Did not get any data blocks"
        fresh = youtube_download._friendly_error(raw, 1)
        self.assertEqual(fresh.diagnostic["code"], "youtube_no_data_blocks")
        self.assertEqual(fresh.diagnostic["upstream"], raw)
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            job = state / "gui/youtube/fixture"
            job.mkdir(parents=True)
            record = dict(id="fixture", status="error", progress=100, detail=raw,
                          diagnostic={"code": "youtube_extractor_failed", "upstream": raw, "stage": "download"})
            (job / "task.json").write_text(json.dumps(record))
            row, = youtube_queue.tasks(state)
            self.assertEqual(row["detail"], str(fresh))
            self.assertEqual(row["diagnostic"], record["diagnostic"])
            self.assertEqual(json.loads((job / "task.json").read_text()), record)

    def test_finder_reveals_retained_mp4_without_publishing_a_failed_download(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dest = root / "videos"
            dest.mkdir()
            state = root / "state"
            entry, = youtube_queue._validated_entries([{"id": VIDEO, "title": "Fixture"}])
            job, rec = youtube_queue._new_record(state, entry, dest)
            rec.update(status="error", detail="YouTube 下载失败：Did not get any data blocks")
            youtube_queue.save(job, rec)
            stage = Path(rec["stage"])
            candidate = stage / f"Fixture [{VIDEO}].mp4"
            candidate.write_bytes(b"candidate")
            (stage / f"._Fixture [{VIDEO}].mp4").write_bytes(b"metadata")
            response = gui_bridge.handle(state, dict(action="revealTask", backend="youtube", id=rec["id"]))
            self.assertEqual(Path(response["revealPath"]), candidate)
            self.assertEqual(youtube_queue.current(job)["status"], "error")

    def diagnostic_error(self, stage="download"):
        return youtube_download.YouTubeError(
            "YouTube 请求失败",
            code="youtube_bot_check",
            stage=stage,
            upstream=("ERROR: Sign in to confirm you're not a bot\n"
                      "https://googlevideo.example/v?sig=secret&token=private\n"
                      "Authorization: Bearer private-token"),
            exit_code=1,
        )

    def test_bridge_serializes_structured_diagnostic_on_failure(self):
        error = self.diagnostic_error("preview")
        with patch.object(gui_bridge, "handle", side_effect=error), \
                patch.object(sys, "argv", ["gui_bridge.py"]), \
                patch.object(sys, "stdin", io.StringIO("{}")), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(gui_bridge.main(), 1)
        response = json.loads(output.getvalue())
        self.assertEqual(response["error"], "YouTube 请求失败")
        self.assertEqual(response["diagnostic"]["code"], "youtube_bot_check")
        self.assertEqual(response["diagnostic"]["stage"], "preview")
        self.assertEqual(response["diagnostic"]["exitCode"], 1)
        self.assertIn("not a bot", response["diagnostic"]["upstream"])
        self.assertNotIn("private-token", response["diagnostic"]["upstream"])
        self.assertNotIn("sig=secret", response["diagnostic"]["upstream"])

    def test_worker_failure_is_persisted_and_retry_clears_stale_diagnostic(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            state = root / "state"
            destination = root / "videos"
            destination.mkdir()
            entry = {"id": VIDEO, "source": SOURCE, "title": "Fixture"}
            job, record = youtube_queue._new_record(
                state, youtube_queue._validated_entries([entry])[0], destination, 0)
            youtube_queue.save(job, record)
            error = self.diagnostic_error()
            with patch.object(youtube_queue.youtube_download, "run", side_effect=error):
                descriptor = os.open(os.devnull, os.O_RDONLY)
                youtube_queue.work(job, descriptor)

            failed = youtube_queue.tasks(state)[0]
            self.assertEqual(failed["status"], "error")
            self.assertEqual(failed["diagnostic"]["code"], "youtube_bot_check")
            self.assertEqual(failed["diagnostic"]["stage"], "download")
            self.assertIn("not a bot", failed["diagnostic"]["upstream"])

            with patch.object(youtube_queue, "_schedule_locked", return_value={}):
                response = youtube_queue.control(state, {"action": "retry", "id": failed["id"]})
            self.assertIn("重新", response["message"])
            retried = youtube_queue.tasks(state)[0]
            self.assertNotIn("diagnostic", retried)
            self.assertEqual(retried["status"], "waiting")


if __name__ == "__main__":
    unittest.main()
