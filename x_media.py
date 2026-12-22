"""Public X post media resolution for Mora.

This module deliberately resolves public posts through FxTwitter's metadata
endpoint. It does not read browser cookies, private configuration, or an X
account session. The returned preview contains one entry per video or GIF, so
the caller can show a confirmation sheet before queueing any transfer.
"""

from __future__ import annotations

from datetime import datetime, timezone
import json
import math
import os
import re
import subprocess
import sys
from typing import Any, Callable, Mapping
from urllib import error as urlerror
from urllib import request as urlrequest
from urllib.parse import urlsplit, urlunsplit


X_HOSTS = frozenset(
    f"{prefix}{host}"
    for host in ("x.com", "twitter.com")
    for prefix in ("", "www.", "m.", "mobile.")
)
POST_PATH = re.compile(
    r"/(?:[A-Za-z0-9_]+/status|i/web/status)/(\d+)(?:/video/([1-9]\d*))?/?$"
)
MEDIA_HOST = "video.twimg.com"
MEDIA_VIDEO_TYPES = frozenset({"video", "gif"})
MAX_RESPONSE_BYTES = 8 * 1024 * 1024
OFFICIAL_APIS = ("graphql", "syndication")
TERMINAL_POST_ERROR = re.compile(
    r"(?i)(?:protected|private|suspended|(?:post|tweet|status|content).{0,24}(?:not found|deleted|does not exist)|已删除|受保护|私密|帖子不存在)"
)


def _sanitize_upstream(value: Any, limit: int = 1200) -> str:
    """Keep extractor diagnostics useful without returning signed URLs or headers."""

    from youtube_download import _sanitize_upstream as sanitize
    return sanitize(str(value or ""), limit=limit)


class XMediaError(ValueError):
    """A bounded, structured error safe to show in Mora."""

    def __init__(self, message: str, *, code: str = "x_media_error", stage: str = "preview",
                 upstream: str = ""):
        super().__init__(message)
        self.diagnostic = {
            "code": code,
            "stage": stage,
            "upstream": _sanitize_upstream(upstream),
        }


def _now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def normalize_url(value: str) -> dict[str, Any]:
    """Validate and canonicalize an x.com/twitter.com post URL.

    Query parameters and fragments are discarded. The optional ``/video/N``
    selector is retained as a one-based media index because X indexes photos,
    videos, and GIFs in a single post-wide order.
    """

    if not isinstance(value, str):
        raise XMediaError("X 地址必须是文本。", code="x_invalid_url")
    raw = value.strip()
    if not raw or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in raw):
        raise XMediaError("X 地址包含空白或控制字符，请复制完整链接。", code="x_invalid_url")
    parsed = urlsplit(raw)
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.hostname:
        raise XMediaError("请提供 X / Twitter 的帖子链接。", code="x_invalid_url")
    if parsed.username is not None or parsed.password is not None:
        raise XMediaError("X 地址不能包含账号密码。", code="x_invalid_url")
    try:
        port = parsed.port
    except ValueError as exc:
        raise XMediaError("X 地址端口无效。", code="x_invalid_url") from exc
    if port is not None and port not in (80, 443):
        raise XMediaError("X 地址端口无效。", code="x_invalid_url")
    host = parsed.hostname.rstrip(".").lower()
    if host not in X_HOSTS:
        raise XMediaError("请提供 x.com 或 twitter.com 的帖子链接。", code="x_invalid_url")
    match = POST_PATH.fullmatch(parsed.path.rstrip("/") or "/")
    if not match:
        raise XMediaError("请提供 X 帖子链接，不支持用户主页或搜索地址。", code="x_invalid_url")
    post_id, raw_index = match.groups()
    media_index = int(raw_index) if raw_index else None
    canonical_path = parsed.path.rstrip("/")
    canonical = urlunsplit(("https", "x.com", canonical_path, "", ""))
    return {
        "source": canonical,
        "source_url": canonical,
        "post_id": post_id,
        "media_index": media_index,
        "protocol": "x",
        "platform": "x",
        "backend": "x",
        "kind": "post",
    }


def is_x_url(value: str) -> bool:
    try:
        normalize_url(value)
    except (TypeError, ValueError):
        return False
    return True


def _scalar(value: Any) -> Any:
    return value if value is None or isinstance(value, (str, int, float, bool)) else None


