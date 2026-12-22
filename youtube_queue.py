"""Persistent single-video jobs shared by Mora and the CLI."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Mapping
from contextlib import contextmanager
import secrets

import engine
import file_actions
import frame_archive
import x_media
import youtube_download

X_MEDIA_ID = re.compile(r'[0-9]+(?:_[0-9]+)?')

DEFAULT_DIRECTORY = Path.home() / 'Downloads/P2P/youtube'
RUNNING = ('waiting', 'active', 'verifying')
VIDEO_ID = re.compile(r'^[A-Za-z0-9_-]{11}$')
BOT_CODE = 'youtube_bot_verification'
YOUTUBE_ACCESS_MODES = frozenset({'anonymous', 'account'})
LEGACY_VERIFICATION_DETAIL = frozenset({
    '此视频需要登录或年龄验证，当前无法下载。',
    'YouTube 要求验证。旧版本未记录具体类型。',
})


def _hold_path(state):
    return state / 'gui/youtube/verification-hold.json'


def verification_hold(state):
    path = _hold_path(state)
    try:
        value = json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return None
    return value if isinstance(value, dict) and value.get('active') else None


def _write_hold(state, value):
    path = _hold_path(state)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, name = tempfile.mkstemp(prefix='.verification-', suffix='.tmp', dir=path.parent)
    temporary = Path(name)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(value, stream, ensure_ascii=False)
            stream.flush()
            os.fsync(stream.fileno())
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def _set_verification_hold_locked(state, record):
    if verification_hold(state):
        return
    diagnostic = record.get('diagnostic') or {}
    _write_hold(state, {
        'active': True, 'code': BOT_CODE,
        'upstream': str(diagnostic.get('upstream') or '')[:1200],
        'triggerId': record.get('id', ''),
        'directory': record.get('directory', ''),
        'createdAt': time.time(),
    })


def _clear_verification_hold_locked(state):
    _hold_path(state).unlink(missing_ok=True)


def _verification_failed(record):
    diagnostic = record.get('diagnostic') or {}
    return diagnostic.get('code') == BOT_CODE or record.get('detail') in LEGACY_VERIFICATION_DETAIL


def _probe_exists_locked(state):
    root = state / 'gui/youtube'
    for path in root.glob('*/task.json') if root.is_dir() else ():
        try:
            record = current(path.parent)
        except (FileNotFoundError, json.JSONDecodeError):
            continue
        if record.get('verification_probe') and record.get('status') in RUNNING:
            return True
    return False


def save(job, record):
    fd, name = tempfile.mkstemp(prefix='.task-', suffix='.tmp', dir=job)
    temporary = Path(name)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            persisted = {k: v for k, v in record.items()
                         if k not in ('attentionCode', 'volumeOffline')}
            mode = persisted.get('youtubeAccessMode')
            if mode not in YOUTUBE_ACCESS_MODES:
                persisted.pop('youtubeAccessMode', None)
            json.dump(persisted,
                      stream, ensure_ascii=False)
            stream.flush()
            os.fsync(stream.fileno())
        temporary.replace(job / 'task.json')
    finally:
        temporary.unlink(missing_ok=True)


def alive(job):
    # The worker inherits the locked descriptor from its launcher. The OS
    # releases it on exit, including after a crash or a machine restart.
    try:
        with (job / 'worker.lock').open('rb') as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
    except FileNotFoundError:
        return False
    return False


def identity(path):
    st = path.lstat()
    return [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns] if stat.S_ISREG(st.st_mode) else None


def current(job):
    record = json.loads((job / 'task.json').read_text())
    if record['status'] in ('active', 'verifying') and not alive(job):
        # The worker publishes its terminal state before releasing the lease.
        record = json.loads((job / 'task.json').read_text())
        if record['status'] in ('active', 'verifying'):
            record.update(status='error', detail='上次记录显示下载仍在进行，但下载进程已结束。', speed='')
            record['diagnostic'] = dict(code='download_interrupted', stage='download', upstream='')
            record['attentionCode'] = 'download_interrupted'
    offline = engine.volume_offline(record.get('directory') or '')
    record['volumeOffline'] = offline
    # The historical transfer state does not depend on today's filesystem.
    if record['status'] != 'complete':
        if offline:
            record.setdefault('attentionCode', 'download_volume_missing')
        elif record['status'] in ('waiting', 'paused') and record.get('stage'):
            try:
                checked_stage(record)
            except (OSError, KeyError, RuntimeError):
                record['attentionCode'] = 'download_stage_unavailable'
    return record


def _directory(destination):
    directory = engine.output_dir(destination or DEFAULT_DIRECTORY)
    if directory in (Path.home(), Path('/')):
        raise ValueError('请使用专用下载目录，不要选择用户主目录或系统根目录。')
    return directory


def _job_key(video_identifier, directory, platform='youtube'):
    value = (video_identifier + '\n' + str(directory)
             if platform == 'youtube'
             else platform + '\n' + video_identifier + '\n' + str(directory))
    return hashlib.sha256(value.encode()).hexdigest()


def _job_identifier(value):
    """Validate a persisted Mora YouTube job id before looking it up."""
    identifier = str(value or '').lower()
    if not re.fullmatch(r'[0-9a-f]{64}', identifier):
        raise ValueError('无效的 YouTube 任务 ID。')
    return identifier


def _directory_key(value):
    """Return a stable path key even when the original volume is absent."""
    raw = str(value or '')
    if not raw or not Path(raw).is_absolute():
        return raw
    return str(Path(raw).expanduser().resolve(strict=False))


def _validated_entries(entries):
    """Validate every confirmed preview entry before creating any job."""
    if not isinstance(entries, (list, tuple)) or not entries:
        raise ValueError('没有可下载的 YouTube 视频。')
    result = []
    for entry in entries:
        if not isinstance(entry, Mapping):
            raise ValueError('YouTube 播放列表内容无效，未加入任何任务。')
        source = str(entry.get('source') or entry.get('url') or '').strip()
        identifier = str(entry.get('id') or '').strip()
        if source:
            try:
                parsed_identifier = youtube_download.video_id(source)
            except (TypeError, ValueError) as exc:
                raise ValueError('YouTube 播放列表包含无效视频，未加入任何任务。') from exc
            if identifier and identifier != parsed_identifier:
                raise ValueError('YouTube 播放列表内容与视频地址不一致，未加入任何任务。')
            identifier = parsed_identifier
        if not VIDEO_ID.fullmatch(identifier):
            raise ValueError('YouTube 播放列表包含无效视频，未加入任何任务。')
        source = 'https://www.youtube.com/watch?v=' + identifier
        title = str(entry.get('title') or entry.get('name') or '').strip()
        normalized = {'id': identifier, 'source': source,
                      'name': title or 'YouTube · ' + identifier}
        if isinstance(entry.get('channel'), str) and entry['channel']:
            normalized['channel'] = entry['channel']
        for key in ('playlist_id', 'playlist_title', 'playlist_count', 'playlist_index', 'episodeNumber'):
            value = entry.get(key)
            if value in (None, ''):
                continue
            if key.endswith('index') or key.endswith('count') or key == 'episodeNumber':
                try:
                    value = int(value)
                except (TypeError, ValueError) as exc:
                    raise ValueError('YouTube 播放列表位置无效，未加入任何任务。') from exc
                if value < 1:
                    raise ValueError('YouTube 播放列表位置无效，未加入任何任务。')
            normalized[key] = value
        result.append(normalized)
    if not result:
        raise ValueError('没有可下载的 YouTube 视频。')
    return result


def _validated_x_entries(entries):
    """Validate X entries from the explicit preview confirmation."""
    if not isinstance(entries, (list, tuple)) or not entries:
        raise ValueError('没有可下载的 X 视频。')
    result, seen = [], set()
    for entry in entries:
        if not isinstance(entry, Mapping):
            raise ValueError('X 视频清单格式无效，未加入任何任务。')
        source = str(entry.get('source') or entry.get('post_url') or '').strip()
        media_url = str(entry.get('media_url') or entry.get('url') or '').strip()
        identifier = str(entry.get('media_id') or entry.get('id') or '').strip()
        if not source or not media_url or not identifier:
            raise ValueError('X 视频缺少帖子地址、媒体地址或媒体 ID。')
        if not X_MEDIA_ID.fullmatch(identifier):
            raise ValueError('X 视频媒体编号无效。')
        source = x_media.normalize_url(source)["source"]
        media_url = x_media.validate_media_url(media_url)
        if identifier in seen:
            continue
        seen.add(identifier)
        result.append({
            'id': identifier, 'source': source, 'media_url': media_url,
            'name': str(entry.get('title') or entry.get('name') or f'X · {identifier}').strip(),
            'post_title': str(entry.get('post_title') or entry.get('postTitle') or '').strip(),
            'metadata': entry.get('source_metadata') or entry.get('metadata') or {},
            'size': entry.get('size') or 0, 'platform': 'x', 'protocol': 'X',
            'playlist_index': entry.get('playlist_index'),
        })
    if not result:
        raise ValueError('没有可下载的 X 视频。')
    return result


def _new_record(state, entry, directory, order=None, batch_id=None, key=None):
    directory = Path(directory).expanduser().resolve()
    identifier = entry['id']
    platform = entry.get('platform', 'youtube')
    key = key or _job_key(identifier, directory, platform)
    job = state / 'gui/youtube' / key
    job.mkdir(parents=True, exist_ok=True, mode=0o700)
    stage = Path(tempfile.mkdtemp(dir=directory, prefix='.mora-youtube-'))
    stage_stat = stage.stat()
    record = dict(id=key, video_id=identifier, source=entry['source'], sourceTitle=entry.get('post_title') or entry['name'], uploader=entry.get('channel'),
                     directory=str(directory), stage=str(stage),
                     stageIdentity=[stage_stat.st_dev, stage_stat.st_ino],
                     name=entry['name'], backend='youtube', platform=platform,
                     transferProtocol=entry.get('protocol', 'youtube'), status='waiting', order=order if order is not None else time.time_ns(), progress=0,
                     completedBytes=0, size=0, sources='', speed='', detail='', path='')
    volume_uuid = engine.download_volume_uuid(directory)
    if volume_uuid:
        record['volumeUUID'] = volume_uuid
    if batch_id:
        record['batchID'] = batch_id
    if platform == 'x':
        record['mediaID'] = identifier
        record['mediaURL'] = entry['media_url']
        record['sourceMetadata'] = entry.get('metadata') or {}
        record['path'] = str(directory)
    for source_key, record_key in (("playlist_id", "playlistID"), ("playlist_title", "playlistTitle"),
                                   ("playlist_count", "playlistCount"), ("playlist_index", "playlistIndex"),
                                   ("episodeNumber", "episodeNumber")):
        if entry.get(source_key) not in (None, ""):
            record[record_key] = entry[source_key]
    return job, record


@contextmanager
def _queue_lock(state):
    path = state / 'gui/youtube/queue.lock'
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with path.open('a+b') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        journal = path.with_name('relocation-pending.json')
        if journal.exists():
            _rollback_relocation(journal)
        yield


def _occupied_and_waiting(state):
    active = 0
    waiting = []
    for path in (state / 'gui/youtube').glob('*/task.json'):
        try:
            record = json.loads(path.read_text())
        except (FileNotFoundError, json.JSONDecodeError):
            continue
        if record.get('status') in ('active', 'verifying') and alive(path.parent):
            active += 1
        elif record.get('status') == 'waiting' and not engine.volume_offline(record.get('directory') or ''):
            waiting.append((path.parent, record))
    return active, waiting


def _defer_worker_if_over_limit(job, record, lease_fd):
    # Workers already running during an app update may launch children under
    # the former limit. Check admission before those children start yt-dlp.
    state = job.parents[2]
    with _queue_lock(state):
        paused = (job / 'pause').exists()
        occupied, _ = _occupied_and_waiting(state)
        if not paused and occupied <= engine.transfer_settings(state)['max_concurrent']:
            return False
        record.update(status='paused' if paused else 'waiting', speed='', detail='')
        save(job, record)
        os.close(lease_fd)
        return True


def _schedule_locked(state, *, priority=()):
    """Fill available slots using the saved limit at the time of dispatch."""
    gate = state / 'gui/youtube/account-switch.lock'
    if gate.exists():
        with gate.open('rb') as check:
            try:
                fcntl.flock(check, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return {}  # The switch operation will refill the slots using the verified session.
    active, waiting = _occupied_and_waiting(state)
    limit = engine.transfer_settings(state)['max_concurrent']
    held = verification_hold(state) is not None
    errors = {}
    waiting.sort(key=lambda item: (item[0].name not in priority, item[1].get('order', 0), item[0].name))
    for job, record in waiting:
        if active >= limit:
            break
        if held and record.get('platform', 'youtube') != 'x' and not record.get('verification_probe'):
            continue
        # Refresh and automatic dispatch must never turn a missing destination
        # into an error or create a replacement directory. An explicit resume
        # performs this preflight and returns the path-specific error.
        try:
            checked_stage(record)
        except (OSError, KeyError, RuntimeError):
            continue
        try:
            launch(job, record)
            active += 1
        except (OSError, RuntimeError) as exc:
            record.update(status='error', detail=str(exc))
            save(job, record)
            errors[job.name] = f'{record.get("video_id", job.name)}: {exc}'
    return errors


def schedule(state):
    with _queue_lock(state):
        return _schedule_locked(state)


def enqueue_paused(state, identifiers, *, expected_statuses=None):
    """Append eligible paused jobs to the FIFO, then fill open slots once."""
    selected = list(dict.fromkeys(_job_identifier(value) for value in identifiers))
    result = dict(queued=0, skipped=0, failed=0, errors=[])
    if not selected:
        return result

    root = state / 'gui/youtube'
    missing_directories = []
    with _queue_lock(state):
        ready = []
        for identifier in selected:
            job = root / identifier
            try:
                record = current(job)
            except FileNotFoundError:
                result['skipped'] += 1
                continue
            except (OSError, ValueError, KeyError) as exc:
                result['failed'] += 1
                result['errors'].append(f'{identifier[-8:]} · {exc}')
                continue
            status = record['status']
            if verification_hold(state) and record.get('platform', 'youtube') != 'x':
                result['skipped'] += 1
                result['errors'].append(f"{record.get('name', identifier[-8:])} · 请先完成队列的 YouTube 验证。")
                continue
            if status not in ('paused', 'error') or (expected_statuses and expected_statuses.get(identifier) != status):
                result['skipped'] += 1
                continue
            if (not record.get('source') or record.get('pendingCleanup') or _verification_failed(record)
                    or youtube_download.requires_authenticated_session(record.get('diagnostic'))):
                result['skipped'] += 1
                result['errors'].append(f"{record.get('name', identifier[-8:])} · 需要单独处理，请查看任务详情。")
                continue
            try:
                checked_stage(record)
                ready.append((job, record))
            except (OSError, KeyError, RuntimeError, ValueError) as exc:
                result['failed'] += 1
                result['errors'].append(f"{record.get('name', identifier[-8:])} · {exc}")
                if isinstance(exc, engine.OriginalDirectoryMissing):
                    missing_directories.append(identifier)

        if ready:
            last_order = time.time_ns()
            for path in root.glob('*/task.json'):
                try:
                    last_order = max(last_order, int(json.loads(path.read_text()).get('order', 0)))
                except (FileNotFoundError, OSError, ValueError, TypeError):
                    continue
            admitted = []
            ready.sort(key=lambda pair: (pair[1].get('order', 0), pair[0].name))
            for offset, (job, record) in enumerate(ready, 1):
                for field in ('diagnostic', 'youtubeAccessMode', 'verification_probe'):
                    record.pop(field, None)
                record.update(status='waiting', detail='', speed='', order=last_order + offset)
                try:
                    save(job, record)
                    admitted.append(job.name)
                except OSError as exc:
                    result['failed'] += 1
                    result['errors'].append(f"{record.get('name', job.name[-8:])} · {exc}")
            result['queued'] = len(admitted)
            if admitted:
                try:
                    failures = _schedule_locked(state)
                    for key in admitted:
                        if key in failures:
                            result['queued'] -= 1
                            result['failed'] += 1
                            result['errors'].append(failures[key])
                except (OSError, RuntimeError) as exc:
                    result['errors'].append(str(exc))

        # Directory recovery has its own separate confirmation. Never expand a
        # batch resume into a change of destination or a cross-playlist move.
        if len(missing_directories) == len(selected):
            try:
                plan = _relocation_task_records_locked(state, missing_directories[0])
                if plan and set(missing_directories).issubset(plan[0]['taskIDs']):
                    result['relocation'] = plan[0]
            except (OSError, ValueError, RuntimeError):
                pass  # Return the original per-task location errors.
    return result


def tasks(state):
    if (state / 'gui/youtube/queue.lock').is_file():
        with _queue_lock(state):
            return _task_rows(state)
    return _task_rows(state)


def retry_frame_archive(state, identifier):
    if not isinstance(identifier, str) or not re.fullmatch(r'[0-9a-f]{64}', identifier):
        raise ValueError('无效的 YouTube 任务 ID。')
    job = Path(state) / 'gui/youtube' / identifier
    if not (job / 'task.json').is_file():
        raise RuntimeError('未找到此 YouTube 任务，请刷新列表。')
    record = current(job)
    if record.get('status') != 'complete':
        raise RuntimeError('只有已完成的成品可以重试 Frame 入库。')
    result = frame_archive.archive_task(record, state, retry=True)
    with _queue_lock(state):
        latest = current(job)
        latest['frameArchive'] = result
        save(job, latest)
    return {'message': 'Frame 入库已完成。' if result.get('ok') else 'Frame 入库仍未完成，可稍后重试。',
            'frameArchive': result}


def failed_with_no_data(record):
    info = record.get('diagnostic') or {}
    return record.get('status') == 'error' and (
        info.get('code') == 'youtube_no_data_blocks' or
        (info.get('code') == 'youtube_extractor_failed' and
         'did not get any data blocks' in info.get('upstream', '').lower()) or
        record.get('detail') == 'YouTube 下载失败：Did not get any data blocks')


def _task_rows(state):
    records = []
    held = verification_hold(state) is not None
    for path in (state / 'gui/youtube').glob('*/task.json'):
        try:
            record = current(path.parent)
        except FileNotFoundError:
            continue  # A concurrent remove may have just finished.
        records.append(record)
    records.sort(key=lambda r: (r.get('order', 0), r['id']))
    idle = not any(r['status'] in ('active', 'verifying') for r in records)
    rows = []
    retryable = [record for record in records
                 if record.get('status') in ('error', 'unavailable') and _verification_failed(record)]
    playlist_counts = {}
    directory_counts = {}
    for record in retryable:
        if record.get('batchID'):
            key = record['batchID']
            playlist_counts[key] = playlist_counts.get(key, 0) + 1
        else:
            key = record.get('directory', '')
            directory_counts[key] = directory_counts.get(key, 0) + 1
    for record in records:
        row = {k: record.get(k, '') for k in ('id', 'name', 'backend', 'platform', 'protocol', 'transferProtocol', 'status', 'progress',
                     'size', 'completedBytes', 'speed', 'sources', 'path', 'detail')}
        if record.get('source'):
            row['downloadAddress'] = record['source']
        for source_key, row_key in (('mediaID', 'mediaID'), ('sourceTitle', 'sourceTitle'),
                                    ('sourceMetadata', 'sourceMetadata')):
            if record.get(source_key) not in (None, ''):
                row[row_key] = record[source_key]
        for source_key, row_key in (("video_id", "videoID"), ("playlistID", "playlistID"),
                                    ("playlistIndex", "playlistIndex"), ("playlistCount", "playlistCount"),
                                    ("playlistTitle", "playlistTitle"), ("episodeNumber", "episodeNumber"),
                                    ("seriesUUID", "seriesUUID"), ("seriesTitle", "seriesTitle"),
                                    ("expectedEpisodeCount", "expectedEpisodeCount"),
                                    ("frameArchive", "frameArchive")):
            if record.get(source_key) not in (None, ''):
                row[row_key] = record[source_key]
        if record.get('attentionCode'):
            row['attentionCode'] = record['attentionCode']
        access_mode = record.get('youtubeAccessMode')
        if access_mode in YOUTUBE_ACCESS_MODES:
            row['youtubeAccessMode'] = access_mode
        row['volumeOffline'] = bool(record.get('volumeOffline', engine.volume_offline(record.get('directory') or '')))
        if row.get('platform') != 'x' and row['status'] == 'active' and VIDEO_ID.fullmatch(record.get('video_id') or ''):
            row['recoverySource'] = 'https://www.youtube.com/watch?v=' + record['video_id']
        if not row['path'] and not _verification_failed(record):
            row['path'] = record.get('directory', '')
        # This flag enables an explicit resume attempt; the dispatcher separately
        # verifies the original location before admitting any download.
        row['canStartWaiting'] = row['status'] == 'waiting' and idle and (record.get('platform', 'youtube') == 'x' or not held)
        if row['status'] in ('paused', 'error') and record.get('diagnostic'):
            row['diagnostic'] = record['diagnostic']
        if row['status'] == 'error':
            row['retryAvailable'] = bool(record.get('source'))
            if failed_with_no_data(record):
                row['detail'] = youtube_download.NO_DATA_BLOCKS
            elif not record.get('diagnostic') and row['detail'] == '此视频需要登录或年龄验证，当前无法下载。':
                # Earlier versions used one summary for multiple YouTube challenges.
                row['detail'] = 'YouTube 要求验证。旧版本未记录具体类型。'
            if youtube_download.requires_authenticated_session(row.get('diagnostic')) and VIDEO_ID.fullmatch(record.get('video_id') or ''):
                row['recoverySource'] = 'https://www.youtube.com/watch?v=' + record['video_id']
            if _verification_failed(record):
                row['retryEligible'] = True
                row['recoverySource'] = record.get('source')
                row['verificationHeld'] = held
                batch_id = record.get('batchID')
                if batch_id:
                    row['retryGroupKind'] = 'playlist'
                    row['retryGroupCount'] = playlist_counts.get(batch_id, 0)
                else:
                    row['retryGroupKind'] = 'directory'
                    row['retryGroupCount'] = directory_counts.get(record.get('directory', ''), 0)
        elif record.get('verification_probe') and record.get('platform', 'youtube') != 'x':
            row['verificationProbe'] = True
            row['verificationHeld'] = held
        elif row['status'] == 'waiting' and held and record.get('platform', 'youtube') != 'x':
            row.update(verificationHeld=True, retryEligible=True, recoverySource=record.get('source'))
        rows.append(row)
    return rows


def checked_stage(record, *, deleting=False):
    directory = engine.existing_output_dir(record.get('directory'))
    stage = Path(record.get('stage') or '')
    if stage.parent != directory or stage.is_symlink() or not stage.is_dir():
        raise RuntimeError(f'视频临时目录不存在：{stage}')
    st = stage.stat()
    # Older records predate volume UUIDs. Their exact random staging name
    # and inode both survive a normal eject/remount; a BSD device number may not.
    owned_name = re.fullmatch(r'\.mora-youtube-[a-z0-9_]{8}', stage.name) is not None
    if not engine.matches_download_identity(stage, record.get('stageIdentity'), [st.st_dev, st.st_ino],
                                            record.get('volumeUUID'), allow_legacy_remount=owned_name and not deleting):
        raise RuntimeError(f'原下载目录中的续传数据位置已更换：{stage}')
    return stage


class RelocationChanged(RuntimeError):
    """The set or progress of the tasks displayed in the confirmation changed."""


def _relocation_task_records_locked(state, identifier):
    """Load the anchor and the unfinished rows that can move with it.

    A batch id is the only durable proof that two historical jobs came from
    the same playlist. Legacy rows without a batch id are deliberately limited
    to the selected row so a same-directory download cannot be swept in.
    """
    anchor_id = _job_identifier(identifier)
    root = state / 'gui/youtube'
    anchor_job = root / anchor_id
    task_path = anchor_job / 'task.json'
    if not task_path.is_file():
        raise RuntimeError('未找到此任务，请刷新列表。')
    anchor = current(anchor_job)
    original = str(anchor.get('directory') or '')
    if not original:
        raise RuntimeError('任务没有记录有效的原下载目录。')
    # Relocation is offered only when the saved destination is unavailable.
    # This protects reachable staging data from an accidental second copy.
    if not engine.volume_offline(original) and Path(original).is_dir():
        return None
    batch_id = str(anchor.get('batchID') or '')
    records = []
    member_count = 0
    for path in root.glob('*/task.json') if root.is_dir() else ():
        try:
            job = path.parent
            record = current(job)
        except (FileNotFoundError, OSError, json.JSONDecodeError):
            continue
        if _directory_key(record.get('directory')) != _directory_key(original):
            continue
        if batch_id:
            if str(record.get('batchID') or '') != batch_id:
                continue
        elif job != anchor_job:
            continue
        member_count += 1
        if record.get('status') == 'complete':
            continue
        records.append((job, record))
    records.sort(key=lambda pair: (pair[1].get('order', 0), pair[1].get('id', pair[0].name)))
    if not records:
        return None
    partial = sum(1 for _, record in records
                  if int(record.get('completedBytes') or 0) > 0
                  or float(record.get('progress') or 0) > 0)
    return {
        'id': anchor_id,
        'taskIDs': [record['id'] for _, record in records],
        'originalDirectory': original,
        'partialCount': partial,
        'activeCount': sum(r['status'] in ('active','verifying') for _, r in records),
        'scope': 'playlist' if batch_id and member_count > 1 else 'single',
    }, records


def preview_relocation(state, identifier):
    with _queue_lock(state):
        result = _relocation_task_records_locked(state, identifier)
        return result[0] if result else None


def _write_record_bytes(path, data):
    fd, name = tempfile.mkstemp(prefix='.relocation-', suffix='.tmp', dir=path.parent)
    temporary = Path(name)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def _discard_empty_stages(stages):
    for path, expected in stages.items():
        try:
            stage = Path(path)
            info = stage.lstat()
            if (stage.name.startswith('.mora-youtube-') and stat.S_ISDIR(info.st_mode)
                    and [info.st_dev, info.st_ino] == expected):
                stage.rmdir()
        except OSError:
            pass  # Never remove a changed or non-empty directory.


def _rollback_relocation(journal):
    saved = json.loads(journal.read_text())
    for identifier, original in saved['records'].items():
        path = journal.parent / _job_identifier(identifier) / 'task.json'
        _write_record_bytes(path, original.encode())
    hold_file = journal.with_name('verification-hold.json')
    if saved['hold'] is None:
        hold_file.unlink(missing_ok=True)
    else:
        _write_record_bytes(hold_file, saved['hold'].encode())
    _discard_empty_stages(saved['stages'])
    journal.unlink()


def relocate(state, identifier, targets, destination, *, original_directory=None, partial_count=None):
    """Requeue the confirmed unfinished jobs without touching any old media."""
    state = Path(state)
    if not isinstance(targets, list) or not targets or not all(isinstance(t, str) for t in targets):
        raise ValueError('没有可迁移的未完成任务。')
    for attempt in range(2):
        with _queue_lock(state):
            result = _relocation_task_records_locked(state, identifier)
            if not result:
                raise RuntimeError('原下载目录已恢复，或这批视频已经没有未完成任务。')
            plan, records = result
            if (targets != plan['taskIDs']
                    or original_directory is not None and original_directory != plan['originalDirectory']
                    or partial_count is not None and partial_count != plan['partialCount']):
                raise RelocationChanged('播放列表任务状态已变化，请刷新后重新选择目录。')
            if not isinstance(destination, str) or not Path(destination).is_absolute():
                raise ValueError('请选择新的下载目录。')
            directory = Path(destination).resolve()
            if directory in (Path.home(), Path('/')) or str(directory) == _directory_key(plan['originalDirectory']):
                raise ValueError('请选择不同于原目录的专用下载文件夹。')
            if engine.volume_offline(directory) or not directory.is_dir():
                raise ValueError('选择的新下载目录不可用：' + str(directory))

            root = state / 'gui/youtube'
            chosen = set(targets)
            videos = {record['video_id'] for _, record in records}
            for task_path in root.glob('*/task.json'):
                if task_path.parent.name not in chosen:
                    other = json.loads(task_path.read_text())
                    if other.get('video_id') in videos and _directory_key(other.get('directory')) == str(directory):
                        raise RuntimeError('新下载目录已经有相同视频的任务，请选择其他目录。')

            active = [job for job, row in records if row['status'] in ('active', 'verifying') and alive(job)]
            if not active:
                return _commit_relocation(state, records, directory)
            if attempt:
                raise RuntimeError('视频仍在写入，请稍后重试。')
            for job in active:
                (job / 'pause').touch()
        # Workers need the queue lock to preserve progress and release their lease.
        for job in active:
            pause(job)


def _commit_relocation(state, records, directory):
    root = state / 'gui/youtube'
    chosen = {job.name for job, _ in records}
    # A process can exit between two atomic per-job writes. Keep an undo
    # journal until ALL rows are committed. Workers acquire the same lock.
    journal = root / 'relocation-pending.json'
    hold_path = _hold_path(state)
    stages = {}
    updated = []
    volume_uuid = engine.download_volume_uuid(directory)
    hold_trigger = next((r for _, r in records if _verification_failed(r)), None)
    try:
        for job, source in records:
            # A renamed download folder can still contain this job's exact
            # staging directory. Only re-use it when its recorded identity matches.
            row = dict(source, directory=str(directory), status='waiting', path=str(directory), speed='', detail='')
            candidate = directory / Path(source.get('stage') or '').name
            row['stage'] = str(candidate)
            try:
                checked_stage(row)
                stage = candidate
            except (ValueError, OSError, RuntimeError):
                stage = Path(tempfile.mkdtemp(dir=directory, prefix='.mora-youtube-'))
                row.update(stage=str(stage), progress=0, completedBytes=0, size=0)
                info = stage.stat()
                stages[str(stage)] = [info.st_dev, info.st_ino]
            info = stage.stat()
            row['stageIdentity'] = [info.st_dev, info.st_ino]
            for key in ('diagnostic', 'attentionCode', 'volumeOffline', 'fileIdentity', 'volumeUUID'):
                row.pop(key, None)
            if volume_uuid:
                row['volumeUUID'] = volume_uuid
            updated.append((job, row))
        backups = {job.name: (job / 'task.json').read_text() for job, _ in records}
        undo = dict(records=backups, stages=stages, hold=hold_path.read_text() if hold_path.exists() else None)
        _write_record_bytes(journal, json.dumps(undo).encode())
        for job, row in updated:
            save(job, row)
        if hold_trigger:
            _set_verification_hold_locked(state, dict(hold_trigger, directory=str(directory)))
        journal.unlink()
    except Exception:
        if journal.exists():
            _rollback_relocation(journal)
        else:
            _discard_empty_stages(stages)
        raise

    # Dispatch only after commit: a started worker must never observe a rollback.
    try:
        failures = _schedule_locked(state)
        errors = [message for key, message in failures.items() if key in chosen]
    except (OSError, RuntimeError) as exc:
        return dict(queued=len(chosen), failed=1, acceptedDirectory=str(directory),
                    errors=[str(exc)], message='新目录已保存，请继续队列。')
    return dict(queued=len(chosen) - len(errors), failed=len(errors), errors=errors,
                acceptedDirectory=str(directory), message='已切换下载目录并重新排队。')


def preflight_control(state, request):
    """Validate a user-selected YouTube retry before session setup.

    The bridge may attach a WebKit cookie grant before dispatching a request.
    A stale or empty grant must not hide the more useful destination error.
    This check is read-only and is repeated by ``control`` under the queue
    lock immediately before mutation.
    """
    if not isinstance(request, Mapping):
        return
    action = request.get('action')
    if action not in ('resume', 'retry', 'youtubeRetryFailed'):
        return
    identifier = str(request.get('id') or '')
    if not re.fullmatch(r'[0-9a-f]{64}', identifier):
        return
    job = Path(state) / 'gui/youtube' / identifier
    task_path = job / 'task.json'
    if not task_path.is_file():
        return
    record = current(job)
    if record.get('status') in ('waiting', 'paused', 'error', 'unavailable'):
        checked_stage(record)


def launch(job, record):
    if record.get('platform', 'youtube') != 'x' and not youtube_download.find_executable():
        raise RuntimeError('未找到 yt-dlp。请运行 p2p install-backend youtube。')
    checked_stage(record)
    if not record.get('volumeUUID'):
        volume_uuid = engine.download_volume_uuid(record['directory'])
        if volume_uuid:
            record['volumeUUID'] = volume_uuid
        import youtube_session
        inherited_fds = () if record.get('platform') == 'x' else youtube_session.inherited_fds(job.parents[2])
    with (job / 'worker.lock').open('a+b') as lease:
        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
        (job / 'pause').unlink(missing_ok=True)
        record.pop('diagnostic', None)
        # The mode belongs to the new extractor attempt. An old value is not
        # evidence about this run, especially after a retry or a restart.
        record.pop('youtubeAccessMode', None)
        record.update(status='active', speed='', detail='',
                      path=record['directory'])
        save(job, record)
        try:
            process = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), str(job), str(lease.fileno())],
                                       pass_fds=(lease.fileno(), *inherited_fds), stdin=subprocess.DEVNULL,
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            threading.Thread(target=process.wait, daemon=True).start()
        except OSError as exc:
            record.update(status='error', detail=str(exc))
            record.pop('diagnostic', None)
            save(job, record)
            raise


def add(state, item, destination):
    result = add_confirmed(state, [{'id': item['id'], 'source': item['source'],
                                    'title': item.get('name', '')}], destination)
    if result['failed'] and not result['queued'] and not result['duplicates']:
        raise RuntimeError(result['errors'][0])
    if result['duplicates']:
        return {**result, 'message': '该链接已在下载列表中。'}
    return {**result, 'message': '已加入 YouTube 下载队列'}


def add_confirmed(state, entries, destination, *, series_uuid=None, series_title=None,
                  expected_episode_count=None, platform='youtube'):
    """Persist the videos accepted in the confirmation sheet.

    Every entry is validated before the first task is created. Jobs are saved
    as ``waiting`` and a two-worker dispatcher fills available slots. A worker
    invokes the dispatcher after it finishes, so large playlists stay bounded.
    """
    validated = _validated_x_entries(entries) if platform == 'x' else _validated_entries(entries)
    if expected_episode_count not in (None, ''):
        try:
            expected_episode_count = int(expected_episode_count)
        except (TypeError, ValueError) as exc:
            raise ValueError('expectedEpisodeCount 必须是正整数。') from exc
        if expected_episode_count < 1:
            raise ValueError('expectedEpisodeCount 必须是正整数。')
    directory = _directory(destination or (Path.home() / 'Downloads/P2P/x' if platform == 'x' else DEFAULT_DIRECTORY))
    if platform != 'x' and not youtube_download.find_executable():
        raise RuntimeError('未找到 yt-dlp。请运行 p2p install-backend youtube。')
    root = state / 'gui/youtube'
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    submitted = {}
    duplicates = 0
    failed_ids = []
    errors = []
    seen = set()
    batch_id = f'{time.time_ns():x}'
    probe_assigned = False
    with _queue_lock(state):
        by_video = {}
        for task_path in root.glob('*/task.json'):
            stored = json.loads(task_path.read_text())
            if _directory_key(stored.get('directory')) == str(directory):
                stored_platform = stored.get('platform', 'youtube')
                by_video[(stored_platform, stored.get('video_id'))] = task_path.parent
        for index, entry in enumerate(validated):
            if entry['id'] in seen:
                duplicates += 1
                continue
            seen.add(entry['id'])
            entry_platform = entry.get('platform', platform)
            job = by_video.get((entry_platform, entry['id']))
            if job is None:
                job = root / _job_key(entry['id'], directory, entry_platform)
                if job.exists():
                    # Relocation preserves the old id. Re-adding to the original
                    # folder creates a separate task without replacing that row.
                    job = root / secrets.token_hex(32)
            key = job.name
            try:
                record = None
                if (job / 'task.json').is_file():
                    record = current(job)
                    if record.get('status') in (*RUNNING, 'paused', 'complete'):
                        duplicates += 1
                        continue
                if record is None or record.get('status') == 'unavailable':
                    job, record = _new_record(state, entry, directory, time.time_ns() + index, key=key)
                    record['batchID'] = batch_id
                else:
                    record.pop('diagnostic', None)
                    record.pop('youtubeAccessMode', None)
                    record['batchID'] = batch_id
                    record.update(source=entry['source'], video_id=entry['id'], platform=entry_platform,
                                  transferProtocol=entry.get('protocol', 'youtube'), name=entry['name'], sourceTitle=entry.get('post_title') or entry['name'], uploader=entry.get('channel'),
                                  status='waiting', detail='', progress=0, completedBytes=0,
                                  size=0, speed='', path=record.get('directory', str(directory)))
                    if entry_platform == 'x':
                        record.update(mediaID=entry['id'], mediaURL=entry['media_url'], sourceMetadata=entry.get('metadata') or {})
                    for source_key, record_key in (("playlist_id", "playlistID"), ("playlist_title", "playlistTitle"),
                                                   ("playlist_count", "playlistCount"), ("playlist_index", "playlistIndex"),
                                                   ("episodeNumber", "episodeNumber")):
                        if entry.get(source_key) not in (None, ""):
                            record[record_key] = entry[source_key]
                        else:
                            record.pop(record_key, None)
                if series_uuid not in (None, ''):
                    record['seriesUUID'] = str(series_uuid)
                else:
                    record.pop('seriesUUID', None)
                if series_title not in (None, ''):
                    record['seriesTitle'] = str(series_title)
                else:
                    record.pop('seriesTitle', None)
                if expected_episode_count is not None:
                    record['expectedEpisodeCount'] = expected_episode_count
                else:
                    record.pop('expectedEpisodeCount', None)
                if (platform != 'x' and entry_platform != 'x' and verification_hold(state)
                        and not probe_assigned and not _probe_exists_locked(state)):
                    record['verification_probe'] = True
                    probe_assigned = True
                else:
                    record.pop('verification_probe', None)
                save(job, record)
                frame_archive.register_intent(state, record)
                submitted[key] = entry['id']
            except (OSError, RuntimeError, ValueError) as exc:
                failed_ids.append(entry['id'])
                errors.append(f'{entry["id"]}: {exc}')
                if job.is_dir() and not (job / 'task.json').exists():
                    shutil.rmtree(job, ignore_errors=True)
        launch_errors = _schedule_locked(state)
        for key in submitted.keys() & launch_errors.keys():
            failed_ids.append(submitted[key])
            errors.append(launch_errors[key])
        queued = len(submitted.keys() - launch_errors.keys())
    failures = len(failed_ids)
    result = {'queued': queued, 'duplicates': duplicates, 'failed': failures,
              'total': queued + duplicates + failures, 'errors': errors, 'failedEntryIDs': failed_ids}
    label = 'X' if platform == 'x' else 'YouTube'
    result['message'] = (f'已加入 {queued} 个 {label} 下载任务。' if queued
                         else f'所有 {label} 链接已在下载列表中。' if duplicates and not failures
                         else f'没有成功加入 {label} 下载任务。')
    return result


def pause(job):
    (job / 'pause').touch()
    deadline = time.monotonic() + 10
    while alive(job):
        if time.monotonic() > deadline:
            raise RuntimeError('正在停止视频下载，请稍后再试。')
        time.sleep(0.05)


def recovery_status(state, rows=None):
    """Return minimal server-owned status for the verification recovery UI."""
    rows = tasks(state) if rows is None else rows
    eligible = sum(1 for row in rows if row.get('retryEligible'))
    waiting = sum(1 for row in rows if row.get('status') == 'waiting' and row.get('platform') != 'x')
    hold = verification_hold(state)
    return {'verificationHeld': bool(hold), 'retryEligible': eligible,
            'waiting': waiting, 'verificationCode': hold.get('code') if hold else None}


def _clear_job_record(job):
    """Remove the record, leaving any unrelated files in the job directory."""
    if job.is_symlink() or not job.is_dir():
        raise RuntimeError('任务记录路径不可用，未清除任务。')
    (job / 'task.json').unlink()
    for name in ('pause', 'worker.lock'):
        try:
            (job / name).unlink(missing_ok=True)
        except OSError:
            pass  # The record has already been cleared.
    try:
        job.rmdir()
    except OSError:
        pass


def _cleanup_empty_stage(record):
    """Remove only an unchanged, empty task staging directory.

    Clearing a task never removes media. This small cleanup avoids leaving
    dozens of empty directories from failed jobs while retaining any partial
    data or any path that cannot be proved to belong to the task.
    """
    try:
        stage = Path(record.get('stage', ''))
        directory = Path(record.get('directory', ''))
        if engine.volume_offline(directory):
            return
        if not stage.is_absolute() or not directory.is_absolute():
            return
        if stage.is_symlink() or directory.is_symlink() or not stage.is_dir() or not directory.is_dir():
            return
        if stage.parent != directory or not stage.name.startswith('.mora-youtube-'):
            return
        identity_value = record.get('stageIdentity')
        stat_value = stage.stat()
        if not engine.matches_download_identity(stage, identity_value, [stat_value.st_dev, stat_value.st_ino],
                                                record.get('volumeUUID')):
            return
        stage.rmdir()  # Refuses a nonempty directory, including any partial media.
    except (OSError, ValueError):
        return


def clear_tasks(state, requests):
    """Clear an explicit task snapshot without touching downloaded media.

    The caller supplies the backend, ID, and status captured when the user
    opened the confirmation. A terminal task that became active meanwhile is
    skipped. Active tasks are asked to stop and are removed only after their
    worker releases its lease. This operation never calls the scheduler, so a
    large clear cannot create more tasks as a side effect.
    """
    if not isinstance(requests, (list, tuple)):
        raise ValueError('清除任务列表格式无效。')
    result = {'cleared': 0, 'skipped': 0, 'failed': 0, 'errors': []}
    stop = []
    seen = set()
    with _queue_lock(state):
        for request in requests:
            if not isinstance(request, Mapping) or request.get('backend') != 'youtube':
                result['failed'] += 1
                result['errors'].append('清除任务列表包含无效的下载引擎。')
                continue
            identifier = str(request.get('id') or '')
            expected = str(request.get('status') or '')
            if not re.fullmatch(r'[0-9a-f]{64}', identifier):
                result['failed'] += 1
                result['errors'].append('清除任务列表包含无效的任务 ID。')
                continue
            if identifier in seen:
                result['skipped'] += 1
                continue
            seen.add(identifier)
            job = state / 'gui/youtube' / identifier
            try:
                record = current(job)
            except FileNotFoundError:
                result['skipped'] += 1
                continue
            except (OSError, json.JSONDecodeError) as exc:
                result['failed'] += 1
                result['errors'].append(f'{identifier[-8:]}: 无法读取任务记录：{exc}')
                continue
            actual = str(record.get('status') or '')
            if expected and expected != actual:
                result['skipped'] += 1
                continue
            if actual == 'waiting' and 'verificationBlocked' in request:
                blocked = (record.get('platform', 'youtube') != 'x'
                           and bool(verification_hold(state)) and not record.get('verification_probe'))
                if request['verificationBlocked'] != bool(blocked):
                    result['skipped'] += 1
                    continue
            try:
                if actual in ('active', 'verifying'):
                    (job / 'pause').touch()
                    stop.append((job, identifier))
                    continue
                _cleanup_empty_stage(record)
                _clear_job_record(job)
                result['cleared'] += 1
            except (OSError, RuntimeError) as exc:
                result['failed'] += 1
                result['errors'].append(f'{identifier[-8:]}: {exc}')
    for job, identifier in stop:
        try:
            pause(job)
        except (OSError, RuntimeError) as exc:
            result['failed'] += 1
            result['errors'].append(f'{identifier[-8:]}: 停止任务失败：{exc}')
            continue
        with _queue_lock(state):
            try:
                record = current(job)
                if str(record.get('status') or '') in RUNNING:
                    result['skipped'] += 1
                    continue
                _cleanup_empty_stage(record)
                _clear_job_record(job)
                result['cleared'] += 1
            except FileNotFoundError:
                result['skipped'] += 1
            except (OSError, RuntimeError, json.JSONDecodeError) as exc:
                result['failed'] += 1
                result['errors'].append(f'{identifier[-8:]}: {exc}')
    with _queue_lock(state):
        if not any((state / 'gui/youtube').glob('*/task.json')):
            _clear_verification_hold_locked(state)
    return result


def retry_failed(state, identifier):
    """Retry one selected verification failure and its explicit batch scope.

    New jobs use ``batchID``. Legacy jobs have no batch marker, so the selected
    task's directory is the only durable scope available. The first reset job
    is the sole verification probe while the queue is held.
    """
    if not re.fullmatch(r'[0-9a-f]{64}', identifier):
        raise ValueError('无效的 YouTube 任务 ID。')
    root = state / 'gui/youtube'
    selected_job = root / identifier
    with _queue_lock(state):
        if not (selected_job / 'task.json').is_file():
            raise RuntimeError('未找到此任务，请刷新列表。')
        selected = current(selected_job)
        if selected.get('platform', 'youtube') == 'x':
            return {'eligible': False, 'queued': 0, 'waiting': 0,
                    'message': 'X 任务不使用 YouTube 验证恢复。请直接重试 X 任务。'}
        if selected.get('status') not in ('error', 'unavailable') or not _verification_failed(selected):
            return {'eligible': False, 'queued': 0, 'waiting': 0,
                    'message': '此任务不具备 YouTube 验证恢复资格。'}
        selected_batch = selected.get('batchID')
        selected_directory = selected.get('directory')
        candidates = []
        for path in root.glob('*/task.json'):
            try:
                record = current(path.parent)
            except (FileNotFoundError, json.JSONDecodeError):
                continue
            if record.get('status') not in ('error', 'unavailable') or not _verification_failed(record):
                continue
            same_batch = selected_batch and record.get('batchID') == selected_batch
            same_legacy_scope = not selected_batch and record.get('directory') == selected_directory
            if same_batch or same_legacy_scope:
                checked_stage(record)
                candidates.append((path.parent, record))
        if not verification_hold(state):
            _set_verification_hold_locked(state, selected)
        probe_available = not _probe_exists_locked(state)
        queued = 0
        for job, record in candidates:
            record.pop('diagnostic', None)
            record.pop('youtubeAccessMode', None)
            record.update(status='waiting', detail='', speed='', path=record.get('directory', ''))
            if probe_available and record.get('id') == selected.get('id'):
                record['verification_probe'] = True
                probe_available = False
            else:
                record.pop('verification_probe', None)
            save(job, record)
            queued += 1
        launch_errors = _schedule_locked(state)
        return {'eligible': True, 'queued': queued, 'waiting': max(0, queued - len(launch_errors)),
                'failed': len(launch_errors), 'verificationHeld': bool(verification_hold(state)),
                'message': f'已准备 {queued} 个任务，其中先验证 1 个任务。'}


def switch_account(state, identifier, cookies, *, profile_id=None, expected_generation=None, expected_epoch=None):
    """Test the selected video's access first, then rotate the queue's fallback grant."""
    import uuid
    import youtube_session

    identifier = _job_identifier(identifier)
    profile_id = str(uuid.UUID(profile_id)) if profile_id is not None else str(uuid.uuid4())
    if not uuid.UUID(profile_id).int:
        raise ValueError('无效的账号配置。')
    if not youtube_session.has_authenticated_cookies(cookies):
        raise ValueError('请先在 Google 页面登录要使用的账号。')

    root = state / 'gui/youtube'
    selected = root / identifier
    def check_selection():
        if not (selected / 'task.json').is_file():
            raise RuntimeError('未找到此任务，请刷新列表。')
        session = youtube_session.status(state)
        if ((expected_generation is not None and expected_generation != session['generation'])
                or (expected_epoch is not None and expected_epoch != (session.get('epoch') or 'legacy'))):
            raise RuntimeError('YouTube 登录状态已变化，请重新打开切换账号流程。')
        return current(selected)

    with _queue_lock(state):
        original = check_selection()
    video = original.get('video_id') or youtube_download.video_id(original['source'])
    if not VIDEO_ID.fullmatch(video):
        raise ValueError('任务没有记录有效的 YouTube 视频地址。')
    with youtube_session.candidate_extraction(state, cookies) as args:
        sample = youtube_download.check_session_media('https://www.youtube.com/watch?v=' + video, browser_args=args)
    if type(sample.get('sampleBytes')) is not int or sample['sampleBytes'] <= 0 or not isinstance(sample.get('videoCodec'), str) or not sample['videoCodec']:
        raise RuntimeError('尚未识别出视频流，暂时无法确认验证结果。')

    errors = []
    queued = 0
    with (root / 'account-switch.lock').open('a+b') as gate:
        fcntl.flock(gate, fcntl.LOCK_EX)
        with _queue_lock(state):
            selected_row = check_selection()
            running = []
            for path in root.glob('*/task.json'):
                row = current(path.parent)
                if row['status'] in ('active', 'verifying') and alive(path.parent):
                    running.append(path.parent)
            committed = youtube_session.commit_candidate(state, profile_id)
        # After this point the marker is the durable source of truth. Return a
        # committed result even when a drive disappears or restarting a worker fails.
        try:
            for job in running:
                (job / 'pause').touch()
            resumable = []
            for job in running:
                try:
                    pause(job)
                    resumable.append(job)
                except (RuntimeError, OSError) as exc:
                    errors.append(str(exc))
            if selected_row['status'] in ('waiting', 'error', 'unavailable') and selected not in resumable:
                resumable.insert(0, selected)
            with _queue_lock(state):
                ready = []
                for job in resumable:
                    try:
                        row = current(job)
                        if row['status'] == 'complete':
                            continue
                        checked_stage(row)
                        row.pop('diagnostic', None)
                        row.pop('youtubeAccessMode', None)
                        row.update(status='waiting', speed='', detail='', path=row['directory'])
                        if job == selected and verification_hold(state) and not _probe_exists_locked(state):
                            row['verification_probe'] = True
                        save(job, row)
                        ready.append(job.name)
                    except (OSError, ValueError, RuntimeError) as exc:
                        errors.append(str(exc))
                fcntl.flock(gate, fcntl.LOCK_UN)
                if ready:
                    with youtube_session.attach(state, cookies):
                        failures = _schedule_locked(state, priority=ready)
                    errors.extend(failures.values())
                    queued = sum(key not in failures for key in ready)
                outcome = current(selected)['status']
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
            errors.append(str(exc))
            outcome = None
    if errors:
        message = '已保存所选 Google 账号，部分任务未能继续。'
    elif outcome == 'complete':
        message = '已保存所选 Google 账号，这条视频已完成。'
    elif outcome == 'paused':
        message = '已保存所选 Google 账号，这条视频保持暂停。'
    else:
        message = '已验证并切换 Google 账号，视频已重新加入下载队列。'
    return dict(switched=True, queued=queued, failed=len(errors), errors=errors[:3], message=message,
                profileID=committed['profileID'], generation=committed['generation'],
                sampleBytes=sample['sampleBytes'], videoCodec=sample['videoCodec'])


def _remove_locked(state, job, record, delete_files):
    stage = Path(record['stage'])
    reply = {'message': '任务已删除，已下载的文件已保留。'}
    if delete_files:
        if record.get('volumeOffline'):
            raise RuntimeError('下载磁盘未连接。接回后可清理文件，或仅移除任务。')
        if record.get('status') == 'unavailable' and record.get('attentionCode') != 'download_file_missing':
            raise RuntimeError('无法确认文件与记录一致，请先检查文件位置。')
        files = []
        if record.get('status') == 'complete' and record.get('path'):
            try:
                actual = identity(Path(record['path']))
            except OSError as exc:
                raise RuntimeError('无法确认文件与记录一致，请先检查文件位置。') from exc
            if not engine.matches_download_identity(record['path'], record.get('fileIdentity'), actual, record.get('volumeUUID')):
                raise RuntimeError('无法确认文件与记录一致，请先检查文件位置。')
            files += file_actions.records_for(record['directory'], [record['path']])
        if stage.exists() or stage.is_symlink():
            stage = checked_stage(record, deleting=True)
            files += file_actions.records_for(stage, stage.iterdir())
        file_actions.trash_records(files)
        reply = {'message': '任务已删除，对应文件已移到废纸篓。' if files else
                  '任务已删除，没有可定位的文件需要清理。'}
    if not record.get('volumeOffline') and stage.is_dir():
        try:
            stage = checked_stage(record, deleting=True)
            if any(stage.iterdir()):
                reply['revealPath'] = str(stage)
            else:
                stage.rmdir()
        except (OSError, RuntimeError):
            if delete_files:
                raise
    _clear_job_record(job)
    return reply


def control(state, request):
    identifier = request['id']
    if not re.fullmatch(r'[0-9a-f]{64}', identifier):
        raise ValueError('无效的 YouTube 任务 ID。')
    if request.get('action') == 'youtubeRetryFailed':
        return retry_failed(state, identifier)
    job = state / 'gui/youtube' / identifier
    action = request['action']
    with _queue_lock(state):
        if not (job / 'task.json').is_file():
            raise RuntimeError('未找到此任务，请刷新列表。')
        record = current(job)
        if action in ('resume', 'retry') and record.get('status') in ('waiting', 'paused', 'error', 'unavailable'):
            checked_stage(record)
        if action == 'remove':
            if record.get('status') in ('active', 'verifying'):
                (job / 'pause').touch()
            else:
                return _remove_locked(state, job, record, request.get('delete_files') == 'true')
        elif action == 'pause' and record.get('status') == 'waiting':
            record.pop('diagnostic', None)
            record.pop('youtubeAccessMode', None)
            record.update(status='paused', detail='')
            save(job, record)
            return {'message': '已暂停'}
        elif action == 'pause' and record.get('status') in ('active', 'verifying'):
            (job / 'pause').touch()
        elif action == 'resume' and record.get('status') in ('paused', 'waiting'):
            record.pop('diagnostic', None)
            record.pop('youtubeAccessMode', None)
            record.update(status='waiting', detail='', speed='', path=record.get('directory', ''))
            save(job, record)
            errors = _schedule_locked(state)
            if errors:
                return {'message': '部分任务未能启动。', 'errors': list(errors.values())[:3]}
            return {'message': '已恢复排队。'}
        elif action == 'retry' and record.get('status') in ('error', 'unavailable'):
            if record.get('platform', 'youtube') == 'x':
                record.pop('diagnostic', None)
                record.update(status='waiting', detail='', speed='', path=record.get('directory', ''))
                record.pop('verification_probe', None)
                save(job, record)
                errors = _schedule_locked(state)
                return {'message': '已重新加入 X 下载队列。', 'errors': list(errors.values())[:3]} if errors else {'message': '已重新加入 X 下载队列。'}
            was_verification_failure = _verification_failed(record)
            if was_verification_failure and not verification_hold(state):
                _set_verification_hold_locked(state, record)
            record.pop('diagnostic', None)
            record.pop('youtubeAccessMode', None)
            record.update(status='waiting', detail='', speed='', path=record.get('directory', ''))
            if verification_hold(state) and not _probe_exists_locked(state):
                record['verification_probe'] = True
            else:
                record.pop('verification_probe', None)
            save(job, record)
            errors = _schedule_locked(state)
            if errors:
                return {'message': '部分任务未能启动。', 'errors': list(errors.values())[:3]}
            return {'message': '已重新加入 YouTube 下载队列'}
        elif (action == 'retry' and record.get('status') == 'waiting'
              and record.get('platform', 'youtube') != 'x' and verification_hold(state)):
            if _probe_exists_locked(state):
                return {'message': '已有一个 YouTube 验证试运行任务，请等待它结束。'}
            record['verification_probe'] = True
            record.pop('youtubeAccessMode', None)
            save(job, record)
            _schedule_locked(state)
            return {'message': '已安排一个 YouTube 验证试运行任务'}
        else:
            return {'message': '任务状态已变化，正在刷新列表。'}

    # Do not hold queue.lock while waiting for the worker lock. The worker
    # needs queue.lock for its final scheduling step.
    pause(job)
    with _queue_lock(state):
        if not (job / 'task.json').is_file():
            return {'message': '任务状态已变化，正在刷新列表。'}
        record = current(job)
        if action == 'remove':
            return _remove_locked(state, job, record, request.get('delete_files') == 'true')
        if record.get('status') == 'paused':
            _schedule_locked(state)
            return {'message': '已暂停'}
        return {'message': '任务状态已变化，正在刷新列表。'}


def publication_names(source, video_id):
    # Use the extractor's sanitized basename, never the raw remote title.
    marker = f' [{video_id}]' if video_id else ''
    stem = source.stem.removesuffix(marker) if marker else source.stem
    if stem in ('', '.', '..'):
        stem = 'YouTube'
    yield stem + source.suffix
    if marker:
        stem += marker
        yield stem + source.suffix
    for number in range(1, 1000):
        yield f'{stem} ({number}){source.suffix}'


def publish(source, directory, video_id=None, *, platform='youtube'):
    if platform == 'x':
        if video_id is not None and (not isinstance(video_id, str) or not re.fullmatch(r'[A-Za-z0-9._:-]{1,256}', video_id)):
            raise ValueError('无效的 X 媒体 ID。')
    elif video_id is not None and not VIDEO_ID.fullmatch(video_id):
        raise ValueError('无效的 YouTube 视频 ID。')
    for name in publication_names(source, video_id):
        target = directory / name
        try:
            file_actions.move_to_unused_name(source, target)
            return target
        except (FileExistsError, IsADirectoryError):
            continue
    raise RuntimeError('下载目录中同名文件过多，请选择其他目录。')


def _save_worker(job, record):
    state = job.parents[2]
    with _queue_lock(state):
        save(job, record)


def work(job, lease_fd):
    record = json.loads((job / 'task.json').read_text())
    state = job.parents[2]
    # Direct test/legacy launches can bypass launch(). X never inherits a
    # YouTube account session, while YouTube starts each extractor attempt
    # without retaining an old access mode.
    record.pop('youtubeAccessMode', None)
    probe_attempt = bool(record.get('verification_probe'))
    pause_file = job / 'pause'
    finished = threading.Event()
    process = None
    if _defer_worker_if_over_limit(job, record, lease_fd):
        return

    def watch_pause():
        while not finished.wait(0.15):
            if pause_file.exists() and process is not None and process.poll() is None:
                # Only this worker holds the process handle for its own yt-dlp.
                # FFmpeg belongs to the same new process group.
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                    if not finished.wait(3) and process.poll() is None:
                        os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                return

    def start(command, **kwargs):
        nonlocal process
        if pause_file.exists():
            raise RuntimeError('已暂停')
        supplied_fds = kwargs.pop('pass_fds', ()) or ()
        pass_fds = tuple(dict.fromkeys((lease_fd, *(int(fd) for fd in supplied_fds))))
        process = subprocess.Popen(command, start_new_session=True, pass_fds=pass_fds, **kwargs)
        # Record the actual extractor invocation only after Popen succeeds.
        record['youtubeAccessMode'] = 'account' if '--cookies' in command else 'anonymous'
        try:
            _save_worker(job, record)
        except (OSError, RuntimeError):
            # A transient state write must not kill an already-running worker.
            pass
        return process

    last_write = 0.0
    def progress(event):
        nonlocal last_write
        if event.get('title'):
            record['name'] = event['title']
        if record.get('platform') == 'x' and event.get('xCheckpoint'):
            record.update(xCheckpoint=event['xCheckpoint'], xFilename=event['xFilename'], mediaURL=event['mediaURL'])
        for key in ('size', 'completedBytes', 'progress', 'speed'):
            if key in event:
                record[key] = event[key]
        if event['status'] in RUNNING:
            record['status'] = event['status']
        now = time.monotonic()
        if now - last_write >= 0.5 or event.get('title') or event.get('xCheckpoint'):
            _save_worker(job, record)
            last_write = now

    threading.Thread(target=watch_pause, daemon=True).start()
    try:
        stage = checked_stage(record)
        if record.get('platform') == 'x':
            import x_transfer
            result = x_transfer.run(record, stage, on_event=progress, pause_file=pause_file)
        else:
            import youtube_session
            def download(session_args):
                return youtube_download.run(record['source'], stage, on_event=progress, popen=start,
                                            browser_args=session_args)
            result = youtube_session.anonymous_first(job.parents[2], download, cancelled=pause_file.exists)
        source = Path(result['path'])
        if source.parent != stage:
            raise RuntimeError('视频文件位置异常。')
        target = publish(source, stage.parent, record.get('video_id') or record.get('mediaID') or youtube_download.video_id(record['source']),
                         platform=record.get('platform', 'youtube'))
        record.update(status='complete', progress=100, size=result['size'], completedBytes=result['size'],
                      path=str(target), name=target.name, fileIdentity=identity(target), completedAt=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), speed='', detail='')
        try:
            record['frameArchive'] = frame_archive.queue_completed(state, record)
        except (OSError, RuntimeError, ValueError):
            record['frameArchive'] = {'ok': False, 'status': 'pending'}
        record.pop('diagnostic', None)
        try:
            if not any(stage.iterdir()):
                stage.rmdir()
        except OSError:
            pass  # The file has already been published.
    except Exception as exc:
        paused = pause_file.exists()
        record.pop('verification_probe', None)
        record.update(status='paused' if paused else 'error', speed='',
                      detail='' if paused else str(exc))
        if not paused and record.get('platform') == 'x':
            try:
                import x_media
                if isinstance(exc, x_media.XMediaError):
                    record['diagnostic'] = exc.diagnostic
            except (ImportError, AttributeError):
                record.pop('diagnostic', None)
        elif not paused and isinstance(exc, youtube_download.YouTubeError):
            record['diagnostic'] = exc.diagnostic
        else:
            record.pop('diagnostic', None)
    finally:
        finished.set()
        # Publish the terminal state and release the worker lease together.
        # An immediate retry must be able to claim this very same job.
        try:
            with _queue_lock(state):
                if record.get('status') == 'complete' and probe_attempt:
                    _clear_verification_hold_locked(state)
                elif record.get('diagnostic', {}).get('code') == BOT_CODE:
                    _set_verification_hold_locked(state, record)
                save(job, record)
                os.close(lease_fd)
                _schedule_locked(state)
        finally:
            if record.get('status') == 'complete':
                # The worker stays detached and releases its download slot
                # before Frame hashes the published file and writes metadata.
                try:
                    frame_archive.archive_task(record, state)
                except (OSError, RuntimeError, ValueError) as exc:
                    frame_archive.completion_failure(state, record, exc)


if __name__ == '__main__':
    work(Path(sys.argv[1]), int(sys.argv[2]))
