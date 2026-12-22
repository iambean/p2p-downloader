"""Isolate media emitted by downloader tests, including detached workers."""
import json
import os
from pathlib import Path
import shlex
import sys
import unittest
from unittest.mock import patch


def environment():
    return {"MORA_FRAME_ARCHIVE_COMMAND": shlex.join([sys.executable, str(Path(__file__).resolve())]),
            "MORA_DISABLE_ARCHIVE_MONITOR": "1"}


def isolate_frame():
    context = patch.dict(os.environ, environment())
    context.start()
    unittest.addModuleCleanup(context.stop)


if __name__ == "__main__":
    payload = json.load(sys.stdin)
    assert payload["method"] == "register_completed"
    print(json.dumps({"ok": True, "result": {"status": "registered", "asset": {"asset_uuid": "fixture"}}}))