def _person(value: Any) -> dict[str, Any] | None:
    if not isinstance(value, dict):
        return None
    result = {
        "id": _scalar(value.get("id") or value.get("id_str")),
        "handle": _scalar(value.get("handle") or value.get("screen_name") or value.get("username")),
        "name": _scalar(value.get("name")),
    }
    return result if any(v not in (None, "") for v in result.values()) else None


def _short_title(value: Any, fallback: str) -> str:
    if isinstance(value, str):
        cleaned = re.sub(r"\s+", " ", value).strip()
        if cleaned:
            return cleaned[:180]
    return fallback


def validate_media_url(value: Any) -> str:
    if not isinstance(value, str):
        raise XMediaError("X 返回了无效的视频地址。", code="x_invalid_media")
    parsed = urlsplit(value)
    try:
        port = parsed.port
    except ValueError as exc:
        raise XMediaError("X 返回了非官方视频地址。", code="x_invalid_media") from exc
    if (parsed.scheme != "https" or parsed.hostname != MEDIA_HOST or port not in (None, 443)
            or parsed.username is not None or parsed.password is not None
            or not parsed.path.lower().endswith(".mp4")):
        raise XMediaError("X 返回了非官方视频地址。", code="x_invalid_media")
    return value


def _number(value: Any, *, integer: bool = False) -> int | float | None:
    try:
        result = int(value) if integer else float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    return result if math.isfinite(result) and result >= 0 else None


def _format_key(value: Mapping[str, Any]) -> tuple[int, int, float]:
    height = _number(value.get("height"), integer=True) or 0
    width = _number(value.get("width"), integer=True) or 0
    bitrate = _number(value.get("bitrate") or value.get("tbr")) or 0
    return height, width, bitrate


def _video_entry(video: Mapping[str, Any], *, post_id: str, source: str, index: int,
                 metadata: Mapping[str, Any]) -> dict[str, Any]:
    variants = video.get("formats") or video.get("variants") or []
    if not isinstance(variants, list) or not all(isinstance(item, dict) for item in variants):
        raise XMediaError("X 返回了无效的视频格式数据。", code="x_invalid_media")
    formats = []
    for variant in variants:
        if not isinstance(variant, dict):
            continue
        content_type = str(variant.get("content_type") or variant.get("format") or "").lower()
        if variant.get("container") != "mp4" and content_type != "video/mp4":
            continue
        url = validate_media_url(variant.get("url"))
        item = {
            "format_id": f"mp4-{len(formats)}",
            "url": url,
            "ext": "mp4",
            "width": _number(variant.get("width"), integer=True),
            "height": _number(variant.get("height"), integer=True),
            "tbr": _number(variant.get("bitrate") or variant.get("tbr")),
        }
        formats.append(item)
    if not formats:
        fallback = validate_media_url(video.get("url"))
        formats = [{
            "format_id": "mp4",
            "url": fallback,
            "ext": "mp4",
            "width": _number(video.get("width"), integer=True),
            "height": _number(video.get("height"), integer=True),
        }]
    selected = max(formats, key=_format_key)
    video_id = str(video.get("id") or f"{post_id}_{index}")
    if not re.fullmatch(r"[0-9_]+", video_id):
        raise XMediaError("X 返回了无效的媒体编号。", code="x_invalid_media")
    title = _short_title(video.get("title") or metadata.get("post_title"), f"X video {video_id}")
    return {
        "id": video_id,
        "media_id": video_id,
        "media_index": index,
        "title": title,
        "name": title,
        "source": source,
        "webpage_url": source,
        "url": selected["url"],
        "formats": formats,
        "duration": _number(video.get("duration")),
        "width": selected.get("width"),
        "height": selected.get("height"),
        "extractor": "twitter",
        "extractor_key": "Twitter",
        "metadata": {**metadata, "media_id": video_id, "media_url": selected["url"]},
    }


