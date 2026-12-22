"""Resumable, verified transfer of a confirmed X media entry."""

from __future__ import annotations

import json
import http.client
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import time
from typing import Any, Callable, Mapping
from urllib import error as urlerror
from urllib import request as urlrequest
from urllib.parse import urlsplit

from x_media import XMediaError, preview as resolve_preview

USER_AGENT = "Mora/0.5"
READ_SIZE = 256 * 1024
EVENT_INTERVAL = 0.25
EVENT_BYTES = 4 * 1024 * 1024
EXPIRY_CODES = frozenset({403, 404, 410})
LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
CDN_HOST = "video.twimg.com"
CONTENT_RANGE = re.compile(r"^bytes (\d+)-(\d+)/(\d+|\*)$")
MEDIA_EXTENSIONS = frozenset({".mp4", ".m4v", ".mov", ".webm", ".mkv", ".avi", ".ts"})
MAX_FILENAME_BYTES = 180


def _diagnostic(exc: BaseException) -> str:
    raw = str(exc).replace("\x00", " ").strip()
    raw = re.sub(r"(?i)(cookie|authorization|proxy-authorization)\s*[:=][^\n]+",
                 lambda match: match.group(1) + ": <redacted>", raw)
    return re.sub(r"(?i)(?:https?|socks[45]h?)://[^\s<>]+", "<url:redacted>", raw)[:1200]


def _error(message: str, code: str, exc: BaseException | None = None) -> XMediaError:
    return XMediaError(message, code=code, stage="download", upstream=_diagnostic(exc) if exc else "")


def file_identity(path: Path) -> list[int]:
    stat = path.lstat()
    if path.is_symlink() or not path.is_file():
        raise _error("X 临时文件不是普通文件。", "x_partial_invalid")
    return [int(stat.st_dev), int(stat.st_ino), int(stat.st_size), int(stat.st_mtime_ns)]


def stage_identity(path: Path) -> list[int]:
    stat = path.lstat()
    if path.is_symlink() or not path.is_dir():
        raise _error("X 临时目录不是普通目录。", "x_stage_invalid")
    return [int(stat.st_dev), int(stat.st_ino)]


def stable_name(record: Mapping[str, Any]) -> str:
    raw = str(record.get("xFilename") or record.get("name") or record.get("title") or record.get("media_id") or record.get("id") or "X video")
    raw = re.sub(r"[\x00-\x1f\x7f]+", " ", raw)
    raw = re.sub(r"\s+", " ", raw).strip().rstrip(". ")
    raw = re.sub(r'[\\/:*?"<>|]+', "_", raw).strip(". ")
    suffix = Path(raw).suffix.lower()
    if suffix == ".mp4":
        name = raw
    elif suffix in MEDIA_EXTENSIONS:
        name = raw[:-len(suffix)] + ".mp4"
    else:
        name = raw + ".mp4"
    encoded = name.encode("utf-8")
    if len(encoded) > MAX_FILENAME_BYTES:
        stem, extension = name.rsplit(".", 1)
        room = max(1, MAX_FILENAME_BYTES - len(("." + extension).encode("utf-8")))
        name = stem.encode("utf-8")[:room].decode("utf-8", "ignore") + "." + extension
    if not name or name in {".", "..", ".mp4"}:
        raise _error("X 视频文件名不安全。", "x_invalid_filename")
    return name


def _validate_url(value: str, *, allow_hosts: set[str] | None = None) -> str:
    try:
        parts = urlsplit(value)
        port = parts.port
    except (TypeError, ValueError) as exc:
        raise _error("X 视频地址无效。", "x_invalid_media_url", exc) from exc
    host = (parts.hostname or "").lower().rstrip(".")
    allowed = allow_hosts or {CDN_HOST}
    valid_port = port in (None, 443) if host == CDN_HOST else host in LOOPBACK_HOSTS and port is not None
    if ((parts.scheme != "https" and not (allow_hosts and host in LOOPBACK_HOSTS and parts.scheme == "http"))
            or host not in allowed or parts.username is not None or parts.password is not None
            or not parts.path.lower().endswith(".mp4") or not valid_port):
        raise _error("X 视频地址不是受信任的官方 MP4 地址。", "x_invalid_media_url")
    return value


