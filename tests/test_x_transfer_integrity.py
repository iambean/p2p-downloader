"""Integrity and resumability checks for the X transfer adapter."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

import x_transfer
from x_media import XMediaError


PAYLOAD = b"X-transfer-fixture-" * 4096


class _RangeHandler(BaseHTTPRequestHandler):
    mode = "range"
    etag = None
    requests = []

    def do_GET(self):
        type(self).requests.append((self.path, self.headers.get("Range")))
        if self.path == "/expired.mp4":
            self.send_response(403)
            self.end_headers()
            return
        if self.path == "/redirect.mp4":
            self.send_response(302)
            self.send_header("Location", "https://example.com/evil.mp4")
            self.end_headers()
            return
        value = self.headers.get("Range")
        if value and value.startswith("bytes=") and self.mode != "no-range":
            start = int(value[6:].rstrip("-"))
            if start >= len(PAYLOAD):
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{len(PAYLOAD)}")
                self.end_headers()
                return
            data = PAYLOAD[start:]
            self.send_response(206)
            if self.mode == "bad-range":
                self.send_header("Content-Range", f"bytes 0-{len(data)-1}/{len(PAYLOAD)}")
            else:
                self.send_header("Content-Range", f"bytes {start}-{len(PAYLOAD)-1}/{len(PAYLOAD)}")
            self.send_header("Content-Length", str(len(data)))
        else:
            data = PAYLOAD
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
        if type(self).etag:
            self.send_header("ETag", type(self).etag)
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        return


class XTransferIntegrityTests(unittest.TestCase):
    def setUp(self):
        _RangeHandler.requests = []
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), _RangeHandler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.url = f"http://127.0.0.1:{self.server.server_port}/media.mp4"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)

    def record(self, **overrides):
        return {"mediaURL": self.url, "media_id": "456", "name": "Demo clip", "size": len(PAYLOAD), **overrides}

    def test_resume_requires_matching_content_range_and_preserves_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            target = stage / "Demo clip.mp4"
            target.write_bytes(PAYLOAD[:113])
            result = x_transfer.run(self.record(), stage, on_event=lambda _: None,
                                    verify=False, allow_hosts={"127.0.0.1"})
            self.assertEqual(Path(result["path"]).read_bytes(), PAYLOAD)
            self.assertEqual(result["name"], "Demo clip.mp4")
            self.assertEqual(result["completedBytes"], len(PAYLOAD))
            self.assertEqual(_RangeHandler.requests[0][1], "bytes=113-")
            self.assertEqual(result["fileIdentity"][2], len(PAYLOAD))

    def test_range_416_with_complete_partial_is_success(self):
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            target = stage / "Demo clip.mp4"
            target.write_bytes(PAYLOAD)
            result = x_transfer.run(self.record(), stage, verify=False,
                                    allow_hosts={"127.0.0.1"})
            self.assertEqual(result["completedBytes"], len(PAYLOAD))
            self.assertEqual(_RangeHandler.requests[0][1], f"bytes={len(PAYLOAD)}-")

    def test_bad_content_range_stops_without_appending(self):
        _RangeHandler.mode = "bad-range"
        try:
            with tempfile.TemporaryDirectory() as directory:
                stage = Path(directory)
                target = stage / "Demo clip.mp4"
                target.write_bytes(PAYLOAD[:113])
                with self.assertRaisesRegex(XMediaError, "Content-Range") as raised:
                    x_transfer.run(self.record(), stage, verify=False,
                                   allow_hosts={"127.0.0.1"})
                self.assertEqual(raised.exception.diagnostic["stage"], "download")
                self.assertEqual(target.read_bytes(), PAYLOAD[:113])
        finally:
            _RangeHandler.mode = "range"

    def test_stage_identity_is_for_the_stage_directory_and_not_media_file(self):
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            target = stage / "Demo clip.mp4"
            target.write_bytes(PAYLOAD[:113])
            record = self.record(stageIdentity=x_transfer.stage_identity(stage))
            result = x_transfer.run(record, stage, verify=False, allow_hosts={"127.0.0.1"})
            self.assertEqual(result["stageIdentity"], x_transfer.stage_identity(stage))
            self.assertEqual(Path(result["path"]).read_bytes(), PAYLOAD)

            other = Path(directory) / "other"
            other.mkdir()
            with self.assertRaisesRegex(XMediaError, "身份发生变化"):
                x_transfer.run({**record, "stageIdentity": x_transfer.stage_identity(other)},
                               stage, verify=False, allow_hosts={"127.0.0.1"})

    def test_etag_change_restarts_at_zero_instead_of_appending(self):
        _RangeHandler.etag = '"new-variant"'
        try:
            with tempfile.TemporaryDirectory() as directory:
                stage = Path(directory)
                target = stage / "Demo clip.mp4"
                target.write_bytes(PAYLOAD[:113])
                record = self.record(xCheckpoint={"media_id": "456", "etag": '"old-variant"'})
                target.write_bytes(b"old" * 30)
                result = x_transfer.run(record, stage, verify=False, allow_hosts={"127.0.0.1"})
                self.assertEqual(Path(result["path"]).read_bytes(), PAYLOAD)
                self.assertEqual([r[1] for r in _RangeHandler.requests], ["bytes=90-", None])
        finally:
            _RangeHandler.etag = None

    def test_server_ignoring_range_restarts_into_a_sidecar_without_deleting_partial(self):
        _RangeHandler.mode = "no-range"
        try:
            with tempfile.TemporaryDirectory() as directory:
                stage = Path(directory)
                target = stage / "Demo clip.mp4"
                target.write_bytes(PAYLOAD[:113])
                result = x_transfer.run(self.record(), stage, verify=False, allow_hosts={"127.0.0.1"})
                self.assertEqual(Path(result["path"]).read_bytes(), PAYLOAD)
                self.assertFalse((stage / "Demo clip.mp4.restart").exists())
        finally:
            _RangeHandler.mode = "range"

    def test_default_run_performs_the_pre_archive_media_probe(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(
            x_transfer, "verify_file", return_value={"duration_seconds": 3.17, "width": 1280, "height": 720}
        ) as verify:
            result = x_transfer.run(self.record(), directory, allow_hosts={"127.0.0.1"})
            verify.assert_called_once()
            self.assertEqual(result["verification"]["width"], 1280)

    def test_expired_url_is_resolved_once_for_the_same_media_id(self):
        replacement = f"http://127.0.0.1:{self.server.server_port}/media.mp4"
        with tempfile.TemporaryDirectory() as directory:
            result = x_transfer.run(
                self.record(mediaURL=f"http://127.0.0.1:{self.server.server_port}/expired.mp4"),
                Path(directory), resolver=lambda record: {"id": "456", "url": replacement},
                verify=False, allow_hosts={"127.0.0.1"},
            )
            self.assertEqual(Path(result["path"]).read_bytes(), PAYLOAD)
            self.assertEqual([item[0] for item in _RangeHandler.requests], ["/expired.mp4", "/media.mp4"])
            with self.assertRaisesRegex(XMediaError, "不同的媒体"):
                x_transfer.run(self.record(mediaURL=f"http://127.0.0.1:{self.server.server_port}/expired.mp4"),
                               Path(directory), resolver=lambda record: {"id": "other", "url": replacement},
                               verify=False, allow_hosts={"127.0.0.1"})

    def test_redirect_to_untrusted_host_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(XMediaError, "受信任"):
                x_transfer.run(self.record(mediaURL=f"http://127.0.0.1:{self.server.server_port}/redirect.mp4"), directory,
                               verify=False, allow_hosts={"127.0.0.1"})

    def test_pause_and_interrupt_keep_partial_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            pause = Path(directory) / "pause"
            pause.touch()
            with self.assertRaisesRegex(XMediaError, "已暂停"):
                x_transfer.run(self.record(), directory, pause_file=pause,
                               verify=False, allow_hosts={"127.0.0.1"})
            self.assertFalse((Path(directory) / "Demo clip.mp4").exists())

            class BrokenResponse:
                status = 200
                headers = {"Content-Length": str(len(PAYLOAD))}

                def __enter__(self): return self
                def __exit__(self, *args): return False
                def read(self, _size): raise KeyboardInterrupt()

            pause.unlink()
            with patch.object(x_transfer, "_open", return_value=BrokenResponse()):
                with self.assertRaisesRegex(XMediaError, "中断"):
                    x_transfer.run(self.record(), directory, verify=False,
                                   allow_hosts={"127.0.0.1"})
            self.assertTrue((Path(directory) / "Demo clip.mp4").exists())


if __name__ == "__main__":
    unittest.main()
