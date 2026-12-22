"""Explicit, idempotent handoff from a completed Mora file to FRAME.

The adapter never scans a directory. It submits one already-verified file and
its metadata to ``python -m frame.archive_client``. A small local ledger keeps
retry state after a Mora task is cleared.
"""

from __future__ import annotations

import hashlib
import json
import os
import fcntl
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from typing import Any


DEFAULT_TIMEOUT = None  # Frame verifies the complete file before acknowledging registration.
VIDEO_EXTENSIONS = {
    ".mp4", ".m4v", ".mkv", ".mov", ".webm", ".avi", ".mpg", ".mpeg",
    ".ts", ".m2ts", ".wmv", ".rm", ".rmvb", ".flv", ".vob", ".mts", ".3gp", ".asf",
}
SUPPORTED_EXTENSIONS = VIDEO_EXTENSIONS | {".m4a", ".mp3", ".aac", ".wav", ".flac", ".ogg"}
COMPLETION_FIELDS = ("id", "backend", "order", "name", "source", "url", "video_id", "playlistID", "playlistTitle",
                     "playlistIndex", "playlistCount", "seriesUUID", "seriesTitle", "episodeNumber",
                     "expectedEpisodeCount", "completedAt", "volumeUUID", "fileIdentity", "sourceTitle", "uploader",
                     "platform", "mediaID", "sourceMetadata", "metadata")


class ArchiveSkipped(ValueError):
    """The completed artifact is outside Frame's supported media types."""


def ledger_path(state_dir: Path) -> Path:
    return Path(state_dir).expanduser().resolve() / "gui" / "frame-archive.json"


def ledger_lock_path(state_dir: Path) -> Path:
    return Path(state_dir).expanduser().resolve() / "gui" / "frame-archive.lock"