def parse_metadata(data: Mapping[str, Any], normalized: Mapping[str, Any]) -> dict[str, Any]:
    """Turn an FxTwitter response into a safe, preview-ready media manifest."""

    if not isinstance(data, Mapping) or not isinstance(data.get("tweet"), dict):
        raise XMediaError("X 接口返回了无效帖子数据。", code="x_invalid_response")
    tweet = data["tweet"]
    post_id = str(normalized["post_id"])
    if data.get("code") != 200 or str(tweet.get("id")) != post_id:
        raise XMediaError("X 接口返回的帖子与链接不匹配。", code="x_mismatched_post")
    author = tweet.get("author") if isinstance(tweet.get("author"), dict) else None
    if author and author.get("protected"):
        raise XMediaError("这个 X 帖子不是公开帖子。", code="x_private_post")
    media = tweet.get("media") if isinstance(tweet.get("media"), dict) else {}
    videos = media.get("videos") or []
    if not isinstance(videos, list) or not videos or not all(isinstance(item, dict) for item in videos):
        raise XMediaError("X 帖子没有可下载的视频媒体。", code="x_no_video")
    all_media = media.get("all")
    if all_media is not None and (not isinstance(all_media, list) or not all(isinstance(item, dict) for item in all_media)):
        raise XMediaError("X 返回了无效的媒体顺序。", code="x_invalid_response")
    media_index = normalized.get("media_index")
    positions = [n for n, item in enumerate(all_media or [], 1) if item.get("type") in MEDIA_VIDEO_TYPES]
    selected_videos = list(zip(positions, videos)) if len(positions) == len(videos) else list(enumerate(videos, 1))
    if media_index is not None:
        if not all_media or media_index > len(all_media):
            raise XMediaError("指定的视频序号不存在。", code="x_media_index_not_found")
        selected = all_media[media_index - 1]
        if selected.get("type") not in MEDIA_VIDEO_TYPES:
            raise XMediaError("指定的媒体不是视频。", code="x_media_index_not_video")
        # Some responses include format variants only in media.videos.
        full = next((video for video in videos if selected.get("id") and video.get("id") == selected["id"]), selected)
        selected_videos = [(media_index, full)]
    metadata = {
        "provider": "fxtwitter",
        "metadata_url": f"https://api.fxtwitter.com/status/{post_id}",
        "fetched_at": _now(),
        "source_url": normalized["source"],
        "post_id": post_id,
        "post_author": _person(author),
        "post_title": _short_title(tweet.get("title") or tweet.get("text"), f"X 帖子 {post_id}"),
        "post_text": tweet.get("text") if isinstance(tweet.get("text"), str) else None,
        "post_created_at": tweet.get("created_at") or tweet.get("createdAt"),
        "possibly_sensitive": _scalar(tweet.get("possibly_sensitive")),
        "age_limit": _number(tweet.get("age_limit"), integer=True),
    }
    entries = [_video_entry(video, post_id=post_id, source=normalized["source"], index=i, metadata=metadata)
               for i, video in selected_videos]
    if len(entries) > 1:
        for index, entry in enumerate(entries, start=1):
            if not selected_videos[index - 1][1].get("title"):
                entry["title"] = f"{metadata['post_title']} · 视频 {index}"
                entry["name"] = entry["title"]
    ids = [entry["id"] for entry in entries]
    if len(ids) != len(set(ids)):
        raise XMediaError("X 返回了重复的视频媒体。", code="x_duplicate_media")
    post_title = metadata["post_title"] or f"X 帖子 {post_id}"
    return {
        **normalized,
        "title": post_title,
        "name": post_title,
        "author": metadata["post_author"],
        "text": metadata["post_text"],
        "entries": entries,
        "count": len(entries),
        "metadata": metadata,
    }


def _official_command(source: str, api: str, executable: str) -> list[str]:
    """Build the same anonymous extractor command used by the X downloader."""

    return [
        executable, "--ignore-config", "--no-plugin-dirs", "--no-cache-dir",
        "--socket-timeout", "60", "--skip-download", "--dump-single-json",
        "--use-extractors", "twitter", "--extractor-args", f"twitter:api={api}",
        *(["--no-playlist"] if normalize_url(source)["media_index"] is not None else []), "--", source,
    ]


