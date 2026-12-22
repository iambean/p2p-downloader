import fcntl
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import frame_archive
import gui_bridge
import x_transfer
import youtube_download
import youtube_queue


class YouTubeMetadataArchiveTests(unittest.TestCase):
    def test_x_worker_publishes_the_download_and_releases_its_slot_before_frame_registration(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state, output = root / "state", root / "output"
            output.mkdir()
            job, record = youtube_queue._new_record(state, {
                "id": "fixture", "platform": "x", "name": "Fixture clip",
                "source": "https://x.com/example/status/1234567890", "media_url": "https://video.example.test/fixture.mp4",
                "metadata": {"post_author": {"handle": "example"}},
            }, output)
            record["status"] = "active"
            youtube_queue.save(job, record)
            lease = os.open(job / "worker.lock", os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(lease, fcntl.LOCK_EX)
            events = []

            def transfer(_record, stage, **_options):
                file = stage / "Fixture.mp4"
                file.write_bytes(b"fixture")
                return {"path": str(file), "size": 7}

            def archive(task, _state):
                final = json.loads((job / "task.json").read_text())
                events.append((final["status"], youtube_queue.alive(job), task["sourceMetadata"]["post_author"]))
                self.assertTrue(Path(task["path"]).is_file())
                intent = frame_archive.ledger_snapshot(state)["intents"][frame_archive.intent_key(task)]
                self.assertEqual(intent["completion"]["fileIdentity"], task["fileIdentity"])

            with patch.object(x_transfer, "run", side_effect=transfer), \
                    patch.object(youtube_queue, "_schedule_locked", side_effect=lambda *_: events.append("next")), \
                    patch.object(frame_archive, "archive_task", side_effect=archive):
                youtube_queue.work(job, lease)
            self.assertEqual(events, ["next", ("complete", False, {"handle": "example"})])

    def test_preview_preserves_raw_playlist_position_before_filtering(self):
        metadata = {
            "_type": "playlist", "id": "PLfixture", "title": "Fixture playlist",
            "entries": [
                {"id": "abcdefghijk", "title": "One", "playlist_index": 1},
                {"id": "bcdefghijkl", "title": "Private", "playlist_index": 2,
                 "availability": "private"},
                {"id": "cdefghijklm", "title": "Three", "playlist_index": 3},
            ],
        }

        class Result:
            returncode = 0
            stdout = json.dumps(metadata)
            stderr = ""

        with patch.object(youtube_download, "find_executable", return_value="yt-dlp"):
            with patch.object(youtube_download, "_find_js_runtime", return_value=None):
                result = youtube_download.preview(
                    "https://www.youtube.com/playlist?list=PLfixture",
                    runner=lambda *args, **kwargs: Result(),
                )
        self.assertEqual([entry["id"] for entry in result["entries"]], ["abcdefghijk", "cdefghijklm"])
        self.assertEqual([entry["playlist_index"] for entry in result["entries"]], [1, 3])
        self.assertEqual([entry["playlist_count"] for entry in result["entries"]], [3, 3])
        self.assertEqual([entry["playlist_id"] for entry in result["entries"]], ["PLfixture", "PLfixture"])

    def test_queue_validation_retains_playlist_fields_without_inventing_episode_number(self):
        entries = [{"id": "abcdefghijk", "title": "One", "playlist_id": "PLfixture",
                    "playlist_index": 7, "playlist_count": 12, "playlist_title": "Fixture"}]
        validated = youtube_queue._validated_entries(entries)
        self.assertEqual(validated[0]["playlist_index"], 7)
        self.assertEqual(validated[0]["playlist_count"], 12)
        self.assertEqual(validated[0]["playlist_id"], "PLfixture")
        self.assertNotIn("episode_number", validated[0])
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            output.mkdir()
            _, record = youtube_queue._new_record(Path(tmp) / "state", validated[0], output)
        self.assertEqual(record["playlistIndex"], 7)
        self.assertEqual(record["playlistID"], "PLfixture")
        self.assertNotIn("episodeNumber", record)

    def test_frame_payload_uses_register_completed_envelope(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "video.mp4"
            path.write_bytes(b"fixture")
            task = {"backend": "youtube", "id": "job", "video_id": "abcdefghijk",
                    "status": "complete", "path": str(path), "size": 7,
                    "name": "Fixture", "source": "https://www.youtube.com/watch?v=abcdefghijk",
                    "playlistID": "PLfixture", "playlistIndex": 3,
                    "seriesUUID": "series-1", "seriesTitle": "Fixture series",
                    "expectedEpisodeCount": 12, "episodeNumber": None}
            payload = frame_archive._payload(task, path, "key")
        self.assertEqual(payload["method"], "register_completed")
        self.assertEqual(payload["params"]["path"], str(path))
        self.assertEqual(payload["params"]["series_uuid"], "series-1")
        self.assertEqual(payload["params"]["expected_episode_count"], 12)
        self.assertIsNone(payload["params"]["episode_number"])
        source = payload["params"]["metadata"]["sources"][0]
        self.assertEqual(source["media_id"], "abcdefghijk")
        self.assertEqual(source["playlist_index"], 3)

    def test_gui_confirmation_preserves_series_and_explicit_episode_number(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state, output = root / "state", root / "output"
            entries = [{"id": f"{index:011d}", "title": f"Part {index}",
                        "playlist_id": "PLfixture", "playlist_index": index,
                        "playlist_count": 42, "episodeNumber": 12 if index == 13 else None}
                       for index in range(1, 43)]
            with patch.object(youtube_download, "find_executable", return_value="yt-dlp"), \
                    patch.object(youtube_queue, "_schedule_locked", return_value={}):
                result = gui_bridge.handle(state, {
                    "action": "confirmYouTube", "entries": entries, "output": str(output),
                    "seriesUUID": "series-uuid", "seriesTitle": "Fixture Series",
                    "expectedEpisodeCount": 42,
                })
            self.assertEqual(result["queued"], 42)
            records = [json.loads(path.read_text()) for path in (state / "gui/youtube").glob("*/task.json")]
            selected = next(record for record in records if record.get("playlistIndex") == 13)
            self.assertEqual(selected["seriesUUID"], "series-uuid")
            self.assertEqual(selected["seriesTitle"], "Fixture Series")
            self.assertEqual(selected["expectedEpisodeCount"], 42)
            self.assertEqual(selected["episodeNumber"], 12)
            self.assertNotIn("episodeNumber", next(record for record in records if record.get("playlistIndex") == 14))
            media = output / "part-13.mp4"
            media.parent.mkdir(parents=True, exist_ok=True)
            media.write_bytes(b"fixture")
            selected.update(status="complete", path=str(media), size=media.stat().st_size, name=media.name)
            payload = frame_archive._payload(selected, media, "key")
            self.assertEqual(payload["params"]["series_uuid"], "series-uuid")
            self.assertEqual(payload["params"]["series_title"], "Fixture Series")
            self.assertEqual(payload["params"]["expected_episode_count"], 42)
            self.assertEqual(payload["params"]["episode_number"], 12)
            self.assertEqual(payload["params"]["metadata"]["sources"][0]["playlist_index"], 13)


if __name__ == "__main__":
    unittest.main()
