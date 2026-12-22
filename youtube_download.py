"""Single-video YouTube downloads used by Mora's durable queue."""

from __future__ import annotations

import json
import os
from collections import deque
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import urllib.parse
from typing import Any, Callable, Optional, Sequence, Union


YOUTUBE_HOSTS = frozenset({
    "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
    "youtube-nocookie.com", "www.youtube-nocookie.com",
})
SHORT_HOSTS = frozenset({"youtu.be", "www.youtu.be"})
VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
CONTROL_CHARS = re.compile(r"[\x00-\x1f\x7f]")
MEDIA_EXTENSIONS = frozenset({".mp4", ".webm", ".m4a", ".mp3", ".mkv", ".mov", ".flv", ".avi", ".m4v", ".ts"})


class YouTubeError(RuntimeError):
    """A user-facing failure with bounded, safe diagnostics for the UI."""

    def __init__(self, message: str, *, code: str = "youtube_error",
                 stage: str = "download", upstream: str = "",
                 exit_code: Optional[int] = None):
        super().__init__(message)
        if stage not in {"preview", "download"}:
            raise ValueError("YouTube error stage must be preview or download")
        self.diagnostic = {"code": code, "stage": stage,
                           "upstream": _sanitize_upstream(upstream)}
        if exit_code is not None:
            self.diagnostic["exitCode"] = int(exit_code)

    @property
    def requires_authenticated_session(self) -> bool:
        """Whether retrying once with Mora's saved YouTube session is justified.

        This is deliberately based on the structured extractor code. A generic
        HTTP error, timeout, rate limit, or extractor failure must never cause
        Mora to send the user's account session automatically.
        """
        return requires_authenticated_session(self.diagnostic)


AUTH_REQUIRED_CODES = frozenset({
    "youtube_bot_verification",
    "youtube_login_required",
    "youtube_age_restricted",
    "youtube_private_video",
})


def requires_authenticated_session(value: Any) -> bool:
    """Return true only for explicit YouTube authentication/verification errors.

    ``value`` may be a :class:`YouTubeError` or its serialized diagnostic
    dictionary. The function intentionally ignores human-readable text so a
    warning containing words such as ``sign in`` cannot trigger cookie use.
    """
    diagnostic = value.diagnostic if isinstance(value, YouTubeError) else value
    if not isinstance(diagnostic, dict):
        return False
    return diagnostic.get("code") in AUTH_REQUIRED_CODES


