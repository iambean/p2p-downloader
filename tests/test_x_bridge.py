import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import gui_bridge


class XPreviewBridgeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.state = Path(temp.name, "state")
        self.output = Path(temp.name, "videos")
        self.output.mkdir()
        self.url = "https://x.com/example/status/123"
        self.manifest = {
            "source": self.url, "title": "Fixture", "platform": "x", "protocol": "x", "post_id": "123",
            "author": {"name": "Example"}, "entries": [
                {"id": str(n), "media_id": str(n), "source": self.url, "title": f"Video {n}",
                 "duration": 2.5, "url": f"https://video.twimg.com/{n}.mp4",
                 "metadata": {"platform": "x", "protocol": "x", "post_id": "123", "media_id": str(n)}}
                for n in (456, 789)
            ],
        }

    def preview(self):
        with patch.object(gui_bridge.x_media, "preview", return_value=self.manifest), \
             patch.object(gui_bridge.youtube_session, "anonymous_first", side_effect=AssertionError("X used Google session")):
            return gui_bridge.handle(self.state, {"action":"preview", "source":self.url,
                                                  "output":str(self.output)})["preview"]

    def test_confirmation_queues_only_resolved_media_in_post_order(self):
        preview = self.preview()
        self.assertEqual(preview["platform"],"x")
        self.assertEqual(preview["destination"],str(self.output.resolve()))
        self.assertEqual(preview["entries"][0]["channel"], "Example")
        self.assertNotIn("url", preview["entries"][0])
        self.assertFalse((self.state/"gui/youtube").exists())
        with patch.object(gui_bridge.youtube_queue,"add_confirmed", return_value={"accepted":1}) as enqueue:
            answer=gui_bridge.handle(self.state, {"action":"confirmX","previewToken":preview["previewToken"],
                "source":self.url,"entries":[{"id":"789","url":"https://example.invalid/file"}],"output":str(self.output)})
        self.assertEqual(answer,{"accepted":1})
        self.assertEqual(enqueue.call_args.args[1][0]["url"],"https://video.twimg.com/789.mp4")
        self.assertEqual(len(enqueue.call_args.args[1]),1)

    def test_confirmation_rejects_unknown_entry_changed_post_or_missing_preview(self):
        preview=self.preview()
        request={"action":"confirmX","source":self.url,"previewToken":preview["previewToken"],"entries":[{"id":"456"}]}
        with patch.object(gui_bridge.youtube_queue,"add_confirmed",side_effect=AssertionError("unexpected enqueue")):
            for updates in ({"entries":[{"id":"unknown"}]},{"entries":[]},{"entries":[{"id":"456"},{"id":"456"}]},
                            {"source":self.url+"0"},{"previewToken":"../other"},{"previewToken":"0"*40}):
                with self.subTest(updates=updates), self.assertRaises(ValueError):
                    gui_bridge.handle(self.state,request|updates)
            with self.assertRaises(ValueError):
                gui_bridge.handle(self.state,{"action":"add","source":self.url})
