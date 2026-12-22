"""Detached completion monitor for durable Mora -> FRAME archive intents."""

from __future__ import annotations

import argparse
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import urllib.request

import engine
import frame_archive


POLL_SECONDS = 10.0
MAX_IDLE_POLLS = 6


def _rpc(state: Path, method: str, params: list | None = None) -> dict:
    settings_path = state / "aria2-gui/rpc.json"
    settings = json.loads(settings_path.read_text(encoding="utf-8"))
    request = urllib.request.Request(
        f"http://127.0.0.1:{settings['port']}/jsonrpc",
        data=json.dumps({"jsonrpc": "2.0", "id": "frame-archive-monitor",
                         "method": "aria2." + method,
                         "params": ["token:" + settings["secret"]] + (params or [])}).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=3) as response:
        value = json.load(response)
    if not isinstance(value, dict) or not isinstance(value.get("result"), dict):
        raise RuntimeError(str(value.get("error") if isinstance(value, dict) else value))
    return value["result"]


def _regular_files(files: list) -> list[dict]:
    result = []
    for item in files:
        if not isinstance(item, dict) or item.get("selected", "true") != "true":
            continue
        raw = item.get("path")
        if not isinstance(raw, str):
            continue
        path = Path(raw)
        if not path.is_absolute():
            raise ValueError("aria2 returned a relative file path")
        length = item.get("length")
        result.append({"path": str(path), "bytes": int(length) if length is not None else path.stat().st_size})
    return result


def _bt_files(state: Path, gid: str, *, rpc_fn=_rpc) -> tuple[str, list[dict]]:
    value = rpc_fn(state, "tellStatus", [gid])
    status = str(value.get("status") or "")
    children = value.get("followedBy") or []
    if children:
        # A magnet's metadata GID can be complete while its payload is still
        # downloading. Only the selected payload files qualify for publication.
        files = []
        for child in children:
            child_value = rpc_fn(state, "tellStatus", [child])
            if child_value.get("status") != "complete":
                return str(child_value.get("status") or "waiting"), []
            files.extend(_regular_files(child_value.get("files") or []))
        return "complete", list({item["path"]: item for item in files}.values())
    return status, _regular_files(value.get("files") or []) if status == "complete" else []



def _ed2k_files(state: Path, identifier: str, *, shared_fn=None) -> tuple[str, list[dict]]:
    if shared_fn is None:
        from gui_bridge import parse_shared
        shared_fn = lambda text: parse_shared(text, set())
    value = engine.ec(state, "show shared")
    rows = shared_fn(value)
    for row in rows:
        if row.get("id") == identifier:
            return "complete", row.get("completedFiles") or [{"path": row.get("path"), "bytes": row.get("size", 0)}]
    active = engine.ec(state, "show dl")
    return ("waiting" if identifier.lower() in active.lower() else "absent"), []


def _pending_intents(state: Path) -> dict:
    ledger = frame_archive.ledger_snapshot(state)
    intents = ledger.get("intents", {})
    return {key: value for key, value in intents.items()
            if isinstance(value, dict) and value.get("status") == "pending"
            and (value.get("completion") or value.get("backend") in ("ed2k", "bt"))}


def poll_once(state: Path, *, rpc_fn=_rpc, shared_fn=None) -> dict:
    """Process one bounded pass and return counts for tests and the runner."""
    intents = _pending_intents(state)
    result = {"pending": len(intents), "completed": 0, "archived": 0, "failed": 0, "skipped": 0, "running": 0}
    for intent in intents.values():
        backend = intent.get("backend")
        identifier = str(intent.get("task_id") or "")
        task = intent.get("completion")
        if not isinstance(task, dict):
            try:
                if backend == "bt":
                    status, files = _bt_files(state, identifier, rpc_fn=rpc_fn)
                else:
                    status, files = _ed2k_files(state, identifier, shared_fn=shared_fn)
            except (OSError, RuntimeError, ValueError, KeyError, json.JSONDecodeError):
                continue
            if status in {"active", "waiting", "paused"}:
                result["running"] += 1
            if status != "complete" or not files:
                continue
            task = {"backend": backend, "id": identifier, "status": "complete",
                    "name": intent.get("title"), "source": intent.get("source"), "completedFiles": files}
        try:
            archived = frame_archive.archive_task_files(task, state)
        except (OSError, RuntimeError, ValueError) as exc:
            archived = frame_archive.completion_failure(state, task, exc)
        result["completed"] += 1
        if archived.get("status") == "skipped":
            result["skipped"] += 1
        elif archived.get("ok") is True:
            result["archived"] += 1
        else:
            result["failed"] += 1
    return result


def _monitor_lock(state: Path) -> Path:
    return state / "gui/frame-archive-monitor.lock"


def run(state: Path, *, poll_seconds: float = POLL_SECONDS, max_idle_polls: int = MAX_IDLE_POLLS) -> int:
    lock_path = _monitor_lock(state)
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        idle = 0
        while idle < max_idle_polls:
            pending = _pending_intents(state)
            if not pending:
                return 0
            before = len(pending)
            result = poll_once(state)
            after = len(_pending_intents(state))
            if result["running"] or result["completed"] or after < before:
                idle = 0
            else:
                idle += 1
            time.sleep(max(0.05, poll_seconds))
    return 0


def ensure_started(state: Path) -> None:
    """Start one detached monitor. It has no login item and exits when idle."""
    lock_path = _monitor_lock(state)
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
    subprocess_env = os.environ.copy()
    subprocess_env.setdefault("PYTHONPATH", str(Path(__file__).resolve().parent))
    subprocess.Popen(
        [os.environ.get("PYTHON", sys.executable), str(Path(__file__).resolve()),
         "--state-dir", str(state)],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        start_new_session=True, env=subprocess_env,
    )


def main(argv=None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--state-dir", type=Path, required=True)
    args = parser.parse_args(argv)
    return run(args.state_dir.expanduser().resolve())


if __name__ == "__main__":
    raise SystemExit(main())