def _sanitize_upstream(output: str, *, limit: int = 1200) -> str:
    """Keep useful extractor text without retaining cookies or signed URLs."""
    lines = []
    for raw in str(output or "").splitlines():
        line = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", raw).strip()
        if line:
            lines.append(line)
    text = "\n".join(lines[-8:])
    text = re.sub(r"(?i)\b(proxy-authorization|authorization|set-cookie|cookie)\s*[:=]\s*[^\n]+",
                  lambda match: match.group(1) + ": <redacted>", text)
    text = re.sub(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+", "Bearer <redacted>", text)

    def redact_url(match):
        value = match.group(0)
        try:
            parsed = urllib.parse.urlsplit(value)
            host = parsed.hostname or "<host>"
            return f"{parsed.scheme}://{host}/<redacted>"
        except ValueError:
            return "<url:redacted>"

    text = re.sub(r"(?i)(?:https?|socks[45]h?)://[^\s<>]+", redact_url, text)
    text = re.sub(
        r"(?i)\b(sig(?:nature)?|token|auth|key|expires?|x-goog-[\w-]+|(?:x-amz|aws)-[\w-]+)\s*=\s*[^\s;&]+",
        lambda match: match.group(1) + "=<redacted>", text)
    return text[:limit]


def _reject_bad_input(source: str) -> str:
    if not isinstance(source, str):
        raise ValueError("YouTube 地址必须是文本。")
    source = source.strip()
    if not source or CONTROL_CHARS.search(source) or any(c.isspace() for c in source):
        raise ValueError("YouTube 地址包含空白或控制字符，请复制完整链接。")
    return source


def video_id(source: str) -> str:
    """Return the case-sensitive ID of one YouTube video URL."""
    return _video_id(*_youtube_url_parts(source))


def _video_id(parsed, host):
    if host in SHORT_HOSTS:
        segments = [part for part in parsed.path.split("/") if part]
        if len(segments) != 1 or not VIDEO_ID.fullmatch(segments[0]):
            raise ValueError("请粘贴 YouTube 视频地址，不要粘贴播放列表或频道地址。")
        return segments[0]

    path = parsed.path.rstrip("/")
    if path in ("", "/", "/watch"):
        values = urllib.parse.parse_qs(parsed.query, keep_blank_values=True).get("v", [])
        if len(values) != 1 or not VIDEO_ID.fullmatch(values[0]):
            raise ValueError("请粘贴 YouTube 视频地址，不要粘贴播放列表或频道地址。")
        return values[0]
    match = re.fullmatch(r"/(?:shorts|embed|live)/([^/?#]+)", path, re.IGNORECASE)
    if match and VIDEO_ID.fullmatch(match[1]):
        return match[1]
    raise ValueError("请粘贴 YouTube 视频地址，不要粘贴播放列表或频道地址。")


def _youtube_url_parts(source: str) -> tuple[urllib.parse.SplitResult, str]:
    """Validate the common URL envelope and return its parsed host."""
    source = _reject_bad_input(source)
    parsed = urllib.parse.urlsplit(source)
    if parsed.scheme.lower() not in ("http", "https") or not parsed.hostname:
        raise ValueError("请粘贴 YouTube 视频或播放列表地址。")
    if parsed.username is not None or parsed.password is not None:
        raise ValueError("YouTube 地址不能包含账号密码。")
    try:
        port = parsed.port
    except ValueError as exc:
        raise ValueError("YouTube 地址端口无效。") from exc
    if port is not None and port not in (80, 443):
        raise ValueError("YouTube 地址端口无效。")
    host = parsed.hostname.rstrip(".").lower()
    if host not in YOUTUBE_HOSTS and host not in SHORT_HOSTS:
        raise ValueError("请粘贴 YouTube 视频或播放列表地址。")
    return parsed, host


def classify_source(source: str) -> dict[str, str]:
    """Classify the pasted page offline, retaining any explicit playlist scope."""
    parsed, host = _youtube_url_parts(source)
    path = parsed.path.rstrip("/").lower()
    lists = urllib.parse.parse_qs(parsed.query, keep_blank_values=True).get("list", [])
    list_id = lists[0] if len(lists) == 1 and re.fullmatch(r"[A-Za-z0-9_-]+", lists[0]) else ""
    playlist_url = "https://www.youtube.com/playlist?list=" + list_id
    if host in YOUTUBE_HOSTS and path == "/playlist":
        if not list_id:
            raise ValueError("请粘贴包含有效 list 参数的 YouTube 播放列表地址。")
        return dict(kind="playlist", id=list_id, protocol="youtube", backend="yt-dlp",
                    source=playlist_url, name="YouTube 播放列表 · " + list_id)
    identifier = _video_id(parsed, host)
    shorts = host in YOUTUBE_HOSTS and path.startswith("/shorts/")
    prefix = "https://www.youtube.com/shorts/" if shorts else "https://www.youtube.com/watch?v="
    result = dict(kind="shorts" if shorts else "video", id=identifier, protocol="youtube",
                  backend="yt-dlp", source=prefix + identifier, name="YouTube · " + identifier)
    if list_id:
        result["playlistSource"] = playlist_url
    return result


def _entry_video_id(entry: dict[str, Any]) -> Optional[str]:
    identifier = str(entry.get("id") or "")
    if VIDEO_ID.fullmatch(identifier):
        return identifier
    for key in ("webpage_url", "original_url", "url"):
        value = entry.get(key)
        if not isinstance(value, str):
            continue
        if VIDEO_ID.fullmatch(value):
            return value
        try:
            return video_id(value)
        except ValueError:
            continue
    return None


def _preview_entry(entry: Any) -> Optional[dict[str, Any]]:
    if not isinstance(entry, dict):
        return None
    availability = str(entry.get("availability") or "").lower()
    if availability in {"private", "unavailable", "needs_auth", "premium_only", "subscriber_only"}:
        return None
    title = str(entry.get("title") or "").strip()
    identifier = _entry_video_id(entry)
    if not identifier or not title or title.lower() in {"[deleted video]", "[private video]"}:
        return None
    duration = entry.get("duration")
    if isinstance(duration, (int, float)) and duration < 0:
        duration = None
    result = {
        "id": identifier,
        "title": title,
    }
    if isinstance(duration, (int, float)):
        result["duration"] = int(duration)
    channel = str(entry.get("channel") or entry.get("uploader") or "")
    if channel:
        result["channel"] = channel
    for key in ("playlist_id", "playlist_title", "playlist_count", "playlist_index"):
        value = entry.get(key)
        if value not in (None, ""):
            result[key] = value
    return result


def preview(source: str, *, executable: Optional[str] = None, timeout: int = 60,
            browser_args: Sequence[str] = (),
            runner: Callable[..., Any] = subprocess.run) -> dict[str, Any]:
    """Resolve a video or playlist for confirmation without downloading media."""
    info = classify_source(source)
    binary = executable or find_executable()
    if not binary:
        raise YouTubeError("未找到 yt-dlp，请先安装 YouTube 下载组件。",
                           code="yt_dlp_missing", stage="preview")
    command = [binary, "--ignore-config", *browser_args, "--skip-download", "--dump-single-json",
               "--flat-playlist", "--no-colors"]
    if info["kind"] != "playlist":
        command.append("--no-playlist")
    runtime = _find_js_runtime()
    if runtime:
        command += ["--js-runtimes", _runtime_spec(runtime)]
    command.append(info["source"])
    try:
        result = runner(command, capture_output=True, text=True, timeout=timeout, check=False,
                        **_extractor_process_options(browser_args))
    except FileNotFoundError as exc:
        raise YouTubeError("未找到 yt-dlp，请先安装 YouTube 下载组件。",
                           code="yt_dlp_missing", stage="preview") from exc
    except subprocess.TimeoutExpired as exc:
        raise YouTubeError("解析 YouTube 链接超时，请稍后重试。",
                           code="youtube_preview_timeout", stage="preview") from exc
    if result.returncode:
        raise _friendly_error(result.stderr or result.stdout, result.returncode,
                              stage="preview")
    try:
        metadata = json.loads(result.stdout)
    except (ValueError, TypeError) as exc:
        raise YouTubeError("无法读取 YouTube 链接内容。",
                           code="youtube_preview_invalid_response", stage="preview",
                           upstream=f"invalid JSON response ({type(exc).__name__})") from exc
    if not isinstance(metadata, dict):
        raise YouTubeError("无法读取 YouTube 链接内容。",
                           code="youtube_preview_invalid_response", stage="preview",
                           upstream=f"invalid response type ({type(metadata).__name__})")
    raw_entries = metadata.get("entries")
    if info["kind"] in ("video", "shorts"):
        fetched_id = _entry_video_id(metadata)
        if fetched_id and fetched_id != info["id"]:
            raise YouTubeError("YouTube 返回的视频与请求地址不一致。",
                               code="youtube_metadata_mismatch", stage="preview")
        raw_entries = [metadata]
    elif not isinstance(raw_entries, list):
        raw_entries = []
    elif metadata.get("_type") == "playlist" and metadata.get("id") \
            and str(metadata["id"]) != info["id"]:
        raise YouTubeError("YouTube 返回的播放列表与请求地址不一致。",
                           code="youtube_metadata_mismatch", stage="preview")
    entries = []
    skipped = 0
    seen_ids: set[str] = set()
    raw_count = len(raw_entries)
    for raw_position, entry in enumerate(raw_entries, start=1):
        normalized = _preview_entry(entry)
        if normalized:
            if info["kind"] == "playlist":
                normalized.setdefault("playlist_id", info["id"])
                normalized.setdefault("playlist_title", metadata.get("title"))
                normalized.setdefault("playlist_count", metadata.get("playlist_count") or raw_count)
                normalized.setdefault("playlist_index", raw_position)
            if normalized["id"] in seen_ids:
                skipped += 1
            else:
                seen_ids.add(normalized["id"])
                entries.append(normalized)
        else:
            skipped += 1
    if not entries:
        raise YouTubeError("没有找到可下载的 YouTube 视频。",
                           code="youtube_no_available_entries", stage="preview")
    title = str(metadata.get("title") or entries[0]["title"])
    uploader = str(metadata.get("uploader") or metadata.get("channel") or "")
    result = {
        "kind": info["kind"],
        "source": info["source"],
        "title": title,
        "entries": entries,
        "skipped": skipped,
    }
    if info.get("playlistSource"):
        result["playlistSource"] = info["playlistSource"]
    if uploader:
        result["channel"] = uploader
    duration = metadata.get("duration")
    if info["kind"] in ("video", "shorts") and isinstance(duration, (int, float)):
        result["duration"] = int(duration)
    return result


def check_session_media(source: str, *, browser_args: Sequence[str] = (),
                        timeout: int = 90,
                        runner: Callable[..., Any] = subprocess.run) -> dict[str, Any]:
    """Verify that one real YouTube media response can be received.

    This is an explicit diagnostic probe. It writes only to a temporary
    directory and never creates a Mora queue task or a persistent output file.
    A playlist is resolved first and only its first usable entry is probed.
    """
    info = classify_source(source)
    probe_url = info["source"]
    if info["kind"] == "playlist":
        resolved = preview(source, browser_args=browser_args, timeout=timeout,
                           runner=runner)
        probe_url = "https://www.youtube.com/watch?v=" + resolved["entries"][0]["id"]
    else:
        probe_url = "https://www.youtube.com/watch?v=" + info["id"]
    binary = find_executable()
    if not binary:
        raise YouTubeError("未找到 yt-dlp，请先安装 YouTube 下载组件。",
                           code="yt_dlp_missing", stage="preview")
    ffprobe = _find_ffprobe()
    if not ffprobe:
        raise YouTubeError("未找到 ffprobe，暂时无法校验视频流。仍可直接下载。",
                           code="youtube_session_check_inconclusive", stage="preview")
    with tempfile.TemporaryDirectory(prefix="mora-youtube-check-") as temporary:
        template = str(Path(temporary) / "probe.%(ext)s")
        command = [binary, "--ignore-config", *browser_args, "--no-playlist", "--no-cache-dir",
                   "--no-overwrites", "--format", "best[ext=mp4]/best/bestvideo",
                   "--socket-timeout", "15", "--retries", "0", "--fragment-retries", "0",
                   "--extractor-retries", "0", "--file-access-retries", "0", "--output", template]
        ffmpeg = _find_ffmpeg()
        if ffmpeg:
            command += ["--ffmpeg-location", ffmpeg, "--download-sections", "*0-5"]
        else:
            command.append("--test")
        runtime = _find_js_runtime()
        if runtime:
            command += ["--js-runtimes", _runtime_spec(runtime)]
        command.append(probe_url)
        try:
            result = runner(command, capture_output=True, text=True, timeout=timeout,
                            check=False, **_extractor_process_options(browser_args))
        except FileNotFoundError as exc:
            raise YouTubeError("未找到 yt-dlp，请先安装 YouTube 下载组件。",
                               code="yt_dlp_missing", stage="preview") from exc
        except subprocess.TimeoutExpired as exc:
            raise YouTubeError("验证 YouTube 登录会话超时，请稍后重试。",
                               code="youtube_session_check_timeout", stage="preview") from exc
        if result.returncode:
            raise _friendly_error(result.stderr or result.stdout, result.returncode,
                                  stage="preview")
        files = [path for path in Path(temporary).iterdir()
                 if path.is_file() and not path.is_symlink()
                 and path.suffix.lower() in MEDIA_EXTENSIONS]
        if not files:
            raise YouTubeError("验证完成但没有收到视频数据。",
                               code="youtube_session_check_no_media", stage="preview",
                               upstream=result.stdout or result.stderr,
                               exit_code=result.returncode)
        # We request one combined format (or one video stream). Intermediate
        # files and bytes from an HTML response cannot prove media access.
        if len(files) != 1:
            raise YouTubeError("样本输出不明确，无法确认收到视频流。", code="youtube_session_check_inconclusive", stage="preview")
        codec = _verify_media_file(files[0], ffprobe)
        return {"message": "已实际收到视频数据，可以重试下载。", "sampleBytes": files[0].stat().st_size,
                "mediaProbe": "ffprobe", "videoCodec": codec}


def _find_ffprobe() -> Optional[str]:
    for candidate in (shutil.which("ffprobe"), "/opt/homebrew/bin/ffprobe",
                      "/usr/local/bin/ffprobe"):
        if candidate and Path(candidate).is_file() and os.access(candidate, os.X_OK):
            return candidate
    return None


def _verify_media_file(path: Path, ffprobe: str) -> str:
    try:
        result = subprocess.run([ffprobe, "-v", "error", "-of", "json", "-count_packets",
                                 "-select_streams", "v", "-show_entries",
                                 "stream=codec_name,nb_read_packets:stream_disposition=attached_pic:format=format_name",
                                 str(path)], capture_output=True, text=True, timeout=15, check=False)
    except (subprocess.TimeoutExpired, OSError) as exc:
        raise YouTubeError("媒体文件校验未完成，无法确认验证结果。", code="youtube_session_check_inconclusive",
                           stage="preview", upstream=str(exc)) from exc
    if result.returncode:
        raise YouTubeError("收到的媒体样本无法解析，暂时无法确认视频流。", code="youtube_session_check_invalid_media",
                           stage="preview", upstream=result.stderr, exit_code=result.returncode)
    metadata = json.loads(result.stdout)
    containers = set(metadata.get("format", {}).get("format_name", "").split(","))
    if containers.intersection({"mov", "mp4", "webm", "matroska", "mpegts", "mpeg", "flv", "avi", "ogg"}):
        for stream in metadata.get("streams", []):
            packets = str(stream.get("nb_read_packets", ""))
            codec = stream.get("codec_name")
            if (codec and codec != "unknown" and not stream.get("disposition", {}).get("attached_pic")
                    and packets.isdigit() and int(packets) > 0):
                return codec
    raise YouTubeError("样本中没有可识别的视频数据包，暂时无法确认视频流。",
                       code="youtube_session_check_invalid_media", stage="preview")


def _path_from_env(name: str) -> Optional[str]:
    value = os.environ.get(name, "").strip()
    if not value:
        return None
    path = Path(value).expanduser()
    if path.is_file() and os.access(path, os.X_OK):
        return str(path)
    return shutil.which(value)


def find_executable() -> Optional[str]:
    """Find Mora's private yt-dlp runtime or an installed executable."""
    configured = _path_from_env("P2P_YTDLP_BIN")
    if configured:
        return configured
    for candidate in (
        Path.home() / ".local/share/p2p-downloader/runtime/bin/yt-dlp",
        shutil.which("yt-dlp"),
        Path.home() / ".local/bin/yt-dlp",
        Path("/opt/homebrew/bin/yt-dlp"),
        Path("/usr/local/bin/yt-dlp"),
    ):
        if candidate and Path(candidate).is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return None


def _find_ffmpeg() -> Optional[str]:
    configured = _path_from_env("P2P_FFMPEG_BIN")
    if configured:
        return configured
    for candidate in (shutil.which("ffmpeg"), "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"):
        if candidate and Path(candidate).is_file() and os.access(candidate, os.X_OK):
            return candidate
    return None


def _find_js_runtime() -> Optional[str]:
    configured = os.environ.get("P2P_YTDLP_JS_RUNTIME", "").strip()
    if configured:
        path = _path_from_env("P2P_YTDLP_JS_RUNTIME") or shutil.which(configured)
        if path:
            return path
    for name in ("deno", "node", "bun", "qjs", "quickjs"):
        path = shutil.which(name)
        if path:
            return path
    return None


def _runtime_spec(runtime: str) -> str:
    if re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:.+", runtime) and not Path(runtime).exists():
        return runtime
    name = Path(runtime).name.lower()
    return f"{'qjs' if name == 'quickjs' else name}:{runtime}"


def _extractor_process_options(browser_args: Sequence[str]) -> dict:
    # Only Mora's workers inherit the master grant. The external extractor
    # gets at most its own disposable cookie jar for one authenticated retry.
    env = os.environ.copy()
    env.pop("MORA_YOUTUBE_SESSION_FD", None)
    options = {"env": env}
    if len(browser_args) == 2 and browser_args[0] == "--cookies":
        match = re.fullmatch(r"/dev/fd/(\d+)", browser_args[1])
        if match:
            options["pass_fds"] = (int(match[1]),)
    return options


def _build_command(source: str, browser_args: Sequence[str] = ()) -> list[str]:
    executable = find_executable()
    if not executable:
        raise YouTubeError(
            "未找到 yt-dlp，请先安装 yt-dlp 下载组件。macOS 可运行 brew install yt-dlp ffmpeg deno。",
            code="yt_dlp_missing", stage="download"
        )
    ffmpeg = _find_ffmpeg()
    runtime = _find_js_runtime()
    command = [
        executable, "--ignore-config", *browser_args, "--no-playlist", "--no-simulate", "--newline",
        "--no-colors", "--no-overwrites", "--continue", "--windows-filenames", "--progress",
        # Keep staging names stable for existing partials. publish() chooses
        # the user-facing filename only after the finished media is available.
        "--output", "%(title).150B [%(id)s].%(ext)s",
        "--progress-template",
        "download:MORA_PROGRESS\t%(progress.downloaded_bytes)s\t%(progress.total_bytes)s\t%(progress.total_bytes_estimate)s\t%(progress._speed_str)s\t%(progress._percent_str)s\t%(progress.eta)s",
        "--print", "before_dl:MORA_TITLE\t%(id)s\t%(title)j",
        "--print", "after_move:MORA_OUTPUT\t%(filepath)j\t%(id)s\t%(title)j\t%(ext)s",
    ]
    if ffmpeg:
        command += [
            "--format", "bestvideo*+bestaudio/best", "--merge-output-format", "mp4",
            "--ffmpeg-location", ffmpeg, "--format-sort", "vcodec:h264,acodec:aac",
        ]
    else:
        command += ["--format", "best[ext=mp4]/best", "--format-sort", "vcodec:h264,acodec:aac"]
    if runtime:
        command += ["--js-runtimes", _runtime_spec(runtime)]
    command.append(source)
    return command


def _numeric_bytes(value: str) -> Optional[int]:
    value = str(value or "").strip()
    if not value or value.upper() in ("NA", "N/A", "NONE"):
        return None
    try:
        return max(0, int(float(value)))
    except (TypeError, ValueError):
        return None


def _marker_value(value: str) -> str:
    try:
        decoded = json.loads(value)
    except (TypeError, ValueError):
        return value
    return decoded if isinstance(decoded, str) else value


def _event(line: str) -> Optional[dict[str, Any]]:
    text = line.strip()
    if text.startswith("MORA_TITLE\t"):
        fields = text.split("\t", 2)
        if len(fields) == 3:
            return {"status": "active", "id": fields[1], "title": _marker_value(fields[2]),
                    "detail": "已获取视频信息"}
        return None
    if text.startswith("MORA_PROGRESS\t"):
        fields = text.split("\t")
        if len(fields) < 4:
            return None
        downloaded = _numeric_bytes(fields[1])
        total = _numeric_bytes(fields[2]) or _numeric_bytes(fields[3])
        event: dict[str, Any] = {"status": "active", "detail": text}
        if downloaded is not None:
            event["completedBytes"] = downloaded
        if total is not None:
            event["size"] = total
            if downloaded is not None:
                event["progress"] = min(100.0, max(0.0, downloaded * 100.0 / total))
        if len(fields) > 4 and fields[4].strip() not in ("", "NA", "N/A"):
            event["speed"] = fields[4].strip()
        if len(fields) > 5:
            match = re.fullmatch(r"\s*(\d+(?:\.\d+)?)%\s*", fields[5])
            if match:
                event["progress"] = min(100.0, max(0.0, float(match[1])))
        if len(fields) > 6 and fields[6].strip() not in ("", "NA", "N/A"):
            event["eta"] = fields[6].strip()
        return event
    if text.startswith("MORA_OUTPUT\t"):
        fields = text.split("\t", 4)
        if len(fields) >= 2:
            event = {"status": "verifying", "detail": "正在整理视频文件",
                     "path": _marker_value(fields[1])}
            if len(fields) > 2:
                event["id"] = fields[2]
            if len(fields) > 3:
                event["title"] = _marker_value(fields[3])
            if len(fields) > 4:
                event["ext"] = fields[4]
            return event
    return None


NO_DATA_BLOCKS = "下载器未收到数据块，尚未确认完成。"


def _friendly_error(output: str, returncode: int, *, stage: str = "download") -> YouTubeError:
    # yt-dlp interleaves progress, warnings and the final error on its output.
    # A warning or a video title can mention sign-in while the actual error is unrelated.
    lines = [line for line in map(str.strip, output.splitlines())
             if line and not line.startswith(("MORA_", "{", '["', "<html", "<!DOCTYPE"))]
    fatal = [line for line in lines if re.match(r"(?i)^(?:error:|yt-dlp: error:)", line)]
    plain = [line for line in lines if not line.lower().startswith(("warning:", "debug:", "["))]
    cause = _sanitize_upstream((fatal or plain or [""])[-1])
    lowered = cause.lower()
    context = (fatal or plain)[-1] if cause else "\n".join(lines[-8:])
    # A generic failure can mention signing in as a suggestion. Only an
    # explicit access requirement from the extractor authorizes account use.
    reason = re.sub(r"^(?:yt-dlp: )?error:\s*", "", lowered)
    reason = re.sub(r"^\[youtube(?::tab)?\]\s*(?:[^ :]+:\s*)?", "", reason)
    if re.search(r"http(?: error)?[ :]+429\b|too many requests", lowered):
        code = "youtube_rate_limited"
        message = "YouTube 暂时限制了请求，请稍后重试。"
    elif re.search(r"http(?: error)?[ :]+403\b|\b403 forbidden", lowered):
        code = "youtube_http_403"
        message = "YouTube 拒绝了下载请求（HTTP 403）。"
    elif "ffmpeg" in lowered and ("not found" in lowered or "missing" in lowered):
        code = "ffmpeg_missing"
        message = "缺少 ffmpeg，无法合并视频和音频。macOS 可运行 brew install yt-dlp ffmpeg deno。"
    elif re.search(r"timed out|network is unreachable|connection (?:reset|refused)|name or service not known|could not resolve|nodename nor servname", lowered):
        code = "youtube_network"
        message = "无法连接 YouTube，请检查网络后重试。"
    elif re.search(r"not (?:made )?available in your (?:country|region)|geo(?:graphically)?[- ]restricted", lowered):
        code = "youtube_geo_restricted"
        message = "YouTube 提示此视频在当前地区不可用。"
    elif re.search(r"(?:^|[.!?] )sign in to confirm (?:you['’]re|you are) not a bot\b", reason):
        code = "youtube_bot_verification"
        message = "YouTube 要求登录以完成人机验证，当前请求被拦截。"
    elif re.search(r"(?:^|[.!?] )(?:sign in to confirm your age|age_check_required|(?:this (?:video|content) is )?age[- ]restricted)\b", reason):
        code = "youtube_age_restricted"
        message = "此视频需要年龄验证，当前无法下载。"
    elif re.search(r"(?:^|[.!?] )(?:private video|this video is private|this is a private video)(?:[.!;:]|$)", reason):
        code = "youtube_private_video"
        message = "YouTube 将此视频标记为私享。"
    elif re.search(r"(?:^|[.!?] )(?:(?:please )?sign in(?: to (?:watch|view|access|continue)\b|[.!]|$)|(?:login|authentication) (?:is )?required\b|(?:this (?:video|content) )?requires (?:a )?login\b|you must (?:be (?:signed|logged) in|sign in|log in) to (?:watch|view|access|continue)\b)", reason):
        code = "youtube_login_required"
        message = "此视频需要登录后才能下载。"
    elif "did not get any data blocks" in lowered:
        code = "youtube_no_data_blocks"
        message = NO_DATA_BLOCKS
    elif "video unavailable" in lowered:
        code = "youtube_unavailable"
        message = "YouTube 报告此视频不可用。"
    elif cause:
        code = "youtube_extractor_failed"
        detail = cause.removeprefix("ERROR:").strip()
        message = f"YouTube 下载失败：{detail}"
    else:
        code = "youtube_process_failed"
        message = f"YouTube 下载失败（退出码 {returncode}）。"
    return YouTubeError(message, code=code, stage=stage, upstream=context,
                        exit_code=returncode)


def run(source: str, staging_dir: Union[Path, str], *,
        browser_args: Sequence[str] = (),
        on_event: Optional[Callable[[dict[str, Any]], None]] = None,
        popen: Callable[..., Any] = subprocess.Popen) -> dict[str, Any]:
    """Run one yt-dlp download into a task-owned staging directory.

    Events contain active title and byte progress.  Completion is returned to
    the bridge after exact output verification.  No complete event is emitted
    here because the bridge must publish the file before durable completion.
    """
    identifier = video_id(source)
    normalized = "https://www.youtube.com/watch?v=" + identifier
    directory = Path(staging_dir).expanduser().absolute()
    directory.mkdir(parents=True, exist_ok=True)
    try:
        # Let yt-dlp sanitize the media filename, while the OS selects the
        # working directory literally (e.g. an external folder containing | or %).
        process = popen(_build_command(normalized, browser_args), cwd=directory, stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT, text=True, bufsize=1, **_extractor_process_options(browser_args))
    except FileNotFoundError as exc:
        raise YouTubeError(
            "未找到 yt-dlp，请先安装 yt-dlp 下载组件。macOS 可运行 brew install yt-dlp ffmpeg deno。",
            code="yt_dlp_missing", stage="download"
        ) from exc

    output = deque(maxlen=64)
    moved: Optional[Path] = None
    title = ""
    if process.stdout is not None:
        for line in process.stdout:
            output.append(line)
            event = _event(line)
            if not event:
                continue
            if event.get("path"):
                moved = directory / Path(event["path"])
            if event.get("title"):
                title = str(event["title"])
            if on_event:
                on_event(event)
    returncode = process.wait()
    if returncode:
        raise _friendly_error("".join(output), returncode)
    if moved is None:
        raise YouTubeError("yt-dlp 已退出，但没有找到已完成的视频文件。",
                           code="youtube_output_missing", stage="download",
                           upstream="".join(output), exit_code=returncode)
    try:
        if moved.is_symlink():
            raise YouTubeError("yt-dlp 返回了符号链接输出，未登记为完成。",
                               code="youtube_output_symlink", stage="download",
                               upstream=str(moved), exit_code=returncode)
        final = moved.resolve(strict=True)
        final.relative_to(directory.resolve())
        stat = final.lstat()
    except YouTubeError:
        raise
    except (OSError, ValueError) as exc:
        raise YouTubeError("yt-dlp 返回了下载目录之外或不存在的文件。",
                           code="youtube_output_outside_staging", stage="download",
                           upstream=str(moved)) from exc
    if final.is_symlink() or not final.is_file() or stat.st_size <= 0:
        raise YouTubeError("yt-dlp 返回的输出文件无效，未登记为完成。",
                           code="youtube_output_invalid", stage="download",
                           upstream=str(final))
    return {
        "id": identifier, "title": title, "path": str(final), "name": final.name,
        "size": stat.st_size, "completedBytes": stat.st_size,
    }