@contextmanager
def _exclusive_lock(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def _ledger_lock(state_dir: Path):
    return _exclusive_lock(ledger_lock_path(state_dir))


def _read_ledger(state_dir: Path) -> dict[str, Any]:
    path = ledger_path(state_dir)
    if not path.is_file():
        return {"version": 1, "records": {}}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {"version": 1, "records": {}}
    if not isinstance(data, dict) or not isinstance(data.get("records"), dict):
        return {"version": 1, "records": {}}
    return data


def _write_ledger(state_dir: Path, data: dict[str, Any]) -> None:
    path = ledger_path(state_dir)
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=".frame-archive-", delete=False) as handle:
        json.dump(data, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
        handle.flush()
        os.fsync(handle.fileno())
        temporary = Path(handle.name)
    temporary.replace(path)


def intent_key(task: dict[str, Any]) -> str:
    return f"{task.get('backend', 'unknown')}:{task.get('id', '')}"


def _same_submission(intent: dict[str, Any], task: dict[str, Any]) -> bool:
    return intent.get("order") is None or task.get("order") is None or intent["order"] == task["order"]


def register_intent(state_dir: Path, task: dict[str, Any]) -> dict[str, Any]:
    """Persist one explicit Mora completion intent without touching media."""
    with _ledger_lock(state_dir):
        ledger = _read_ledger(state_dir)
        intents = ledger.setdefault("intents", {})
        key = intent_key(task)
        previous = intents.get(key) if isinstance(intents.get(key), dict) else {}
        record = {
            **{k: v for k, v in previous.items() if k not in {"completion", "outcome", "archive_key", "error"}},
            "backend": task.get("backend"),
            "task_id": task.get("id"),
            "order": task.get("order"),
            "source": task.get("source") or task.get("url"),
            "title": task.get("name") or task.get("title"),
            "directory": task.get("directory"),
            "status": "pending",
            "updated_at": time.time(),
        }
        intents[key] = record
        _write_ledger(state_dir, ledger)
    return record


def queue_completed(state_dir: Path, task: dict[str, Any]) -> dict[str, Any]:
    """Save an explicit completion for replay without a scan or a Frame RPC."""
    if task.get("status") != "complete":
        raise ValueError("任务尚未完成")
    completion = {k: task[k] for k in (*COMPLETION_FIELDS, "status", "path", "size", "completedFiles") if k in task}
    result = {"ok": False, "status": "pending"}
    with _ledger_lock(state_dir):
        ledger = _read_ledger(state_dir)
        intents = ledger.setdefault("intents", {})
        key = intent_key(task)
        previous = intents.get(key) or {}
        if not _same_submission(previous, task):
            return result
        if previous.get("completion") == completion or previous.get("status") in {"archived", "skipped"}:
            return previous.get("outcome") or result
        _update_intent(state_dir, task, result, ledger)
        intents[key]["completion"] = completion
        _write_ledger(state_dir, ledger)
    return result


def completion_failure(state_dir: Path, task: dict[str, Any], error: Exception) -> dict[str, Any]:
    result = {"ok": False, "status": "error", "error": str(error)}
    with _ledger_lock(state_dir):
        ledger = _read_ledger(state_dir)
        existing = ledger.get("intents", {}).get(intent_key(task), {})
        if existing.get("status") in {"archived", "skipped"} and existing.get("outcome"):
            return existing["outcome"]
        _update_intent(state_dir, task, result, ledger)
        _write_ledger(state_dir, ledger)
    return result


def ensure_monitor_started(state_dir: Path) -> None:
    if os.environ.get("MORA_DISABLE_ARCHIVE_MONITOR") == "1":
        return
    state = Path(state_dir).expanduser().resolve()
    pending = _read_ledger(state).get("intents", {}).values()
    if not any(row.get("status") == "pending" and (
            row.get("completion") or row.get("backend") in {"bt", "ed2k"}) for row in pending if isinstance(row, dict)):
        return
    from frame_archive_monitor import ensure_started
    ensure_started(state)


def _update_intent(state_dir: Path, task: dict[str, Any], result: dict[str, Any], ledger: dict[str, Any] | None = None) -> None:
    supplied = ledger is not None
    ledger = ledger if supplied else _read_ledger(state_dir)
    intents = ledger.setdefault("intents", {})
    key = intent_key(task)
    previous = intents.get(key) if isinstance(intents.get(key), dict) else {}
    if not _same_submission(previous, task):
        return  # This result belongs to a previous queue entry for the same URL.
    intents[key] = {**previous, "backend": task.get("backend"), "task_id": task.get("id"),
                    "source": task.get("source") or task.get("url") or previous.get("source"),
                    "title": task.get("name") or task.get("title"),
                    "status": result.get("status", "error"),
                    "archive_key": result.get("idempotency_key"),
                    "error": result.get("error"), "path": result.get("path"),
                    "outcome": {k: result[k] for k in ("ok", "status", "error", "idempotency_key") if k in result},
                    "file_identity": task.get("fileIdentity"),
                    "updated_at": time.time()}
    if supplied:
        return
    _write_ledger(state_dir, ledger)


def _frame_root() -> Path | None:
    explicit = os.environ.get("MORA_FRAME_ROOT")
    candidates = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    module_root = Path(__file__).resolve().parent
    candidates.extend((module_root, module_root / "frame", module_root.parent / "frame",
                       module_root.parent.parent / "frame"))
    for candidate in candidates:
        if candidate.name == "frame" and (candidate / "archive_client.py").is_file():
            return candidate.parent.resolve()
        if (candidate / "frame").is_dir() and ((candidate / "frame" / "archive_client.py").is_file() or
                                                (candidate / "frame" / "__init__.py").is_file()):
            return candidate.resolve()
    return None


def _command() -> tuple[list[str], Path | None, dict[str, str]] | None:
    override = os.environ.get("MORA_FRAME_ARCHIVE_COMMAND")
    frame_root = _frame_root()
    if override:
        command = shlex.split(override)
        return command, frame_root, os.environ.copy()
    module_name = os.environ.get("MORA_FRAME_ARCHIVE_MODULE", "frame.archive_client")
    if not frame_root:
        return None
    environment = os.environ.copy()
    current_python = str(Path(sys.executable).resolve())
    environment["PYTHONPATH"] = str(frame_root) + (os.pathsep + environment["PYTHONPATH"] if environment.get("PYTHONPATH") else "")
    return [current_python, "-m", module_name], frame_root, environment


def _archive_key(task: dict[str, Any], path: Path) -> str:
    identity = task.get("fileIdentity")
    if isinstance(identity, list) and len(identity) >= 4:
        stable = ":".join(str(value) for value in identity)
    else:
        stable = f"{path}:{path.stat().st_size}:{path.stat().st_mtime_ns}"
    source = f"{task.get('backend', '')}:{task.get('id', '')}:{stable}"
    return hashlib.sha256(source.encode("utf-8")).hexdigest()


def _is_finished_file(task: dict[str, Any]) -> tuple[Path, str | None]:
    if task.get("status") != "complete":
        raise ValueError("任务尚未完成")
    raw_path = task.get("path")
    if not isinstance(raw_path, str) or not raw_path:
        raise ValueError("完成任务缺少成品路径")
    candidate = Path(raw_path).expanduser()
    if candidate.is_symlink():
        raise ValueError("成品文件不能是符号链接")
    path = candidate.resolve()
    if path.suffix.lower() not in SUPPORTED_EXTENSIONS:
        raise ArchiveSkipped("完成任务不是可归档的音视频文件")
    if not path.is_file() or path.is_symlink():
        raise ValueError("成品文件不存在或不是普通文件")
    stat = path.stat()
    recorded = task.get("fileIdentity")
    if recorded and task.get("backend") == "youtube":
        import engine
        actual = [stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns]
        if not engine.matches_download_identity(path, recorded, actual, task.get("volumeUUID")):
            raise ValueError("成品文件在入库前已改变，请在片源管理中核对。")
    if stat.st_size <= 0:
        raise ValueError("成品文件为空")
    expected = task.get("size")
    if isinstance(expected, (int, float)) and expected > 0 and int(expected) != stat.st_size:
        raise ValueError("成品文件大小与任务记录不一致")
    return path, None


def _payload(task: dict[str, Any], path: Path, key: str) -> dict[str, Any]:
    playlist = {}
    for target, names in (("playlist_id", ("playlistID", "playlist_id")),
                          ("playlist_index", ("playlistIndex", "playlist_index")),
                          ("playlist_count", ("playlistCount", "playlist_count")),
                          ("playlist_title", ("playlistTitle", "playlist_title"))):
        value = next((task[name] for name in names if task.get(name) not in (None, "")), None)
        if value is not None:
            playlist[target] = value
    source = {
        "provider": "mora:" + str(task.get("backend") or "unknown"),
        "source_url": task.get("source") or task.get("url"),
        "media_id": task.get("video_id") or task.get("id"),
        "title": task.get("name") or path.stem,
        **playlist,
    }
    if task.get("platform") == "x":
        # The transfer queue owns the CDN URL. The library keeps the lasting link to the post.
        public = task.get("sourceMetadata") if isinstance(task.get("sourceMetadata"), dict) else {}
        source.update({field: public[field] for field in
                       ("provider", "post_id", "post_title", "post_text", "post_author",
                        "post_created_at", "possibly_sensitive", "age_limit")
                       if public.get(field) is not None})
        source.update(platform="x", media_id=task.get("mediaID") or source["media_id"])
        source.setdefault("provider", "mora:x")
        source.setdefault("post_title", task.get("sourceTitle") or source["title"])
    elif task.get("backend") == "youtube":
        source.update(platform="youtube", provider="yt-dlp:youtube", post_title=task.get("sourceTitle") or source["title"])
        if task.get("uploader"):
            source["post_author"] = {"name": task["uploader"]}
    if task.get("episodeNumber") not in (None, ""):
        source["episode_number"] = task["episodeNumber"]
    metadata = dict(task.get("metadata") if isinstance(task.get("metadata"), dict) else {})
    metadata.setdefault("schema_version", 1)
    metadata.setdefault("status", "ready")
    metadata.setdefault("title", task.get("sourceTitle") or task.get("name") or path.stem)
    metadata.setdefault("file", {"name": path.name, "bytes": path.stat().st_size})
    metadata.setdefault("sources", [source])
    times = metadata.setdefault("timestamps", {})
    if isinstance(times, dict):
        times.setdefault("downloaded_at", task.get("completedAt"))
        times.setdefault("downloaded_at_basis", "download_completion_observed" if task.get("completedAt") else "unknown")
    params = {
        "path": str(path),
        "metadata": metadata,
        "series_uuid": task.get("seriesUUID"),
        "series_title": task.get("seriesTitle"),
        "expected_episode_count": task.get("expectedEpisodeCount"),
        "episode_number": task.get("episodeNumber"),
    }
    if path.suffix.lower() in VIDEO_EXTENSIONS:
        params["prepare_video_cover"] = True
    return {"method": "register_completed", "params": {
        "idempotency_key": key,
        **params,
    }}


def archive_task(task: dict[str, Any], state_dir: Path, *, retry: bool = False, timeout: int | None = DEFAULT_TIMEOUT) -> dict[str, Any]:
    try:
        # Frame serializes archive writes. Wait outside the task ledger lock.
        with _exclusive_lock(ledger_path(state_dir).with_name("frame-archive-register.lock")):
            return _register_file(task, state_dir, retry=retry, timeout=timeout)
    except ArchiveSkipped as exc:
        result = {"ok": True, "status": "skipped", "reason": str(exc),
                  "idempotency_key": intent_key(task)}
        with _ledger_lock(state_dir):
            _update_intent(state_dir, task, result)
        return result


def archive_task_files(task: dict[str, Any], state_dir: Path, *, retry: bool = False, timeout: int | None = DEFAULT_TIMEOUT) -> dict[str, Any]:
    """Archive only the explicit completed file list on a multi-file task."""
    files = task.get("completedFiles") if isinstance(task.get("completedFiles"), list) else None
    if not files:
        return archive_task(task, state_dir, retry=retry, timeout=timeout)
    results = []
    for item in files:
        if not isinstance(item, dict) or not isinstance(item.get("path"), str):
            results.append({"ok": False, "status": "error", "error": "完成文件清单包含无效路径"})
            continue
        child = dict(task, path=item["path"], size=item.get("bytes"),
                     id=f"{task.get('id')}:{item['path']}")
        try:
            results.append(archive_task(child, state_dir, retry=retry, timeout=timeout))
        except (OSError, RuntimeError, ValueError) as exc:
            results.append({"ok": False, "status": "error", "error": str(exc)})
    ok = bool(results) and all(item.get("ok") is True for item in results)
    status = "error" if not ok else "skipped" if all(item.get("status") == "skipped" for item in results) else "archived"
    aggregate = {"ok": ok, "status": status, "items": results,
                 "idempotency_key": task.get("id")}
    with _ledger_lock(state_dir):
        ledger = _read_ledger(state_dir)
        _update_intent(state_dir, task, aggregate, ledger)
        _write_ledger(state_dir, ledger)
    return aggregate


def _register_file(task: dict[str, Any], state_dir: Path, *, retry: bool, timeout: int | None) -> dict[str, Any]:
    """Archive one completed task and persist a retryable result.

    ``retry`` only bypasses a previous successful ledger entry. It never
    changes the download file and never imports unrelated historical files.
    """
    path, _ = _is_finished_file(task)
    key = str(task.get("archiveKey") or _archive_key(task, path))
    snapshot = _read_ledger(state_dir)
    previous = snapshot["records"].get(key)
    if previous and previous.get("ok") is True and not retry:
        if snapshot.get("intents", {}).get(intent_key(task), {}).get("status") != "archived":
            with _ledger_lock(state_dir):
                _update_intent(state_dir, task, previous)
        return {**previous, "ok": True, "status": "archived", "idempotent": True}
    retry_input = _retry_input(task, path)
    command_data = _command()
    if command_data is None:
        result = {"ok": False, "status": "unavailable", "idempotency_key": key,
                  "error": "未找到 Frame archive_client。可设置 MORA_FRAME_ROOT 或 MORA_FRAME_ARCHIVE_COMMAND。"}
    else:
        command, cwd, environment = command_data
        payload = _payload(task, path, key)
        try:
            completed = subprocess.run(command, input=json.dumps(payload, ensure_ascii=False) + "\n",
                                       text=True, capture_output=True, cwd=str(cwd) if cwd else None,
                                       env=environment, timeout=timeout, check=False)
        except (OSError, subprocess.TimeoutExpired) as exc:
            result = {"ok": False, "status": "error", "idempotency_key": key, "error": str(exc)}
        else:
            result = _parse_response(completed, key)
    result["path"] = str(path)
    result["backend"] = task.get("backend")
    result["task_id"] = task.get("id")
    result["source"] = task.get("source") or task.get("url")
    result["file_identity"] = task.get("fileIdentity")
    result["updated_at"] = time.time()
    with _ledger_lock(state_dir):
        ledger = _read_ledger(state_dir)
        ledger["records"][key] = {**result, "retry_input": retry_input}
        _update_intent(state_dir, task, result, ledger)
        _write_ledger(state_dir, ledger)
    return result


def _parse_response(completed: subprocess.CompletedProcess[str], key: str) -> dict[str, Any]:
    lines = [line.strip() for line in completed.stdout.splitlines() if line.strip()]
    response = None
    for line in reversed(lines):
        try:
            candidate = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(candidate, dict):
            response = candidate
            break
    if completed.returncode != 0:
        detail = (response or {}).get("error") or completed.stderr.strip() or f"Frame archive_client exited {completed.returncode}"
        if isinstance(detail, dict):
            detail = detail.get("message") or json.dumps(detail, ensure_ascii=False)
        return {"ok": False, "status": "error", "idempotency_key": key, "error": str(detail)}
    if not response or response.get("ok") is not True:
        detail = (response or {}).get("error") or "Frame archive_client returned no success"
        if isinstance(detail, dict):
            detail = detail.get("message") or json.dumps(detail, ensure_ascii=False)
        return {"ok": False, "status": "error", "idempotency_key": key,
                "error": str(detail)}
    result = response.get("result")
    if not isinstance(result, dict) or result.get("status") not in {"registered", "already_registered"}:
        status = result.get("status") if isinstance(result, dict) else "invalid_response"
        return {"ok": False, "status": "error", "idempotency_key": key,
                "error": f"Frame 未确认完成入库：{status}"}
    return {"ok": True, "status": "archived", "idempotency_key": key,
            "asset_uuid": (result.get("asset") or {}).get("asset_uuid"),
            "idempotent": result["status"] == "already_registered"}


def _retry_input(task: dict[str, Any], path: Path) -> dict[str, Any]:
    stat = path.stat()
    return {**{k: task[k] for k in COMPLETION_FIELDS if task.get(k) is not None}, "path": str(path),
            "size": stat.st_size, "recorded_mtime_ns": stat.st_mtime_ns, "status": "complete"}


def retry_task(state_dir: Path, key: str, *, timeout: int | None = DEFAULT_TIMEOUT) -> dict[str, Any]:
    ledger = _read_ledger(state_dir)
    record = ledger.get("records", {}).get(key)
    if not isinstance(record, dict) or not record.get("path"):
        raise ValueError("未找到可重试的 Frame 入库记录")
    path = Path(record["path"])
    if not path.is_file():
        raise ValueError("入库重试所需的成品文件已不存在")
    task = dict(record.get("retry_input") or {})
    if task:
        stat = path.stat()
        if stat.st_size != task["size"] or stat.st_mtime_ns != task.get("recorded_mtime_ns"):
            raise ValueError("成品文件在重试前已改变，请在片源管理中核对。")
    else:
        task = {"backend": record.get("backend", "unknown"), "id": record.get("task_id", key),
                "status": "complete", "path": str(path), "name": path.name,
                "source": record.get("source"), "fileIdentity": record.get("file_identity")}
    task["archiveKey"] = key
    return archive_task(task, state_dir, retry=True, timeout=timeout)


def ledger_snapshot(state_dir: Path) -> dict[str, Any]:
    return _read_ledger(state_dir)


def result_for_task(task: dict[str, Any], state_dir: Path, *, ledger: dict[str, Any] | None = None) -> dict[str, Any] | None:
    path = task.get("path")
    if not isinstance(path, str) or not path:
        return None
    try:
        key = _archive_key(task, Path(path))
    except (OSError, ValueError):
        return None
    value = (ledger if ledger is not None else _read_ledger(state_dir)).get("records", {}).get(key)
    return value if isinstance(value, dict) else None
