"""Offline contract tests for the Mora X post preview resolver."""

import json
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import x_media


def fixture():
    return {
        "code": 200,
        "tweet": {
            "id": "123",
            "title": "A public X post",
            "text": "A post with two videos",
            "author": {"id": "author-1", "handle": "alice", "name": "Alice"},
            "media": {
                "all": [
                    {"type": "photo", "url": "https://pbs.twimg.com/photo.jpg"},
                    {"type": "video", "id": "456", "formats": [
                        {"url": "https://video.twimg.com/test/640x360/456.mp4", "container": "mp4", "height": 360, "width": 640, "bitrate": 800000},
                        {"url": "https://video.twimg.com/test/1920x1080/456.mp4", "container": "mp4", "height": 1080, "width": 1920, "bitrate": 5000000},
                    ]},
                    {"type": "gif", "id": "789", "url": "https://video.twimg.com/test/1280x720/789.mp4", "width": 1280, "height": 720},
                ],
                "videos": [
                    {"type": "video", "id": "456", "formats": [
                        {"url": "https://video.twimg.com/test/640x360/456.mp4", "container": "mp4", "height": 360, "width": 640, "bitrate": 800000},
                        {"url": "https://video.twimg.com/test/1920x1080/456.mp4", "container": "mp4", "height": 1080, "width": 1920, "bitrate": 5000000},
                    ]},
                    {"type": "gif", "id": "789", "url": "https://video.twimg.com/test/1280x720/789.mp4", "width": 1280, "height": 720},
                ],
            },
        },
    }


class XMediaTests(unittest.TestCase):
    def test_normalize_accepts_post_and_video_selector(self):
        value = x_media.normalize_url("https://twitter.com/alice/status/123/video/2?s=20")
        self.assertEqual(value["source"], "https://x.com/alice/status/123/video/2")
        self.assertEqual(value["post_id"], "123")
        self.assertEqual(value["media_index"], 2)
        self.assertEqual(value["platform"], "x")
        self.assertEqual(value["kind"], "post")

    def test_normalize_rejects_user_pages_and_foreign_hosts(self):
        for value in (
            "https://x.com/alice",
            "https://x.com.evil.test/alice/status/123",
            "https://x.com@evil.test/alice/status/123",
            "file:///tmp/video.mp4",
            "https://x.com/alice/status/123 bad",
            "https://x.com/alice/status/123/video/0",
        ):
            with self.subTest(value=value), self.assertRaises(x_media.XMediaError):
                x_media.normalize_url(value)
        self.assertFalse(x_media.is_x_url("https://x.com/alice"))
        self.assertTrue(x_media.is_x_url("https://x.com/alice/status/123"))

    def test_preview_keeps_all_videos_and_chooses_best_mp4(self):
        preview = x_media.preview("https://x.com/alice/status/123", fetcher=lambda _: fixture())
        self.assertEqual(preview["platform"], "x")
        self.assertEqual(preview["kind"], "post")
        self.assertEqual([entry["id"] for entry in preview["entries"]], ["456", "789"])
        self.assertEqual(preview["entries"][0]["height"], 1080)
        self.assertEqual(preview["entries"][0]["url"], "https://video.twimg.com/test/1920x1080/456.mp4")
        self.assertEqual(preview["author"]["handle"], "alice")
        self.assertEqual(preview["metadata"]["post_title"], "A public X post")
        self.assertEqual(preview["metadata"]["post_text"], "A post with two videos")

    def test_video_selector_uses_post_wide_media_order(self):
        preview = x_media.preview("https://x.com/alice/status/123/video/2", fetcher=lambda _: fixture())
        self.assertEqual([entry["id"] for entry in preview["entries"]], ["456"])
        with self.assertRaisesRegex(x_media.XMediaError, "不是视频"):
            x_media.preview("https://x.com/alice/status/123/video/1", fetcher=lambda _: fixture())

    def test_media_url_must_be_official_x_mp4(self):
        data = fixture()
        data["tweet"]["media"]["videos"][0]["formats"][0]["url"] = "https://example.com/video.mp4"
        with self.assertRaises(x_media.XMediaError):
            x_media.preview("https://x.com/alice/status/123", fetcher=lambda _: data)

    def test_media_url_rejects_userinfo_and_nonstandard_port(self):
        for url in (
            "https://user:pass@video.twimg.com/test/456.mp4",
            "https://video.twimg.com:444/test/456.mp4",
        ):
            data = fixture()
            data["tweet"]["media"]["videos"][0]["formats"][0]["url"] = url
            with self.subTest(url=url), self.assertRaises(x_media.XMediaError):
                x_media.preview("https://x.com/alice/status/123", fetcher=lambda _: data)

    def test_empty_public_post_media_is_not_a_successful_preview(self):
        data = fixture()
        data["tweet"]["media"]["videos"] = []
        with self.assertRaisesRegex(x_media.XMediaError, "没有可下载"):
            x_media.preview("https://x.com/alice/status/123", fetcher=lambda _: data)

    def test_confirm_filters_selected_media_without_re_resolving(self):
        preview = x_media.preview("https://x.com/alice/status/123", fetcher=lambda _: fixture())
        selected = x_media.confirm(preview, ["789"])
        self.assertEqual(selected["selected_ids"], ["789"])
        self.assertEqual([entry["id"] for entry in selected["entries"]], ["789"])
        with self.assertRaisesRegex(x_media.XMediaError, "不在当前预览"):
            x_media.confirm(preview, ["not-in-post"])

    def test_anonymous_official_apis_fall_back_in_order_before_fxtwitter(self):
        official = {
            "id": "123",
            "title": "Official post",
            "entries": [{"id": "456", "title": "Official video", "formats": [
                {"format_id": "hd", "ext": "mp4", "url": "https://video.twimg.com/test/1280x720/456.mp4",
                 "width": 1280, "height": 720, "tbr": 1200},
            ]}],
        }
        calls = []

        def run(command, **kwargs):
            calls.append(command)
            if "twitter:api=graphql" in command:
                return SimpleNamespace(returncode=1, stdout="", stderr="temporary extractor error")
            return SimpleNamespace(returncode=0, stdout=json.dumps(official), stderr="")

        with (
            patch("youtube_download.find_executable", return_value="/tmp/yt-dlp"),
            patch.object(x_media.subprocess, "run", side_effect=run),
            patch.object(x_media, "_fetch_json", side_effect=AssertionError("unexpected network fallback")),
        ):
            result = x_media.preview("https://x.com/alice/status/123")
        self.assertEqual(result["entries"][0]["id"], "456")
        self.assertEqual(len(calls), 2)
        self.assertIn("--ignore-config", calls[0])
        self.assertIn("twitter:api=graphql", calls[0])
        self.assertIn("twitter:api=syndication", calls[1])

    def test_official_private_error_does_not_try_the_fallback(self):
        calls = []

        def run(command, **kwargs):
            calls.append(command)
            return SimpleNamespace(returncode=1, stdout="", stderr="This post is protected")

        with (
            patch("youtube_download.find_executable", return_value="/tmp/yt-dlp"),
            patch.object(x_media.subprocess, "run", side_effect=run),
            patch.object(x_media, "_fetch_json", side_effect=AssertionError("unexpected network fallback")),
            self.assertRaisesRegex(x_media.XMediaError, "不存在、已删除或不可公开"),
        ):
            x_media.preview("https://x.com/alice/status/123")
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