class _RedirectHandler(urlrequest.HTTPRedirectHandler):
    def __init__(self, allowed_hosts: set[str] | None = None):
        super().__init__()
        self.allowed_hosts = allowed_hosts

    def redirect_request(self, request, file, code, message, headers, newurl):
        checked = _validate_url(newurl, allow_hosts=self.allowed_hosts)
        redirected = super().redirect_request(request, file, code, message, headers, checked)
        if redirected is None:
            raise _error("X 视频重定向未返回有效请求。", "x_redirect_invalid")
        return redirected


def _open(url: str, offset: int, *, timeout: float, opener=None, allow_hosts=None):
    checked = _validate_url(url, allow_hosts=allow_hosts)
    headers = {"User-Agent": USER_AGENT, "Accept-Encoding": "identity"}
    if offset:
        headers["Range"] = f"bytes={offset}-"
    request = urlrequest.Request(checked, headers=headers)
    if opener is None:
        # Leave proxy selection to urllib's normal environment/system policy.
        opener = urlrequest.build_opener(_RedirectHandler(allow_hosts))
    return opener.open(request, timeout=timeout)


def _content_range(value: str | None) -> tuple[int, int, int | None] | None:
    if not value:
        return None
    match = CONTENT_RANGE.fullmatch(value.strip())
    if not match:
        return None
    return int(match[1]), int(match[2]), None if match[3] == "*" else int(match[3])


def _unsatisfied_range(value: str | None) -> int | None:
    match = re.fullmatch(r"bytes \*/(\d+)", str(value or "").strip())
    return int(match[1]) if match else None


def _size_from_response(response, offset: int) -> tuple[int, int | None]:
    raw_status = getattr(response, "status", None)
    status = int(raw_status if raw_status is not None else response.getcode())
    try:
        body_size = int(response.headers["Content-Length"]) if response.headers.get("Content-Length") is not None else None
    except (TypeError, ValueError) as exc:
        raise _error("X 视频服务器返回了无效 Content-Length。", "x_invalid_response", exc) from exc
    if status == 206:
        parsed = _content_range(response.headers.get("Content-Range"))
        if parsed is None or parsed[0] != offset or parsed[1] < parsed[0]:
            raise _error("X 视频服务器返回了无效 Content-Range。", "x_invalid_range")
        expected_body = parsed[1] - parsed[0] + 1
        if body_size is not None and body_size != expected_body:
            raise _error("X 视频 Content-Length 与 Content-Range 不一致。", "x_invalid_range")
        return status, parsed[2]
    if status == 200:
        if offset:
            raise _error("X 视频服务器忽略断点 Range，请稍后重试。", "x_range_unsupported")
        return status, body_size
    raise _error(f"X 视频服务器返回 HTTP {status}。", "x_http_error")


def _default_resolve(record: Mapping[str, Any]) -> Mapping[str, Any]:
    source = record.get("source") or record.get("source_url")
    if not isinstance(source, str) or not source:
        raise _error("X 任务缺少原帖地址，无法重新解析。", "x_source_missing")
    media_id = str(record.get("media_id") or record.get("mediaID") or record.get("id") or "")
    data = resolve_preview(source)
    for entry in data.get("entries", []):
        if str(entry.get("id") or entry.get("media_id") or "") == media_id:
            return entry
    raise _error("X 重新解析没有找到原媒体。", "x_media_not_found")


def _resolve_same_media(record: Mapping[str, Any], resolver: Callable[[Mapping[str, Any]], Any] | None):
    result = (resolver or _default_resolve)(record)
    media_id = str(record.get("media_id") or record.get("mediaID") or record.get("id") or "")
    if isinstance(result, Mapping):
        replacement_id = str(result.get("media_id") or result.get("mediaID") or result.get("id") or "")
        replacement_url = result.get("url") or result.get("media_url")
        if not media_id or replacement_id != media_id:
            raise _error("X 重新解析返回了不同的媒体。", "x_media_identity_changed")
        if not isinstance(replacement_url, str):
            raise _error("X 重新解析没有返回媒体地址。", "x_resolve_invalid")
        return replacement_url
    raise _error("X 重新解析没有返回可核对的媒体。", "x_media_identity_unknown")