def _official_preview(source: str, normalized: Mapping[str, Any], api: str,
                      *, timeout: float) -> dict[str, Any]:
    if timeout <= 0:
        raise XMediaError("X 解析超时设置无效。", code="x_invalid_timeout")
    try:
        from youtube_download import find_executable
        executable = find_executable()
    except (ImportError, OSError) as exc:
        raise XMediaError("未找到 X 解析所需的 yt-dlp。", code="x_ytdlp_missing", upstream=exc) from exc
    if not executable:
        raise XMediaError("未找到 X 解析所需的 yt-dlp。", code="x_ytdlp_missing")
    try:
        result = subprocess.run(
            _official_command(source, api, executable),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            check=False,
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        )
    except subprocess.TimeoutExpired as exc:
        raise XMediaError(f"X {api} 解析超时。", code="x_timeout", upstream=exc) from exc
    except OSError as exc:
        raise XMediaError(f"X {api} 解析服务不可用。", code="x_extractor_unavailable", upstream=exc) from exc
    diagnostic = _sanitize_upstream(result.stderr or result.stdout or "")
    if result.returncode:
        if TERMINAL_POST_ERROR.search(diagnostic):
            raise XMediaError("X 帖子不存在、已删除或不可公开访问。", code="x_post_unavailable", upstream=diagnostic)
        raise XMediaError(f"X {api} 未能解析帖子媒体。", code="x_extractor_error", upstream=diagnostic)
    try:
        data = json.loads(result.stdout)
    except (TypeError, json.JSONDecodeError) as exc:
        raise XMediaError(f"X {api} 返回了无效数据。", code="x_invalid_response", upstream=diagnostic) from exc
    if not isinstance(data, Mapping):
        raise XMediaError(f"X {api} 返回格式错误。", code="x_invalid_response")
    return _parse_official(data, normalized, api)


def _parse_official(data: Mapping[str, Any], normalized: Mapping[str, Any], api: str) -> dict[str, Any]:
    """Project yt-dlp's anonymous Twitter output into the common X preview."""

    raw_entries = data.get("entries") if isinstance(data.get("entries"), list) else [data]
    raw_entries = [item for item in raw_entries if isinstance(item, Mapping)]
    if not raw_entries:
        raise XMediaError("X 帖子没有可下载的视频媒体。", code="x_no_video")
    if normalized.get("media_index") is not None and len(raw_entries) != 1:
        raise XMediaError("X 解析器没有按 /video/N 选择指定媒体。", code="x_selector_not_honored")
    if not raw_entries:
        raise XMediaError("指定的视频序号不存在。", code="x_media_index_not_found")
    entries = []
    for index, raw in enumerate(raw_entries, start=1):
        formats = raw.get("formats") or []
        if not isinstance(formats, list):
            formats = []
        projected = []
        for fmt in formats:
            if not isinstance(fmt, Mapping):
                continue
            ext = str(fmt.get("ext") or "").lower()
            if ext != "mp4" and str(fmt.get("format") or "").lower() != "mp4":
                continue
            try:
                url = validate_media_url(fmt.get("url"))
            except XMediaError:
                continue
            projected.append({
                "format_id": str(fmt.get("format_id") or f"mp4-{len(projected)}"),
                "url": url,
                "ext": "mp4",
                "width": _number(fmt.get("width"), integer=True),
                "height": _number(fmt.get("height"), integer=True),
                "tbr": _number(fmt.get("tbr") or fmt.get("vbr")),
            })
        if not projected:
            raise XMediaError("X 帖子没有可下载的官方 MP4 视频格式。", code="x_no_video_format")
        best = max(projected, key=_format_key)
        media_id = str(raw.get("id") or f"{normalized['post_id']}_{index}")
        entries.append({
            "id": media_id,
            "media_id": media_id,
            "media_index": index,
            "title": _short_title(raw.get("title") or data.get("title") or data.get("description"), f"X video {media_id}"),
            "name": _short_title(raw.get("title") or data.get("title") or data.get("description"), f"X video {media_id}"),
            "source": normalized["source"],
            "webpage_url": normalized["source"],
            "url": best["url"],
            "formats": projected,
            "duration": _number(raw.get("duration")),
            "width": best.get("width"),
            "height": best.get("height"),
            "extractor": "twitter",
            "extractor_key": "Twitter",
            "metadata": {
                "provider": f"yt-dlp:{api}",
                "metadata_url": normalized["source"],
                "fetched_at": _now(),
                "source_url": normalized["source"],
                "post_id": normalized["post_id"],
                "post_title": _short_title(data.get("title") or data.get("description"), f"X 帖子 {normalized['post_id']}"),
                "post_text": data.get("description") if isinstance(data.get("description"), str) else None,
                "post_created_at": data.get("timestamp") or data.get("upload_date"),
                "post_author": {"id": data.get("channel_id"), "handle": data.get("uploader_id"),
                                "name": data.get("uploader")},
                "possibly_sensitive": _scalar(data.get("age_limit")),
                "age_limit": _number(data.get("age_limit"), integer=True),
                "media_id": media_id,
                "media_url": best["url"],
            },
        })
    return {
        **normalized,
        "title": str(data.get("title") or f"X 帖子 {normalized['post_id']}"),
        "name": str(data.get("title") or f"X 帖子 {normalized['post_id']}"),
        "author": {"id": data.get("uploader_id"), "handle": data.get("uploader_id"),
                   "name": data.get("uploader")},
        "text": data.get("description") if isinstance(data.get("description"), str) else None,
        "entries": entries,
        "count": len(entries),
        "metadata": entries[0]["metadata"],
    }