def verify_file(path: str | Path, *, ffprobe: str | None = None, timeout: float = 30) -> dict[str, Any]:
    target = Path(path)
    if target.suffix.lower() != ".mp4" or not target.is_file() or target.is_symlink() or target.stat().st_size <= 0:
        raise _error("X 输出文件无效。", "x_output_invalid")
    binary = ffprobe or shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"
    if not Path(binary).is_file() or not os.access(binary, os.X_OK):
        raise _error("未找到 ffprobe，无法验证 X 视频。", "x_ffprobe_missing")
    try:
        result = subprocess.run([binary, "-v", "error", "-show_entries", "format=duration:stream=codec_type,codec_name,width,height", "-of", "json", str(target)], capture_output=True, text=True, timeout=timeout, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise _error("ffprobe 验证 X 视频失败。", "x_ffprobe_error", exc) from exc
    if result.returncode:
        raise _error("ffprobe 无法解析 X 输出文件。", "x_ffprobe_invalid", result.stderr)
    try:
        metadata = json.loads(result.stdout)
        streams = metadata.get("streams", [])
        duration = float((metadata.get("format") or {}).get("duration") or 0)
    except (TypeError, ValueError, json.JSONDecodeError) as exc:
        raise _error("ffprobe 返回了无效结果。", "x_ffprobe_invalid", exc) from exc
    videos = [item for item in streams if isinstance(item, Mapping) and item.get("codec_type") == "video"]
    if not videos or not math.isfinite(duration) or duration <= 0:
        raise _error("X 输出文件缺少有效视频轨道或时长。", "x_ffprobe_invalid")
    video = videos[0]
    return {"duration_seconds": duration, "width": video.get("width"), "height": video.get("height"), "codec_name": video.get("codec_name"), "size": target.stat().st_size}


def run(record: Mapping[str, Any], stage: str | Path, *, on_event: Callable[[dict[str, Any]], None] | None = None,
        pause_file: str | Path | None = None, resolver: Callable[[Mapping[str, Any]], Any] | None = None,
        opener=None, verify: bool = True, ffprobe: str | None = None, timeout: float = 30,
        max_retries: int = 1, allow_hosts: set[str] | None = None) -> dict[str, Any]:
    """Transfer one confirmed X entry and retain partial bytes on failure."""
    stage_dir = Path(stage).expanduser().resolve()
    if pause_file and Path(pause_file).exists():
        raise _error("X 下载已暂停。", "x_paused")
    target = stage_dir / stable_name(record)
    restart_target = target.with_name(".restart-" + target.name)
    for partial in (target, restart_target):
        if partial.is_symlink() or (partial.exists() and not partial.is_file()):
            raise _error("X 输出路径不是普通文件。", "x_output_invalid")
    transfer_target = restart_target if restart_target.exists() else target
    if record.get("stageIdentity"):
        import engine
        if not engine.matches_download_identity(stage_dir, record["stageIdentity"], stage_identity(stage_dir),
                                                record.get("volumeUUID"), allow_legacy_remount=True):
            raise _error("X 断点目录身份发生变化。", "x_partial_identity")
    url = str(record.get("mediaURL") or record.get("media_url") or record.get("url") or "")
    if not url:
        raise _error("X 任务缺少媒体地址。", "x_media_url_missing")
    media_id = str(record.get("media_id") or record.get("mediaID") or record.get("id") or "")
    checkpoint = record.get("xCheckpoint") or record.get("mediaCheckpoint") or {}
    if checkpoint and str(checkpoint.get("media_id") or media_id) != media_id:
        raise _error("X 断点媒体身份不匹配。", "x_media_identity_changed")
    resolved_once = False
    for attempt in range(max(0, int(max_retries)) + 1):
        if pause_file and Path(pause_file).exists():
            raise _error("X 下载已暂停。", "x_paused")
        attempt_offset = transfer_target.stat().st_size if transfer_target.exists() else 0
        try:
            try:
                response = _open(url, attempt_offset, timeout=timeout, opener=opener, allow_hosts=allow_hosts)
            except urlerror.HTTPError as exc:
                exc.close()
                if exc.code == 416:
                    total = _unsatisfied_range(exc.headers.get("Content-Range"))
                    if attempt_offset and total == attempt_offset and checkpoint.get("url_path", urlsplit(url).path) == urlsplit(url).path:
                        verification = verify_file(transfer_target, ffprobe=ffprobe, timeout=timeout) if verify else None
                        if transfer_target != target:
                            os.replace(transfer_target, target)
                        return {"path": str(target), "size": total, "completedBytes": total, "verification": verification,
                                "media_id": media_id, "fileIdentity": file_identity(target),
                                "stageIdentity": stage_identity(stage_dir), "progress": 100.0}
                    raise _error("X 视频服务器返回了无法恢复的 Range。", "x_invalid_range", exc) from exc
                if exc.code in EXPIRY_CODES and not resolved_once and attempt < max_retries:
                    resolved_once = True
                    try:
                        url = _resolve_same_media(record, resolver)
                    except XMediaError as failure:
                        raise XMediaError(str(failure), code=failure.diagnostic["code"], stage="download",
                                          upstream=failure.diagnostic.get("upstream", "")) from failure
                    continue
                raise _error(f"X 视频服务器返回 HTTP {exc.code}。", "x_http_error", exc) from exc
            try:
                if attempt_offset and response.status == 200:
                    # Use the full response and preserve the original partial until verified.
                    transfer_target = restart_target
                    attempt_offset = 0
                _, total = _size_from_response(response, attempt_offset)
                etag = response.headers.get("ETag")
                variant = urlsplit(url).path
                if attempt_offset:
                    changed = (
                        (checkpoint.get("etag") and checkpoint["etag"] != etag)
                        or (checkpoint.get("url_path") and checkpoint["url_path"] != variant)
                        or (total is not None and checkpoint.get("total") not in (None, total))
                    )
                    if changed:
                        # Fetch the current representation from byte zero, retaining the old partial.
                        response.close()
                        response = _open(url, 0, timeout=timeout, opener=opener, allow_hosts=allow_hosts)
                        _, total = _size_from_response(response, 0)
                        attempt_offset = 0
                        transfer_target = restart_target
                        etag = response.headers.get("ETag")
                checkpoint = {"media_id": media_id, "etag": etag, "url_path": variant, "total": total}
                if on_event:
                    on_event({"status": "active", "xCheckpoint": checkpoint, "xFilename": target.name, "mediaURL": url})
            except Exception:
                response.close()
                raise
            started = time.monotonic()
            last_event_at = 0.0
            last_event_bytes = attempt_offset
            event_title_sent = False
            with response, transfer_target.open("ab" if attempt_offset else "wb") as stream:
                while True:
                    if pause_file and Path(pause_file).exists():
                        raise _error("X 下载已暂停。", "x_paused")
                    block = response.read(READ_SIZE)
                    if not block:
                        break
                    stream.write(block)
                    stream.flush()
                    completed = stream.tell()
                    elapsed = max(time.monotonic() - started, .001)
                    if on_event and (completed == total or elapsed - last_event_at >= EVENT_INTERVAL or completed - last_event_bytes >= EVENT_BYTES):
                        speed = (completed - attempt_offset) / elapsed
                        on_event({"status": "active", "size": total or 0, "completedBytes": completed,
                                  "progress": completed / total * 100 if total else 0,
                                  "speed": f"{speed / 1024:.1f} KiB/s", "speedBytesPerSecond": speed,
                                  "title": (record.get("name") or record.get("title") or "") if not event_title_sent else ""})
                        event_title_sent = True
                        last_event_at, last_event_bytes = elapsed, completed
            completed = transfer_target.stat().st_size
            if total is not None and completed != total:
                raise _error(f"X 视频未完整传输（收到 {completed} / {total} 字节）。", "x_incomplete_transfer")
            verification = verify_file(transfer_target, ffprobe=ffprobe, timeout=timeout) if verify else None
            if transfer_target != target:
                os.replace(transfer_target, target)
            return {"path": str(target), "name": target.name, "size": completed, "completedBytes": completed, "progress": 100.0, "media_id": media_id, "stageIdentity": stage_identity(stage_dir), "fileIdentity": file_identity(target), "xCheckpoint": checkpoint, "verification": verification, "url": url}
        except XMediaError:
            raise
        except KeyboardInterrupt as exc:
            raise _error("X 下载已中断，已保留部分文件。", "x_interrupted", exc) from exc
        except (http.client.HTTPException, urlerror.URLError, TimeoutError, OSError) as exc:
            if attempt < max(0, int(max_retries)):
                time.sleep(min(2 ** attempt, 4))
                continue
            raise _error("X 视频传输失败。", "x_transfer_error", exc) from exc