def _fetch_json(url: str, *, timeout: float = 30, proxy: str | None = None) -> Mapping[str, Any]:
    handlers = []
    if proxy:
        handlers.append(urlrequest.ProxyHandler({"http": proxy, "https": proxy}))
    opener = urlrequest.build_opener(*handlers)
    request = urlrequest.Request(url, headers={"Accept": "application/json", "User-Agent": "Mora/0.5"})
    try:
        with opener.open(request, timeout=timeout) as response:
            payload = response.read(MAX_RESPONSE_BYTES + 1)
    except urlerror.HTTPError as exc:
        raise XMediaError(f"X 接口返回 HTTP {exc.code}。", code="x_http_error", upstream=str(exc)) from exc
    except (urlerror.URLError, TimeoutError, OSError) as exc:
        raise XMediaError("无法连接 X 帖子解析接口，请检查网络。", code="x_network_error", upstream=str(exc)) from exc
    if len(payload) > MAX_RESPONSE_BYTES:
        raise XMediaError("X 接口返回数据过大。", code="x_response_too_large")
    try:
        data = json.loads(payload.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise XMediaError("X 接口返回了无法解析的数据。", code="x_invalid_response") from exc
    if not isinstance(data, Mapping):
        raise XMediaError("X 接口返回格式错误。", code="x_invalid_response")
    return data


def preview(source: str, *, fetcher: Callable[[str], Mapping[str, Any]] | None = None,
            timeout: float = 60, proxy: str | None = None,
            official: bool = True) -> dict[str, Any]:
    normalized = normalize_url(source)
    errors = []
    if official and fetcher is None:
        for api in OFFICIAL_APIS:
            try:
                return _official_preview(normalized["source"], normalized, api, timeout=min(timeout, 30))
            except XMediaError as exc:
                if exc.diagnostic["code"] == "x_post_unavailable":
                    raise
                errors.append(exc)
        # FxTwitter is the same public fallback used by the established X
        # downloader. It receives no cookie or browser session.
    endpoint = f"https://api.fxtwitter.com/status/{normalized['post_id']}"
    try:
        data = fetcher(endpoint) if fetcher else _fetch_json(endpoint, timeout=timeout, proxy=proxy)
    except XMediaError as exc:
        if errors:
            raise XMediaError("官方 X 接口和 FxTwitter 都未能解析帖子。", code="x_all_resolvers_failed",
                              upstream="\n".join(f"{name}: {failure.diagnostic.get('upstream') or failure}" for name, failure in zip((*OFFICIAL_APIS, "FxTwitter"), [*errors, exc]))) from exc
        raise
    try:
        return parse_metadata(data, normalized)
    except XMediaError:
        raise
    except (TypeError, KeyError, ValueError) as exc:
        raise XMediaError("X 帖子媒体信息无效。", code="x_invalid_response", upstream=str(exc)) from exc


def confirm(preview_data: Mapping[str, Any], selected_ids: list[str] | None = None) -> dict[str, Any]:
    """Validate the user-selected media entries before queueing them."""

    if not isinstance(preview_data, Mapping) or preview_data.get("protocol") != "x":
        raise XMediaError("这不是 X 帖子预览。", code="x_invalid_preview")
    entries = preview_data.get("entries")
    if not isinstance(entries, list) or not entries:
        raise XMediaError("没有可下载的 X 视频。", code="x_no_video")
    selected = set(selected_ids) if selected_ids is not None else {str(entry.get("id")) for entry in entries}
    if not selected or any(not isinstance(item, str) for item in selected):
        raise XMediaError("请至少选择一个 X 视频。", code="x_no_selection")
    chosen = [entry for entry in entries if str(entry.get("id")) in selected]
    if len(chosen) != len(selected):
        raise XMediaError("选择的 X 视频不在当前预览中。", code="x_invalid_selection")
    return {**dict(preview_data), "entries": chosen, "count": len(chosen), "selected_ids": [str(entry["id"]) for entry in chosen]}


__all__ = ["XMediaError", "confirm", "is_x_url", "normalize_url", "parse_metadata", "preview"]
