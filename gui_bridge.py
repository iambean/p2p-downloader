"""One JSON request on stdin, one JSON response on stdout for the native app.

Snapshots never start an engine. Mutations are serialized with the CLI lock.
"""
import argparse
import base64
import contextlib
import errno
import io
import json
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request

import cli
import engine
from engine import transfer_settings
import file_actions
import http_download
import youtube_download
import x_media
import youtube_queue
import youtube_session
import frame_archive
import hashlib
import shutil


def read_json(path, default):
    return json.loads(path.read_text()) if path.exists() else default


def save_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + '.tmp')
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w') as out:
        json.dump(value, out, ensure_ascii=False)
    tmp.replace(path)


def task(identifier, name, backend, status='waiting', progress=0, size=0, speed='', sources='', path='', detail=''):
    return dict(id=identifier, name=name, backend=backend, status=status,
                progress=max(0, min(100, progress)), size=size, speed=speed,
                sources=sources, path=path, detail=detail)


def parse_queue(text, metadata=None):
    metadata = metadata or {}
    tasks, current = [], None
    for line in text.splitlines():
        line = re.sub(r'^\s*>\s?', '', line).strip()
        header = re.match(r'^([A-Fa-f0-9]{32})\s+(.+)$', line)
        if header:
            key = header[1].lower()
            current = task(key, header[2], 'ed2k', size=metadata.get(key, {}).get('size', 0))
            tasks.append(current)
        elif current and (percentage := re.search(r'\[([\d.]+)%\]', line)):
            current['progress'] = float(percentage[1])
            if sources := re.search(r'(\d+)\s*/\s*(\d+)', line):
                current['sources'] = f'{sources[1]} / {sources[2]}'
            fields = [v.strip() for v in line.split('\t')]
            raw_status = fields[4] if len(fields) > 4 else line
            current['detail'] = raw_status
            if len(fields) > 5 and re.fullmatch(r'\d+\.part\.met', fields[5]):
                current['part_met'] = fields[5]
            status = raw_status.lower()
            if any(word in status for word in ('paused', 'stopped')):
                current['status'] = 'paused'
            elif 'error' in status:
                current['status'] = 'error'
            elif any(word in status for word in ('hash', 'complet')):
                current['status'] = 'verifying'
            elif 'download' in status or re.search(r'\d+\.?\d*\s*(?:KiB|MiB|bytes)/s', line):
                current['status'] = 'active'
            if len(fields) > 7:
                current['speed'] = fields[-1]
    return tasks


def parse_shared(text, active_ids, metadata=None):
    tasks = []
    seen = set(active_ids)
    metadata = metadata or {}
    for line in text.splitlines():
        line = re.sub(r'^\s*>\s?', '', line).strip()
        match = re.match(r'^([A-Fa-f0-9]{32})\s+(/.+)$', line)
        if not match or match[1].lower() in seen:
            continue
        path = Path(match[2])
        if path.suffix in ('.part', '.met'):
            continue
        try:
            info = path.stat()
            size = info.st_size if stat.S_ISREG(info.st_mode) else 0
        except OSError:
            # aMule's shared listing is the completion source of truth. Keep
            # the historical row even when its volume is currently absent.
            size = int(metadata.get(match[1].lower(), {}).get('size') or 0)
        seen.add(match[1].lower())
        item = task(match[1].lower(), path.name, 'ed2k', 'complete', 100,
                    size, path=str(path), detail='aMule 已校验的共享文件')
        item['completedFiles'] = [{'path': str(path), 'bytes': size}]
        tasks.append(item)
    return tasks


class RPCError(RuntimeError):
    def __init__(self, method, code, message):
        super().__init__(message)
        self.method = method
        self.code = code

    def missing_gid(self, identifier):
        return self.code == 1 and re.fullmatch(
            r'GID\s*#?\s*' + re.escape(identifier) + r'\s+(?:is\s+)?not found\.?',
            str(self).strip(), re.I) is not None

    def control_state_changed(self, identifier, method):
        verb = 'paused' if method == 'pause' else 'unpaused'
        return self.code == 1 and self.method == method and re.fullmatch(
            r'GID\s*#?\s*' + re.escape(identifier) + r'\s+cannot be ' + verb + r' now\.?',
            str(self).strip(), re.I) is not None


def rpc(state, method, params=None):
    settings = read_json(state / 'aria2-gui/rpc.json', {})
    if not settings:
        raise RuntimeError('BT 引擎尚未启动。')
    request = urllib.request.Request(f'http://127.0.0.1:{settings["port"]}/jsonrpc',
        data=json.dumps({'jsonrpc': '2.0', 'id': 'p2p-ui', 'method': 'aria2.' + method,
                         'params': ['token:' + settings['secret']] + (params or [])}).encode(),
        headers={'Content-Type': 'application/json'})
    # Local RPC must not use a user's HTTP proxy.
    try:
        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=3) as response:
            result = json.load(response)
    except urllib.error.HTTPError as exc:
        # aria2 sends JSON-RPC errors with HTTP 400. urllib raises before the
        # caller can read that body, including for a successfully removed GID.
        try:
            result = json.load(exc)
        except (ValueError, UnicodeError):
            raise RuntimeError(f'无法读取控制接口错误详情：HTTP {exc.code}') from exc
        finally:
            exc.close()
        if not isinstance(result, dict) or not isinstance(result.get('error'), dict):
            raise RuntimeError(f'控制接口缺少有效的 RPC 错误详情：HTTP {exc.code}') from exc
    if not isinstance(result, dict):
        raise RuntimeError('BT 控制接口返回了无效响应。')
    if 'error' in result:
        detail = result['error']
        if not isinstance(detail, dict):
            raise RuntimeError('BT 控制接口返回了无效错误信息。')
        raise RPCError(method, detail.get('code'), str(detail.get('message', 'BT 操作失败')))
    if 'result' not in result:
        raise RuntimeError('BT 控制接口未返回操作结果。')
    return result['result']


def control_bt(state, identifier, action):
    """Converge on the requested state, even when a displayed snapshot is stale."""
    changed = '任务状态已变化，正在刷新列表。'
    method = 'pause' if action == 'pause' else 'unpause'
    desired = {'paused'} if action == 'pause' else {'active', 'waiting'}
    controllable = {'active', 'waiting', 'paused'}
    try:
        current = rpc(state, 'tellStatus', [identifier])
    except RPCError as exc:
        if exc.missing_gid(identifier):
            return changed
        raise
    if current.get('status') in desired:
        rpc(state, 'saveSession')
        return '任务已处于暂停状态。' if action == 'pause' else '任务已在运行。'
    if current.get('status') not in controllable or current.get('followedBy'):
        return changed
    if action == 'resume' and current.get('dir'):
        engine.existing_output_dir(current['dir'])
    accepted = False
    try:
        rpc(state, method, [identifier])
        accepted = True
    except RPCError as exc:
        if exc.missing_gid(identifier):
            return changed
        if not exc.control_state_changed(identifier, method):
            raise
        # A concurrent control request may already be applying this state.
        # Only treat it as success after a status read confirms the result.
    deadline = time.monotonic() + 3
    while True:
        try:
            current = rpc(state, 'tellStatus', [identifier])
        except RPCError as exc:
            if not exc.missing_gid(identifier):
                raise
            current = {'status': 'removed'}
        if current.get('status') in desired:
            rpc(state, 'saveSession')
            return '已暂停' if action == 'pause' else '已恢复'
        if current.get('status') not in controllable or current.get('followedBy'):
            if accepted:
                rpc(state, 'saveSession')
            return changed
        if time.monotonic() >= deadline:
            if accepted:
                rpc(state, 'saveSession')
            raise RuntimeError('任务仍在切换状态，请稍后再试。')
        time.sleep(0.1)


def configure_transfers(state, request):
    settings = dict(max_concurrent=int(request['max_concurrent']), http_connections=int(request['http_connections']))
    if settings['max_concurrent'] not in engine.MAX_CONCURRENT_VALUES or settings['http_connections'] not in engine.HTTP_CONNECTION_VALUES:
        raise ValueError('下载并发设置无效。')
    previous = transfer_settings(state)['max_concurrent']
    rpc_settings = read_json(state / 'aria2-gui/rpc.json', {})
    if rpc_settings and not refused_local_port(rpc_settings['port']):
        try:
            rpc(state, 'changeGlobalOption', [{'max-concurrent-downloads': str(settings['max_concurrent'])}])
        except OSError as exc:
            if not connection_refused(exc):
                raise
    save_json(state / 'gui/transfer-settings.json', settings)
    if settings['max_concurrent'] > previous and (state / 'gui/youtube').is_dir():
        errors = youtube_queue.schedule(state)
        if errors:
            return {'message': '并发设置已保存，但部分 YouTube 任务未能启动。', 'errors': list(errors.values())[:3]}
    return {'message': '并发设置已保存；单文件连接数对新任务和重试任务生效。'}


def start_bt(state):
    try:
        rpc(state, 'getVersion')
        return
    except (OSError, RuntimeError):
        pass
    binary = engine.require('aria2c')
    work = state / 'aria2-gui'
    work.mkdir(parents=True, mode=0o700, exist_ok=True)
    work.chmod(0o700)
    settings = read_json(work / 'rpc.json', {})
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', settings.get('port', 0)))
        port = sock.getsockname()[1]
    settings = dict(port=port, secret=settings.get('secret', secrets.token_hex(32)))
    session = work / 'session.txt'
    session.touch(mode=0o600, exist_ok=True)
    cfg = work / 'aria2.conf'
    values = {
        'enable-rpc': 'true', 'rpc-listen-all': 'false', 'rpc-listen-port': str(port),
        'rpc-secret': settings['secret'], 'rpc-allow-origin-all': 'false',
        'input-file': str(session), 'save-session': str(session), 'save-session-interval': '15',
        'force-save': 'true', 'max-download-result': '1000', 'max-concurrent-downloads': str(transfer_settings(state)['max_concurrent']),
        'check-integrity': 'true', 'allow-overwrite': 'false', 'auto-file-renaming': 'false',
        'seed-time': '0', 'max-overall-upload-limit': '100K', 'file-allocation': 'none',
        'bt-save-metadata': 'true', 'log': str(work / 'aria2.log'), 'log-level': 'notice',
        'dht-file-path': str(work / 'dht.dat'), 'dht-file-path6': str(work / 'dht6.dat'),
        'dir': str(Path.home() / 'Downloads/P2P/bittorrent'),
    }
    cfg.write_text(''.join(f'{key}={value}\n' for key, value in values.items()))
    cfg.chmod(0o600)
    save_json(work / 'rpc.json', settings)
    with (work / 'startup.log').open('ab') as log:
        proc = subprocess.Popen([binary, '--conf-path=' + str(cfg)], stdin=subprocess.DEVNULL,
                                stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    (work / 'pid').write_text(str(proc.pid))
    for _ in range(30):
        if proc.poll() is not None:
            raise RuntimeError(f'BT 引擎启动失败，请查看 {work / "startup.log"}')
        time.sleep(0.2)
        try:
            rpc(state, 'getVersion')
            return
        except (OSError, RuntimeError):
            pass
    raise RuntimeError('BT 引擎启动超时，请查看启动日志。')


def _aria2_file_issue(files):
    if not files:
        return 'download_file_missing', '引擎没有返回可核对的目标文件。'
    for file in files:
        path = Path(file.get('path') or '')
        if not path.is_absolute():
            return 'download_file_missing', '引擎没有返回可核对的文件路径。'
        try:
            data = path.lstat()
            if not stat.S_ISREG(data.st_mode) or data.st_size != int(file['length']):
                return 'download_file_changed', '文件类型或大小与完成记录不符，请检查文件。'
        except FileNotFoundError:
            return 'download_file_missing', '原位置找不到已下载文件，文件可能已移动。'
        except (OSError, KeyError, TypeError, ValueError):
            return 'download_file_unreadable', '无法核对已下载的文件，请检查文件和访问权限。'
    return None


def bt_task(value, http_info=None):
    files = value.get('files', [])
    selected = [f for f in files if f.get('selected', 'true') == 'true']
    path = selected[0].get('path', '') if selected else ''
    is_http = bool(http_info) or not value.get('bittorrent') and not value.get('infoHash') and any(
        u.get('uri', '').lower().startswith(('http://', 'https://')) for f in files for u in f.get('uris', []))
    name = value.get('bittorrent', {}).get('info', {}).get('name') or Path(path).name or ('正在连接服务器' if is_http else '正在获取磁力元数据')
    size = int(value.get('totalLength', 0)) or int((http_info or {}).get('size', 0))
    done = int(value.get('completedLength', 0))
    status = value.get('status', 'waiting')
    if value.get('followedBy') or status == 'removed':
        return None
    offline = engine.volume_offline(value.get('dir') or path or '')
    rate = int(value.get('downloadSpeed', 0))
    speed = f'{rate / 1048576:.1f} MiB/s' if rate >= 1048576 else f'{rate / 1024:.0f} KiB/s' if rate else ''
    item = task(value['gid'], name, 'bt', status, 100 if status == 'complete' else 100 * done / size if size else 0, size,
                speed, '' if is_http else value.get('connections', '0'),
                path if Path(path).is_absolute() else value.get('dir', ''), value.get('errorMessage', ''))
    original = (http_info or {}).get('source')
    info_hash = value.get('infoHash')
    if original:
        item['downloadAddress'] = original
    elif isinstance(info_hash, str) and re.fullmatch(r'[0-9a-fA-F]{40}', info_hash):
        item['downloadAddress'] = f'magnet:?xt=urn:btih:{info_hash.lower()}'
    if status == 'complete':
        item['completedFiles'] = [
            {'path': f.get('path'), 'bytes': int(f.get('length', 0) or 0)}
            for f in selected if isinstance(f.get('path'), str) and Path(f['path']).is_file()
        ]
    if status == 'error':
        upstream = youtube_download._sanitize_upstream(value.get('errorMessage', ''))
        code = str(value.get('errorCode') or '')
        if upstream or code:
            item['diagnostic'] = dict(code='aria2_' + (code or 'error'), stage='download', upstream=upstream)
            item['detail'] = upstream
    if offline:
        item['volumeOffline'] = True
    if is_http:
        item.update(transferProtocol='http', completedBytes=done,
                    retryAvailable=bool(http_info and http_info.get('source') and http_info.get('directory')))
        if status == 'complete' and http_info and http_info.get('size') and size != http_info['size']:
            item.update(status='error', detail='下载文件大小与服务器预告不一致，未标记为完成。')
        error_code = str(value.get('errorCode', ''))
        if status == 'error':
            friendly = {'3': '下载地址不存在或已失效（HTTP 404）。',
                        '8': '服务器不支持从断点续传，已保留未完成文件。',
                        '9': '下载目录空间不足。',
                        '13': '目标文件已经存在，未覆盖。',
                        '22': '下载服务器拒绝了请求，链接可能已过期；请尝试新的直链。'}
            item['detail'] = friendly.get(error_code, item['detail'])
    return item


def add_http(state, item, destination):
    directory = engine.output_dir(destination or str(Path.home() / 'Downloads/P2P/http'))
    if directory in (Path.home(), Path('/')):
        raise ValueError('请使用专用下载目录，不要选择用户主目录或系统根目录。')
    registry_path = state / 'gui/http-downloads.json'
    registry = read_json(registry_path, {})
    key = hashlib.sha256((item['source'] + '\n' + str(directory)).encode()).hexdigest()
    previous = registry.get(key, {})
    info = http_download.probe(item['source'])
    start_bt(state)
    old = None
    if previous.get('gid'):
        try:
            old = rpc(state, 'tellStatus', [previous['gid']])
        except RPCError as exc:
            if not exc.missing_gid(previous['gid']):
                raise
        exists_complete = old and old.get('status') == 'complete' and (bt_task(old, previous) or {}).get('status') == 'complete'
        if old and (old.get('status') in ('active', 'waiting', 'paused') or exists_complete):
            return {'message': '该链接已在下载列表中。'}
    name = previous.get('name') or info['name']
    target = directory / http_download.safe_name(name)
    if previous and (target.is_symlink() or Path(str(target) + '.aria2').is_symlink()):
        raise RuntimeError('下载文件路径包含符号链接，未开始下载。')
    occupied = {f.get('path') for v in rpc(state, 'tellActive') + rpc(state, 'tellWaiting', [0, 1000]) if v.get('gid') != previous.get('gid') for f in v.get('files', [])}
    if previous and str(target) in occupied:
        raise RuntimeError('其他下载任务仍在使用这些文件，文件已保留。')
    if previous and target.exists():
        for validator in ('etag', 'modified', 'size'):
            if previous.get(validator) and info.get(validator) and previous[validator] != info[validator]:
                raise RuntimeError('服务器文件已变化，已保留旧文件；请使用新的下载目录。')
        if not Path(str(target) + '.aria2').is_file():
            raise RuntimeError('已有文件缺少续传记录，未覆盖；请使用新的下载目录。')
    if not previous:
        reserved = {r.get('path') for r in registry.values()}
        reserved.update(occupied)
        if target.exists() or target.is_symlink() or Path(str(target) + '.aria2').exists() or Path(str(target) + '.aria2').is_symlink() or str(target) in reserved:
            original = Path(info['name'])
            name = original.stem + '-' + key[:10] + original.suffix
            target = directory / name
            if target.exists() or target.is_symlink() or Path(str(target) + '.aria2').exists() or Path(str(target) + '.aria2').is_symlink() or str(target) in reserved:
                raise RuntimeError('目标文件已经存在，未覆盖。')
    allocated = target.stat().st_blocks * 512 if target.is_file() else 0
    remaining = max(0, info['size'] - min(info['size'], allocated))
    if remaining and shutil.disk_usage(directory).free < remaining + 256 * 1024 * 1024:
        raise RuntimeError('下载目录空间不足。')
    connections = 1 if info.get('accepts_ranges') is False else transfer_settings(state)['http_connections']
    opts = dict(http_download.options(name, connections), dir=str(directory))
    gid = rpc(state, 'addUri', [[item['source']], opts])
    registry[key] = dict(info, name=name, source=item['source'], directory=str(directory), path=str(target), gid=gid)
    save_json(registry_path, registry)
    frame_archive.register_intent(state, {
        'backend': 'bt', 'id': gid, 'source': item['source'], 'name': name,
        'directory': str(directory), 'status': 'waiting',
    })
    frame_archive.ensure_monitor_started(state)
    rpc(state, 'saveSession')
    if old and old.get('status') in ('error', 'removed', 'complete'):
        try:
            rpc(state, 'removeDownloadResult', [previous['gid']])
        except RPCError as exc:
            if not exc.missing_gid(previous['gid']):
                raise
    return {'message': '已加入普通下载队列', 'acceptedDirectory': str(directory)}


def request_managed_ed2k_shutdown(state, port):
    """Use aMule's graceful signal path only for this profile's verified daemon.

    Some macOS builds do not exit reliably on EC shutdown. SIGTERM is handled by
    aMule's normal shutdown routine. Never resend it: aMule resets its signal
    handler after the first request, so a second signal could terminate abruptly.
    """
    pidfile = state / 'amule/config/amuled.pid'
    try:
        pid = int(pidfile.read_text().strip())
    except (OSError, ValueError):
        return False
    if pid <= 1:
        return False
    result = subprocess.run(['ps', '-ww', '-p', str(pid), '-o', 'uid=', '-o', 'lstart=', '-o', 'command='],
                            capture_output=True, text=True, timeout=3)
    fields = result.stdout.strip().split(None, 6)
    binary = engine.binary('amuled')
    expected = f'{binary} --config-dir {state / "amule/config"} --log-stdout'
    if result.returncode or len(fields) != 7 or fields[0] != str(os.getuid()) or fields[6] != expected:
        return False
    lsof = shutil.which('lsof')
    if not lsof:
        return False
    listener = subprocess.run([lsof, '-nP', '-a', '-p', str(pid), '-iTCP:' + str(port), '-sTCP:LISTEN', '-Fp'],
                              capture_output=True, text=True, timeout=3)
    if listener.returncode or f'p{pid}' not in listener.stdout.splitlines():
        return False
    engine.ec(state, 'status', timeout=5)  # Do not bypass a failed EC authentication.
    marker = state / 'amule/config/shutdown-request.json'
    identity = dict(pid=pid, identity=result.stdout.strip())
    if read_json(marker, {}) != identity:
        save_json(marker, identity)
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        except OSError:
            marker.unlink(missing_ok=True)
            raise
    return True


def stop_engine(state, backend):
    managed = False
    if backend not in ('bt', 'ed2k'):
        raise ValueError('未知下载引擎。')
    if backend == 'bt':
        settings = read_json(state / 'aria2-gui/rpc.json', {})
        if not settings or refused_local_port(settings['port']):
            return {'message': '引擎尚未运行。'}
        port = settings['port']
        # Persist the queue before requesting an orderly shutdown. Never kill
        # an engine when authentication or saving its session fails.
        rpc(state, 'saveSession')
        rpc(state, 'shutdown')
    else:
        if not (state / 'amule/config/amule.conf').exists():
            return {'message': '引擎尚未运行。'}
        port = cli.config(state).getint('ExternalConnect', 'ECPort')
        if refused_local_port(port):
            return {'message': '引擎尚未运行。'}
        managed = request_managed_ed2k_shutdown(state, port)
        if not managed:
            engine.ec(state, 'shutdown')
    # aMule can spend tens of seconds flushing its state on slower disks.
    # Stay within the native bridge timeout and never force-kill the process.
    deadline = time.monotonic() + 45
    retry_at = deadline - 43
    retries = 0
    while not refused_local_port(port):
        now = time.monotonic()
        if now >= deadline:
            raise RuntimeError('引擎正在停止，请稍后刷新。')
        if backend == 'ed2k' and not managed and retries < 4 and now >= retry_at:
            # amulecmd sends shutdown without waiting for an acknowledgement.
            # A successful client exit alone therefore does not prove delivery.
            retries += 1
            retry_at = now + 2
            try:
                engine.ec(state, 'shutdown', timeout=min(5, deadline - now))
            except subprocess.TimeoutExpired:
                pass  # Still bounded by the deadline and retry count.
            except (OSError, RuntimeError):
                if refused_local_port(port):
                    break
                raise  # Do not conceal authentication or other real failures.
        time.sleep(0.2)
    return {'message': '引擎已停止，任务和文件已保留。'}


def refused_local_port(port):
    with socket.socket() as probe:
        probe.settimeout(0.25)
        return probe.connect_ex(('127.0.0.1', port)) == errno.ECONNREFUSED


def connection_refused(error):
    reason = error.reason if isinstance(error, urllib.error.URLError) else error
    return isinstance(reason, OSError) and reason.errno == errno.ECONNREFUSED


def snapshot(state):
    result = dict(tasks=[], engines=[], downloadSpeed='0 B/s', folders={}, transferSettings=transfer_settings(state))
    result['youtubeSession'] = youtube_session.status(state)
    metadata = read_json(state / 'gui/tasks.json', {})
    configured = (state / 'amule/config/amule.conf').exists()
    amule = dict(id='ed2k', name='eD2k', available=bool(engine.binary('amulecmd')), running=False,
                 detail='尚未配置' if not configured else '未启动')
    if configured:
        result['folders']['ed2k'] = cli.config(state).get('eMule', 'IncomingDir')
        try:
            status = engine.ec(state, 'status')
            amule['running'] = True
            net = re.search(r'eD2k:\s*([^\n]+)', status)
            amule['detail'] = net[1].strip() if net else '控制连接正常'
            speed = re.search(r'Download:\s*([^\n]+)', status)
            if speed:
                result['downloadSpeed'] = speed[1].strip()
            queue = parse_queue(engine.ec(state, 'show dl'), metadata)
            temp = Path(cli.config(state).get('eMule', 'TempDir'))
            for item in queue:
                item['path'] = str(temp / item['part_met'].removesuffix('.met')) if item.get('part_met') else str(temp)
            result['tasks'] += queue
            shared = parse_shared(engine.ec(state, 'show shared'), {t['id'] for t in queue}, metadata)
            result['tasks'] += shared
        except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
            amule['running'] = False
            # A stopped local service is expected after reboot/explicit shutdown.
            # Do not hide authentication, protocol, or filesystem failures.
            port = cli.config(state).getint('ExternalConnect', 'ECPort')
            if f'Unable to connect to 127.0.0.1:{port}' in str(exc) and refused_local_port(port):
                amule['detail'] = '引擎未启动，可点击下方按钮启动'
            else:
                amule['detail'] = '控制连接不可用'
                amule['error'] = str(exc)
    result['engines'].append(amule)
    bt = dict(id='bt', name='HTTP / BitTorrent', available=bool(engine.binary('aria2c')), running=False, detail='未启动')
    if (state / 'aria2-gui/rpc.json').exists():
        try:
            # A GID can move queues between RPC calls. Keep its latest state,
            # even when that state hides a removed or superseded metadata GID.
            values = {v['gid']: v for v in rpc(state, 'tellActive')}
            for method in ('tellWaiting', 'tellStopped'):
                offset = 0
                while True:
                    page = rpc(state, method, [offset, 1000])
                    values.update((v['gid'], v) for v in page)
                    if len(page) < 1000:
                        break
                    offset += len(page)
            bt.update(running=True, detail='就绪')
            http_records = {r.get('gid'): r for r in read_json(state / 'gui/http-downloads.json', {}).values()}
            result['tasks'] += [parsed for value in values.values() if (parsed := bt_task(value, http_records.get(value['gid']))) is not None]
        except (OSError, RuntimeError) as exc:
            bt['running'] = False
            if connection_refused(exc):
                bt['detail'] = '引擎未启动，可点击下方按钮启动'
            else:
                bt['detail'] = '控制连接不可用'
                bt['error'] = str(exc)
    result['engines'].append(bt)
    youtube_tasks = youtube_queue.tasks(state)
    result['tasks'].extend(youtube_tasks)
    result['youtubeRecovery'] = youtube_queue.recovery_status(state, youtube_tasks)
    result['folders']['youtube'] = str(youtube_queue.DEFAULT_DIRECTORY)
    result['folders']['bt'] = str(Path.home() / 'Downloads/P2P/bittorrent')
    hidden = read_json(state / 'gui/hidden-completed.json', [])
    result['tasks'] = [t for t in result['tasks'] if not (t['backend'] == 'ed2k' and t['status'] == 'complete' and t['id'] in hidden)]
    # Failed filesystem cleanup remains actionable even after the engine removed
    # the task. The next delete can retry cleanup or retain the remaining files.
    for path in sorted((state / 'gui/pending-cleanup').glob('*.json')):
        plan = read_json(path, {})
        if plan.get('task'):
            item = dict(plan['task'], status='error', pendingCleanup=True, retryAvailable=False,
                        speed='', detail='任务已停止，文件清理未完成；可再次删除重试。')
            item['volumeOffline'] = engine.volume_offline(item.get('path') or '') or any(
                engine.volume_offline(entry.get('path') or '') for entry in plan.get('records', []))
            if plan.get('lastError'):
                item['diagnostic'] = dict(code='cleanup_failed', stage='cleanup', upstream=plan['lastError'])
            result['tasks'] = [t for t in result['tasks'] if (t['backend'], t['id']) != (item['backend'], item['id'])]
            result['tasks'].append(item)
    return _archive_completion_transitions(state, result)


def hide_completed(state, identifier, hidden=True):
    path = state / 'gui/hidden-completed.json'
    values = set(read_json(path, []))
    if hidden:
        values.add(identifier)
    else:
        values.discard(identifier)
    save_json(path, sorted(values))


def _archive_completion_transitions(state, result):
    """Queue explicit completions and return their status without waiting for Frame.

    The first snapshot establishes a baseline and therefore cannot sweep old
    completed history into Frame. A selected retry can still archive a legacy
    completion explicitly.
    """
    path = state / 'gui/frame-archive-observed.json'
    previous_observed = read_json(path, {})
    observed = dict(previous_observed) if isinstance(previous_observed, dict) else {}
    ledger = frame_archive.ledger_snapshot(state)
    intents = ledger.get('intents', {})
    if not isinstance(intents, dict):
        intents = {}
    for item in result.get('tasks') or []:
        backend, identifier = item.get('backend'), item.get('id')
        if not isinstance(backend, str) or not isinstance(identifier, str):
            continue
        key = backend + ':' + identifier
        previous = observed.get(key) if isinstance(observed.get(key), dict) else None
        signature = {'status': item.get('status'), 'path': item.get('path'), 'size': item.get('size')}
        intent = intents.get(key) if isinstance(intents.get(key), dict) else None
        address = (intent or {}).get('source') or item.get('downloadAddress')
        if isinstance(address, str) and address.strip():
            item['downloadAddress'] = address
            item.setdefault('source', address)
        if item.get('status') == 'complete':
            outcome = (intent or {}).get('outcome') or item.get('frameArchive') or frame_archive.result_for_task(item, state, ledger=ledger)
            newly_finished = previous and previous.get('status') != 'complete'
            pending = (outcome or {}).get('status') == 'pending'
            if (not outcome or pending) and not (intent or {}).get('completion') and (
                    pending or newly_finished or (intent and intent.get('status') == 'pending')):
                try:
                    outcome = frame_archive.queue_completed(state, item)
                except (OSError, RuntimeError, ValueError) as exc:
                    outcome = {'ok': False, 'status': 'error', 'error': str(exc)}
            if outcome:
                item['frameArchive'] = outcome
        if observed.get(key) != signature:
            observed[key] = signature
    if observed != previous_observed:
        save_json(path, observed)
    try:
        frame_archive.ensure_monitor_started(state)
    except OSError:
        pass  # The saved intent remains available for a later refresh.
    return result


def cleanup_plan_path(state, backend, identifier):
    return state / 'gui/pending-cleanup' / f'{backend}-{identifier}.json'


def _reveal_location(path, *, completed=False, file_identity=None, expected_size=None, volume_uuid=None):
    """Validate one recorded location for an explicit Finder request.

    Snapshot generation deliberately does not call this.  A missing removable
    volume therefore cannot turn a historical completed row into an error.
    """
    raw = str(path or '')
    if not raw or not raw.startswith('/'):
        raise RuntimeError('任务没有记录可打开的文件位置。')
    location = Path(raw).expanduser()
    if engine.volume_offline(location):
        raise RuntimeError(f'下载目录所在磁盘未连接：{raw}')
    try:
        info = location.lstat()
    except FileNotFoundError as exc:
        raise RuntimeError(f'找不到原记录中的路径：{raw}') from exc
    except OSError as exc:
        raise RuntimeError(f'无法读取原记录中的路径：{raw}') from exc
    if stat.S_ISLNK(info.st_mode):
        raise RuntimeError(f'原记录中的路径是符号链接，未打开：{raw}')
    if completed:
        if not stat.S_ISREG(info.st_mode):
            raise RuntimeError(f'完成记录对应的文件已不存在：{raw}')
        if expected_size is not None and info.st_size != int(expected_size):
            raise RuntimeError(f'文件大小与完成记录不一致：{raw}')
        if file_identity:
            actual = [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns]
            if not engine.matches_download_identity(location, file_identity, actual, volume_uuid, allow_legacy_remount=True):
                raise RuntimeError(f'完成记录对应的文件已被移动或替换：{raw}')
    elif not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
        raise RuntimeError(f'原记录中的路径不是可打开的文件或目录：{raw}')
    return str(location)


def reveal_task(state, request):
    """Resolve a task's exact recorded path for an explicit Finder action."""
    backend = request.get('backend')
    identifier = str(request.get('id') or '').lower()
    if backend == 'youtube':
        if not re.fullmatch(r'[0-9a-f]{64}', identifier):
            raise ValueError('无效的 YouTube 任务 ID。')
        task_path = state / 'gui/youtube' / identifier / 'task.json'
        try:
            record = read_json(task_path, None)
        except (OSError, json.JSONDecodeError) as exc:
            raise RuntimeError('无法读取任务记录，请刷新列表。') from exc
        if not isinstance(record, dict):
            raise RuntimeError('未找到此任务，请刷新列表。')
        if record.get('directory'):
            engine.existing_output_dir(record['directory'])
        if youtube_queue.failed_with_no_data(record):
            stage = youtube_queue.checked_stage(record)
            video_id = record.get('video_id')
            # Finder may reveal the retained output for inspection. Only a
            # successfully finished job is published to the download folder.
            files = [f for f in stage.iterdir()
                     if video_id and not f.name.startswith('.') and f.stem.endswith(f'[{video_id}]')
                     and f.suffix.lower() in ('.mp4', '.mkv', '.webm') and not f.is_symlink() and f.is_file()]
            return {'revealPath': _reveal_location(files[0] if len(files) == 1 else stage)}
        location = record.get('path') or record.get('directory')
        return {'revealPath': _reveal_location(
            location,
            completed=record.get('status') == 'complete',
            file_identity=record.get('fileIdentity'), volume_uuid=record.get('volumeUUID'),
            expected_size=record.get('size') or None,
        )}

    if backend == 'bt' and re.fullmatch(r'[0-9a-f]{16}', identifier):
        info = next((r for r in read_json(state / 'gui/http-downloads.json', {}).values()
                     if r.get('gid') == identifier), {})
        try:
            value = rpc(state, 'tellStatus', [identifier])
        except (OSError, RuntimeError) as exc:
            if not info:
                raise RuntimeError('下载引擎未提供这个任务的原始位置。') from exc
            value = {}
        files = [f for f in value.get('files', []) if f.get('selected', 'true') == 'true']
        first = files[0] if files else {}
        directory = info.get('directory') or value.get('dir')
        location = first.get('path') or info.get('path')
        completed = value.get('status') == 'complete' or (not value and request.get('status') == 'complete')
        if not completed and directory and (not location or not Path(location).exists()):
            location = directory
        expected = first.get('length', info.get('size') or None)
        path = _reveal_location(location, completed=completed, expected_size=expected)
        if completed and info and info.get('content_type') not in ('text/html', 'application/xhtml+xml'):
            try:
                with Path(path).open('rb') as stream:
                    prefix = stream.read(512).lstrip().lower()
            except OSError as exc:
                raise RuntimeError(f'无法读取原记录中的路径：{path}') from exc
            if prefix.startswith((b'<!doctype html', b'<html', b'<head', b'<body')):
                raise RuntimeError(f'此位置保存的是网页，请检查下载链接：{path}')
        return {'revealPath': path}

    if backend == 'ed2k' and re.fullmatch(r'[0-9a-f]{32}', identifier):
        metadata = read_json(state / 'gui/tasks.json', {})
        queue = parse_queue(engine.ec(state, 'show dl'), metadata)
        active = next((value for value in queue if value['id'] == identifier), None)
        if active:
            directory = engine.existing_output_dir(cli.config(state).get('eMule', 'TempDir'))
            if active.get('part_met'):
                partial = directory / active['part_met'].removesuffix('.met')
                if partial.exists():
                    return {'revealPath': _reveal_location(partial)}
            return {'revealPath': _reveal_location(directory)}
        shared = parse_shared(engine.ec(state, 'show shared'), set(), metadata)
        item = next((value for value in shared if value['id'] == identifier), None)
        if not item:
            raise RuntimeError('找不到原记录中的完成文件。')
        return {'revealPath': _reveal_location(item['path'], completed=True,
                                              expected_size=metadata.get(identifier, {}).get('size') or None)}
    raise ValueError('未知下载引擎或无效任务 ID。')


def finish_cleanup(state, backend, identifier, records=None, item=None):
    path = cleanup_plan_path(state, backend, identifier)
    if not path.exists():
        if records is None:
            return 0
        save_json(path, {'records': records, 'task': item})
    plan = read_json(path, {})
    if any(engine.volume_offline(r['path']) for r in plan['records']):
        raise RuntimeError('下载磁盘未连接。接回后可清理文件，或仅移除任务。')
    count = sum(Path(r['path']).is_file() for r in plan['records'])
    try:
        file_actions.trash_records(plan['records'])
    except Exception as exc:
        plan['lastError'] = youtube_download._sanitize_upstream(str(exc))
        save_json(path, plan)
        raise RuntimeError(f'任务已停止，但文件清理未完成，可再次删除重试：{exc}') from exc
    path.unlink()
    return count


def finish_bt_files(state, identifier, value, delete_files):
    path = cleanup_plan_path(state, 'bt', identifier)
    if not delete_files:
        path.unlink(missing_ok=True)
        return 0
    if path.exists():
        records = read_json(path, {})['records']
    else:
        if value is None:
            return 0
        records = file_actions.bt_records(value)
    item = bt_task(value) if value else None
    if not item:
        name = (value or {}).get('bittorrent', {}).get('info', {}).get('name', '文件清理未完成')
        item = task(identifier, name, 'bt', 'error')
    if not path.exists():
        save_json(path, {'records': records, 'task': item})
    # Do not remove files still used by a different active GUI download.
    targets = {str(Path(r['path']).resolve()) for r in records}
    for other in rpc(state, 'tellActive') + rpc(state, 'tellWaiting', [0, 1000]):
        if other.get('gid') != identifier and any(str(Path(f.get('path', '')).resolve()) in targets for f in other.get('files', []) if f.get('path')):
            raise RuntimeError('其他下载任务仍在使用这些文件，文件已保留。')
    return finish_cleanup(state, 'bt', identifier, records, item)


def remove_bt(state, identifier, visited=None, delete_files=False, value=None):
    if not re.fullmatch(r'[a-fA-F0-9]{16}', identifier):
        raise ValueError('无效的 BT 任务 ID。')
    visited = visited if visited is not None else set()
    if identifier in visited:
        return 0
    visited.add(identifier)
    if value is None:
        try:
            value = rpc(state, 'tellStatus', [identifier])
        except RPCError as exc:
            if exc.missing_gid(identifier):
                return finish_bt_files(state, identifier, None, delete_files)
            raise
    if delete_files:
        row = bt_task(value)
        if row and row.get('volumeOffline'):
            raise RuntimeError('下载磁盘未连接。接回后可清理文件，或仅移除任务。')
        if row and row['status'] == 'complete':
            selected = [f for f in value.get('files', []) if f.get('selected', 'true') == 'true']
            if _aria2_file_issue(selected):
                raise RuntimeError('无法确认文件与记录一致，请先检查文件位置。')
        if row and row['status'] == 'unavailable':
            raise RuntimeError('无法确认文件与记录一致，请先检查文件位置。')
    if value['status'] in ('active', 'waiting', 'paused'):
        try:
            rpc(state, 'remove', [identifier])
        except RPCError as exc:
            if exc.missing_gid(identifier):
                return finish_bt_files(state, identifier, value, delete_files)
            raise
        deadline = time.monotonic() + 8
        while True:
            try:
                value = rpc(state, 'tellStatus', [identifier])
            except RPCError as exc:
                if exc.missing_gid(identifier):
                    return finish_bt_files(state, identifier, value, delete_files)
                raise
            if value['status'] not in ('active', 'waiting', 'paused'):
                break
            if time.monotonic() >= deadline:
                raise RuntimeError('任务正在停止，请稍后刷新再删除；未删除本地文件。')
            time.sleep(0.2)
    # A magnet can finish retrieving metadata between display and deletion.
    # Its child is the same requested download and must not keep running.
    count = 0
    for child in value.get('followedBy', []):
        count += remove_bt(state, child, visited, delete_files)
    count += finish_bt_files(state, identifier, value, delete_files)
    try:
        rpc(state, 'removeDownloadResult', [identifier])
    except RPCError as exc:
        if not exc.missing_gid(identifier):
            raise
    return count


def session_without_gid(content, identifier):
    """Remove one aria2 input-file entry, preserving all other bytes."""
    lines = content.splitlines(keepends=True)
    result = []
    entry = []
    gid_option = b'gid=' + identifier.encode()
    for line in [*lines, b'']:
        if not line or (line.strip() and not line.startswith((b' ', b'\t', b'#'))):
            if any(option.strip().lower() == gid_option for option in entry[1:]):
                result.extend(part for part in entry if not part.strip() or part.startswith(b'#'))
            else:
                result.extend(entry)
            entry = []
        entry.append(line)
    return b''.join(result)


def remove_offline_bt(state, identifier, pending, delete_files):
    work = state / 'aria2-gui'
    pidfile = work / 'pid'
    if pidfile.exists() and (pid := pidfile.read_text().strip()).isdigit():
        command = subprocess.run(['ps', '-ww', '-p', pid, '-o', 'command='],
                                 capture_output=True, text=True).stdout
        if '--conf-path=' + str(work / 'aria2.conf') in command:
            raise RuntimeError('BT 引擎正在切换状态，请稍后重试。')

    session = work / 'session.txt'
    before = session.read_bytes() if session.exists() else b''
    after = session_without_gid(before, identifier)
    existing = []
    if delete_files:
        for record in read_json(pending, {})['records']:
            root = Path(record['root'])
            try:
                root.stat()
            except FileNotFoundError:
                # A deleted local folder has no remaining files. An unplugged
                # volume must keep its cleanup plan for the next mount.
                for ancestor in root.parents:
                    try:
                        device = ancestor.stat().st_dev
                        break
                    except FileNotFoundError:
                        continue
                else:
                    device = None
                unmounted = (root.parts[:2] == ('/', 'Volumes') and
                             (len(root.parts) < 3 or not os.path.ismount(Path('/Volumes') / root.parts[2])))
                if device != record['device'] or unmounted:
                    raise RuntimeError('下载磁盘不可用。请接回磁盘后重试，或选择仅删除任务。')
                continue
            path = file_actions.checked_path(root, record['path'], record['device'])
            try:
                path.lstat()
            except FileNotFoundError:
                continue
            existing.append(record)
        if existing and any(line.strip() and not line.startswith((b' ', b'\t', b'#')) for line in after.splitlines()):
            raise RuntimeError('有其他待恢复的任务。请启动 BT 引擎以检查文件占用，或选择仅删除任务。')
    if before != after:
        # All Mora engine start/stop and remove operations take the mutation lock.
        tmp = session.with_suffix('.tmp')
        with os.fdopen(os.open(tmp, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600), 'wb') as stream:
            stream.write(after)
        tmp.replace(session)
    file_actions.trash_records(existing)
    pending.unlink()
    if not delete_files:
        return {'message': '任务已删除，已下载的文件已保留。'}
    return {'message': '任务已删除，对应文件已移到废纸篓。' if existing else '任务已删除，没有可定位的文件需要清理。'}


class _ClearTargetChanged(Exception):
    """A confirmed row disappeared or changed status before removal."""


def remove_task(state, request, *, expected_status=None, http_by_gid=None):
    identifier = request['id'].lower()
    delete_files = request.get('delete_files') == 'true'
    if request['backend'] == 'bt':
        if not re.fullmatch(r'[a-f0-9]{16}', identifier):
            raise ValueError('无效的 BT 任务 ID。')
        pending = cleanup_plan_path(state, 'bt', identifier)
        if pending.exists():
            if expected_status is not None and expected_status != 'error':
                raise _ClearTargetChanged
            settings = read_json(state / 'aria2-gui/rpc.json', {})
            if not settings or refused_local_port(settings['port']):
                return remove_offline_bt(state, identifier, pending, delete_files)
        value = None
        if expected_status is not None:
            try:
                value = rpc(state, 'tellStatus', [identifier])
            except RPCError as exc:
                if not exc.missing_gid(identifier):
                    raise
                if not pending.exists():
                    raise _ClearTargetChanged from exc
                pending.unlink()
                return {'message': '任务已删除，已下载的文件已保留。'}
            if pending.exists() and value['status'] in ('complete', 'removed', 'error'):
                actual = 'error'
            else:
                item = bt_task(value, (http_by_gid or {}).get(identifier))
                actual = item['status'] if item else None
            if actual != expected_status:
                raise _ClearTargetChanged
        try:
            count = remove_bt(state, identifier, delete_files=delete_files, value=value)
        finally:
            # Persist cancellation even if clearing a stopped result fails.
            rpc(state, 'saveSession')
        if delete_files:
            return {'message': '任务已删除，对应文件已移到废纸篓。' if count else '任务已删除，没有可定位的文件需要清理。'}
        return {'message': '任务已删除，已下载的文件已保留。'}
    if request['backend'] != 'ed2k' or not re.fullmatch(r'[a-f0-9]{32}', identifier):
        raise ValueError('无效的下载引擎或文件哈希。')
    pending = cleanup_plan_path(state, 'ed2k', identifier)
    if pending.exists():
        if expected_status is not None and expected_status != 'error':
            raise _ClearTargetChanged
        was_complete = (read_json(pending, {}).get('task') or {}).get('status') == 'complete'
        if delete_files:
            finish_cleanup(state, 'ed2k', identifier)
        else:
            pending.unlink()
        if was_complete:
            hide_completed(state, identifier)
        return {'message': '文件已移到废纸篓。' if delete_files else '任务已删除，剩余文件已保留。'}
    queue = parse_queue(engine.ec(state, 'show dl'))
    current = next((t for t in queue if t['id'] == identifier), None)
    if current:
        if expected_status is not None and current['status'] != expected_status:
            raise _ClearTargetChanged
        response = engine.ec(state, 'pause ' + identifier)
        if 'Operation was successful' not in response:
            raise RuntimeError('无法暂停任务，未删除文件。')
        current = next((t for t in parse_queue(engine.ec(state, 'show dl')) if t['id'] == identifier), None)
        if not current or current['status'] != 'paused':
            raise RuntimeError('任务状态已变化，请刷新后重试；未删除文件。')
        temp = cli.config(state).get('eMule', 'TempDir')
        retained = file_actions.retain_partial(temp, current.get('part_met', ''), identifier, current['name'])
        try:
            response = engine.ec(state, 'cancel ' + identifier)
            if 'Operation was successful' not in response:
                raise RuntimeError('客户端未确认删除成功，请刷新后重试。')
            if any(t['id'] == identifier for t in parse_queue(engine.ec(state, 'show dl'))):
                raise RuntimeError('任务仍在队列中，请稍后刷新。')
        except Exception:
            # Only roll back if the same task is definitely still registered.
            try:
                if any(t['id'] == identifier for t in parse_queue(engine.ec(state, 'show dl'))):
                    file_actions.restore_retained_data(retained)
            except Exception:
                pass  # Preserved data remains in the recovery directory.
            raise RuntimeError(f'无法确认取消结果，文件已保留在恢复目录：{retained}')
        metadata = read_json(state / 'gui/tasks.json', {})
        metadata.pop(identifier, None)
        save_json(state / 'gui/tasks.json', metadata)
        if delete_files:
            records = file_actions.records_for(retained.parent, [p for p in retained.iterdir() if p.is_file()])
            finish_cleanup(state, 'ed2k', identifier, records, current)
            return {'message': '任务已删除，未完成的文件和续传数据已移到废纸篓。'}
        return {'message': '任务已删除，未完成的文件和续传数据已保留。', 'revealPath': str(retained)}
    if expected_status is not None and (expected_status != 'complete' or
            identifier in read_json(state / 'gui/hidden-completed.json', [])):
        raise _ClearTargetChanged
    shared = parse_shared(engine.ec(state, 'show shared'), set())
    completed = next((t for t in shared if t['id'] == identifier), None)
    if not completed:
        if expected_status is not None:
            raise _ClearTargetChanged
        raise RuntimeError('未找到此任务，请刷新列表。')
    if delete_files:
        incoming = cli.config(state).get('eMule', 'IncomingDir')
        records = file_actions.records_for(incoming, [completed['path']])
        finish_cleanup(state, 'ed2k', identifier, records, completed)
    hide_completed(state, identifier)
    return {'message': '任务已删除，文件已移到废纸篓。' if delete_files else '已移除完成记录，文件仍保留在原目录。'}


def clear_tasks(state, selection):
    """Remove only the rows the user confirmed, always retaining their files."""
    id_lengths = {'youtube': 64, 'bt': 16, 'ed2k': 32}
    statuses = {'active', 'waiting', 'paused', 'verifying', 'complete', 'error', 'unavailable'}
    if not isinstance(selection, list):
        raise ValueError('无效的清除任务列表。')
    targets = {}
    for row in selection:
        if not isinstance(row, dict):
            raise ValueError('无效的清除任务列表。')
        backend, identifier, status = (row.get(key) for key in ('backend', 'id', 'status'))
        if (not all(isinstance(v, str) for v in (backend, identifier, status))
                or backend not in id_lengths or len(identifier) != id_lengths[backend]
                or not re.fullmatch('[a-fA-F0-9]+', identifier) or status not in statuses):
            raise ValueError('无效的清除任务列表。')
        key = (backend, identifier.lower())
        target = dict(backend=backend, id=key[1], status=status)
        if 'verificationBlocked' in row:
            if backend != 'youtube' or status != 'waiting' or type(row['verificationBlocked']) is not bool:
                raise ValueError('无效的清除任务列表。')
            target['verificationBlocked'] = row['verificationBlocked']
        if key in targets and targets[key] != target:
            raise ValueError('无效的清除任务列表。')
        targets[key] = target

    result = {'cleared': 0, 'skipped': 0, 'failed': 0, 'errors': []}
    videos = [row for row in targets.values() if row['backend'] == 'youtube']
    if videos:
        result = youtube_queue.clear_tasks(state, videos)
    http_by_gid = None
    for (backend, identifier), row in targets.items():
        if backend == 'youtube':
            continue
        try:
            if backend == 'bt' and http_by_gid is None:
                records = read_json(state / 'gui/http-downloads.json', {})
                http_by_gid = {r.get('gid'): r for r in records.values()}
            remove_task(state, row, expected_status=row['status'], http_by_gid=http_by_gid)
            result['cleared'] += 1
        except _ClearTargetChanged:
            result['skipped'] += 1
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
            result['failed'] += 1
            result['errors'].append(f'{backend} {identifier[-8:]} · {exc}')
    return result


def _resume_engine_task(state, target, http_records):
    backend, identifier = target['backend'], target['id']
    if cleanup_plan_path(state, backend, identifier).exists():
        return False
    if backend == 'ed2k':
        if target['status'] != 'paused':
            return False
        queue = parse_queue(engine.ec(state, 'show dl'), read_json(state / 'gui/tasks.json', {}))
        if not any(row['id'] == identifier and row['status'] == 'paused' for row in queue):
            return False
        engine.existing_output_dir(cli.config(state).get('eMule', 'IncomingDir'))
        if 'Operation was successful' not in engine.ec(state, 'resume ' + identifier):
            raise RuntimeError('客户端未确认恢复成功，请刷新后重试。')
        return True

    info = http_records.get(identifier)
    try:
        value = rpc(state, 'tellStatus', [identifier])
    except RPCError as exc:
        if exc.missing_gid(identifier):
            return False
        raise
    current = bt_task(value, info)
    if not current or current['status'] != target['status']:
        return False
    if current['status'] == 'paused':
        return control_bt(state, identifier, 'resume') == '已恢复'
    if not info or not current.get('retryAvailable'):
        return False
    response = add_http(state, engine.classify(info['source']), engine.existing_output_dir(info['directory']))
    return bool(response.get('acceptedDirectory'))


def resume_paused(state, selection):
    if not isinstance(selection, list) or not selection:
        raise ValueError('批量恢复任务列表无效。')
    targets = {}
    lengths = {'youtube': 64, 'bt': 16, 'ed2k': 32}
    for row in selection:
        if not isinstance(row, dict):
            raise ValueError('批量恢复任务列表无效。')
        backend, identifier, status = (row.get(k) for k in ('backend', 'id', 'status'))
        if (not isinstance(backend, str) or backend not in lengths or not isinstance(identifier, str)
                or len(identifier) != lengths[backend] or not re.fullmatch(r'[0-9a-fA-F]+', identifier)):
            raise ValueError('批量恢复任务列表包含无效任务 ID。')
        if status not in ('paused', 'error', 'unavailable'):
            raise ValueError('批量恢复任务只接受暂停或可重试任务。')
        key = backend, identifier.lower()
        if key in targets and targets[key]['status'] != status:
            raise ValueError('批量恢复任务列表无效。')
        targets[key] = dict(backend=backend, id=key[1], status=status)

    videos = {identifier: row['status'] for (backend, identifier), row in targets.items() if backend == 'youtube'}
    result = dict(queued=0, skipped=0, failed=0, errors=[])
    if videos:
        try:
            result = youtube_queue.enqueue_paused(state, list(videos), expected_statuses=videos)
        except OSError as exc:
            result.update(failed=len(videos), errors=[str(exc)])
        if len(videos) != len(targets):
            result.pop('relocation', None)

    http_records = None
    for (backend, identifier), target in targets.items():
        if backend == 'youtube':
            continue
        try:
            if backend == 'bt' and http_records is None:
                records = read_json(state / 'gui/http-downloads.json', {})
                http_records = {r.get('gid'): r for r in records.values()}
            admitted = _resume_engine_task(state, target, http_records)
            result['queued' if admitted else 'skipped'] += 1
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
            result['failed'] += 1
            result['errors'].append(f'{identifier[-8:]} · {exc}')
    return result


_X_PREVIEW_TTL = 24 * 60 * 60


def preview_x_post(state, request, source):
    manifest = x_media.preview(source)
    entries = manifest["entries"]
    if not entries:
        raise x_media.XMediaError("这条 X 帖子没有可下载的视频。", code="x_no_video")
    cache = state / "gui/x-previews"
    cache.mkdir(mode=0o700, parents=True, exist_ok=True)
    now = time.time()
    for previous in cache.glob("*.json"):
        try:
            if previous.stat().st_mtime < now - _X_PREVIEW_TTL:
                previous.unlink(missing_ok=True)
        except FileNotFoundError:
            continue
    token = secrets.token_hex(20)
    save_json(cache / (token + ".json"), manifest)
    author = manifest.get("author") or {}
    channel = manifest.get("channel") or author.get("name") or author.get("handle")
    rows = [{"id": e["id"], "title": e["title"], "source": e.get("source", source),
             "channel": e.get("channel") or channel,
             "duration": round(e["duration"]) if isinstance(e.get("duration"), (int, float)) else None}
            for e in entries]
    destination = Path(request.get("output") or Path.home() / "Downloads/P2P/x").expanduser().resolve()
    return {"preview": {"platform":"x", "kind":"post", "source":manifest["source"],
                        "title":manifest["title"], "channel":channel, "skipped":manifest.get("skipped", 0),
                        "entries":rows, "previewToken":token, "destination":str(destination)}}


def confirm_x_post(state, request):
    token = request.get("previewToken")
    if not isinstance(token, str) or not re.fullmatch(r"[0-9a-f]{40}", token):
        raise ValueError("请先解析 X 帖子并确认视频。")
    path = state / "gui/x-previews" / (token + ".json")
    try:
        if path.stat().st_mtime < time.time() - _X_PREVIEW_TTL:
            raise FileNotFoundError
        manifest = json.loads(path.read_text())
    except FileNotFoundError:
        raise ValueError("这份 X 帖子预览已过期，请重新解析。") from None
    canonical = x_media.normalize_url(request.get("source"))["source"]
    if canonical != manifest["source"]:
        raise ValueError("帖子链接已更改，请重新解析后下载。")
    chosen = request.get("entries")
    if not isinstance(chosen, list) or not chosen or not all(isinstance(e, dict) and isinstance(e.get("id"), str) for e in chosen):
        raise ValueError("请选择本次预览中的视频。")
    ids = [e["id"] for e in chosen]
    if len(ids) != len(set(ids)):
        raise ValueError("选择的 X 视频重复。")
    confirmed = x_media.confirm(manifest, ids)
    return youtube_queue.add_confirmed(state, confirmed["entries"], request.get("output"), platform="x")


def handle(state, request):
    action = request.get('action', 'snapshot')
    if action == 'snapshot':
        return snapshot(state)
    if action == 'revealTask':
        return reveal_task(state, request)
    if action == 'youtubeCheck':
        with youtube_session.extraction(state) as session_args:
            if not session_args:
                raise RuntimeError('YouTube 登录会话未启用，请先完成验证。')
            return youtube_download.check_session_media(request['source'], browser_args=session_args)
    if action in ('preview', 'previewWithSession'):
        source = engine.classify(request['source'])
        if source.get('platform') == 'x' and action == 'preview':
            return preview_x_post(state, request, source['source'])
        if source['protocol'] != 'youtube':
            raise ValueError('请粘贴 X 帖子、YouTube 视频或播放列表地址。')
        def resolve(session_args):
            return youtube_download.preview(request['source'], browser_args=session_args)
        if action == 'previewWithSession':
            # The native client already made the anonymous attempt.
            with youtube_session.extraction(state) as args:
                if not args:
                    raise RuntimeError('YouTube 要求验证，Mora 当前没有可用的登录会话。')
                preview = resolve(args)
        else:
            preview = youtube_session.anonymous_first(state, resolve)
        if not preview['entries']:
            raise ValueError('没有可下载的视频。')
        preview['destination'] = str(Path(request.get('output') or youtube_queue.DEFAULT_DIRECTORY).expanduser().resolve())
        return {'preview': preview}
    with cli.mutation_lock(state):
        if action == 'resumePaused':
            return resume_paused(state, request.get('tasks'))
        if action == 'relocateYouTube':
            return youtube_queue.relocate(state, request['id'], request['taskIDs'], request['output'],
                                          original_directory=request['originalDirectory'],
                                          partial_count=request['partialCount'])
        if action == 'clearTasks':
            return clear_tasks(state, request.get('tasks'))
        if action == 'youtubeEnable':
            return youtube_session.enable(state)
        if action == 'youtubeLogout':
            return youtube_session.disconnect(state)
        if action == 'youtubeSwitchAccount':
            return youtube_queue.switch_account(
                state,
                request['id'],
                request.get('_candidateCookies'),
                profile_id=request.get('profileID'),
                expected_generation=request.get('expectedGeneration'),
                expected_epoch=request.get('expectedEpoch'),
            )
        if action == 'youtubeRetryFailed':
            return youtube_queue.retry_failed(state, request['id'])
        if action == 'retryFrameArchive':
            if request.get('backend') == 'youtube':
                return youtube_queue.retry_frame_archive(state, request['id'])
            key = request.get('archiveKey')
            if isinstance(key, str) and key:
                return {'frameArchive': frame_archive.retry_task(state, key)}
            backend, identifier = request.get('backend'), request.get('id')
            rows = snapshot(state).get('tasks', [])
            task = next((row for row in rows if row.get('backend') == backend and row.get('id') == identifier), None)
            if not task:
                raise RuntimeError('未找到可重试的完成任务。')
            return {'frameArchive': frame_archive.archive_task_files(task, state, retry=True)}
        if action == 'confirmX':
            return confirm_x_post(state, request)
        if action == 'confirmYouTube':
            return youtube_queue.add_confirmed(
                state,
                request['entries'],
                request.get('output'),
                series_uuid=request.get('seriesUUID'),
                series_title=request.get('seriesTitle'),
                expected_episode_count=request.get('expectedEpisodeCount'),
            )
        if request.get('backend') == 'youtube' and action in ('pause', 'resume', 'retry', 'remove'):
            return youtube_queue.control(state, request)
        if action == 'configure':
            return configure_transfers(state, request)
        if action == 'stop':
            return stop_engine(state, request['backend'])
        if action == 'retry':
            identifier = request['id']
            if request.get('backend') != 'bt' or not re.fullmatch(r'[a-fA-F0-9]{16}', identifier):
                raise ValueError('无效的 BT 任务 ID。')
            record = next((r for r in read_json(state / 'gui/http-downloads.json', {}).values() if r.get('gid') == identifier), None)
            if not record:
                raise RuntimeError('未找到此任务，请刷新列表。')
            return add_http(state, engine.classify(record['source']), engine.existing_output_dir(record['directory']))
        if action == 'remove':
            return remove_task(state, request)
        if action == 'add':
            item = engine.classify(request['source'])
            destination = request.get('output') or None
            if item.get('platform') == 'x':
                raise ValueError('请先解析 X 帖子并确认下载。')
            if item['protocol'] == 'youtube':
                if item.get('kind') == 'playlist':
                    raise ValueError('请先解析播放列表并确认下载。')
                return youtube_queue.add(state, item, destination)
            if item['protocol'] == 'http':
                return add_http(state, item, destination)
            if item['backend'] == 'amule':
                engine.require('amuled')
                cli.initialize(state, destination)
                # When reusing a running client, do not bootstrap/restart it.
                try:
                    engine.ec(state, 'status')
                except RuntimeError:
                    cli.bootstrap(state)
                    engine.start_ed2k(state)
                queue = parse_queue(engine.ec(state, 'show dl'))
                completed = parse_shared(engine.ec(state, 'show shared'), {t['id'] for t in queue})
                if any(t['id'] == item['id'] for t in queue):
                    return {'message': '该链接已在下载列表中。'}
                if any(t['id'] == item['id'] for t in completed):
                    hide_completed(state, item['id'], hidden=False)
                    return {'message': '文件已存在，已恢复到完成列表。'}
                engine.ec(state, 'connect')
                incoming = engine.output_dir(cli.config(state).get('eMule', 'IncomingDir'))
                import shutil
                if item['id'] not in engine.ec(state, 'show dl').lower() and shutil.disk_usage(incoming).free < item['size'] + 256 * 1024 * 1024:
                    raise RuntimeError('下载目录空间不足。')
                engine.download(state, item, None)
                frame_archive.register_intent(state, {
                    'backend': 'ed2k', 'id': item['id'], 'source': item.get('source'),
                    'name': item.get('name'), 'directory': str(incoming), 'status': 'waiting',
                })
                frame_archive.ensure_monitor_started(state)
                metadata = read_json(state / 'gui/tasks.json', {})
                metadata[item['id']] = dict(name=item['name'], size=item['size'])
                save_json(state / 'gui/tasks.json', metadata)
                hide_completed(state, item['id'], hidden=False)
            else:
                directory = engine.output_dir(destination or str(Path.home() / 'Downloads/P2P/bittorrent'))
                start_bt(state)
                options = {'dir': str(directory)}
                if item['protocol'] == 'torrent':
                    encoded = base64.b64encode(Path(item['source']).read_bytes()).decode()
                    gid = rpc(state, 'addTorrent', [encoded, [], options])
                else:
                    gid = rpc(state, 'addUri', [[item['source']], options])
                rpc(state, 'saveSession')
                frame_archive.register_intent(state, {
                    'backend': 'bt', 'id': gid, 'source': item.get('source'),
                    'name': item.get('name'), 'directory': str(directory), 'status': 'waiting',
                })
                frame_archive.ensure_monitor_started(state)
            return {'message': '已加入下载队列', 'acceptedDirectory': str(incoming if item['backend'] == 'amule' else directory)}
        if action in ('pause', 'resume'):
            identifier = request['id']
            if request['backend'] == 'ed2k':
                if not re.fullmatch(r'[a-fA-F0-9]{32}', identifier):
                    raise ValueError('无效的文件哈希。')
                if action == 'resume':
                    engine.existing_output_dir(cli.config(state).get('eMule', 'IncomingDir'))
                response = engine.ec(state, action + ' ' + identifier)
                if 'Operation was successful' not in response:
                    raise RuntimeError('客户端未确认操作成功，请刷新后重试。')
            elif request['backend'] == 'bt':
                if not re.fullmatch(r'[a-fA-F0-9]{16}', identifier):
                    raise ValueError('无效的 BT 任务 ID。')
                return {'message': control_bt(state, identifier, action)}
            else:
                raise ValueError('未知下载引擎。')
            return {'message': '已暂停' if action == 'pause' else '已恢复'}
        if action == 'start':
            if request['backend'] == 'ed2k':
                cli.initialize(state)
                try:
                    engine.ec(state, 'status')
                except RuntimeError:
                    cli.bootstrap(state)
                    engine.start_ed2k(state)
                engine.ec(state, 'connect')
            elif request['backend'] == 'bt':
                start_bt(state)
            else:
                raise ValueError('未知下载引擎。')
            return {'message': '引擎已启动'}
        raise ValueError('未知操作。')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--state-dir', type=Path, default=engine.DEFAULT_STATE)
    args = parser.parse_args()
    try:
        request = json.load(sys.stdin)
        state = args.state_dir.expanduser().resolve()
        if os.environ.get('MORA_INTEGRATION')=='v2':
            from frame.v2.legacy import validate_destination
            validate_destination(state, request)
        cookies = request.pop('_youtubeCookies', None)
        # Check the selected job before attaching a possibly stale WebKit
        # session. A missing destination is actionable even when the session
        # has expired or contains no cookies.
        if request.get('backend') == 'youtube' or request.get('action') in ('youtubeRetryFailed',):
            youtube_queue.preflight_control(state, request)
        with contextlib.redirect_stdout(io.StringIO()), contextlib.ExitStack() as grants:
            if request.get('action') == 'youtubeSwitchAccount':
                request['_candidateCookies'] = cookies
            elif cookies and request.get('action') != 'confirmX' and request.get('platform') != 'x':
                strict = request.get('action') in ('youtubeCheck', 'previewWithSession')
                # Bind the supplied WebKit selection to the same account
                # version as the grant header, even when another client switches.
                with cli.mutation_lock(state):
                    selection = youtube_session.status(state)
                    version = (selection.get('epoch') or 'legacy') + '/' + str(selection['generation'])
                    if request.get('_youtubeSessionVersion', version) == version:
                        attach = youtube_session.attach if strict else youtube_session.optional_grant
                        grants.enter_context(attach(state, cookies))
            response = handle(state, request)
        print(json.dumps(response, ensure_ascii=False))
    except Exception as exc:
        response = {'error': str(exc)}
        missing_directory = isinstance(exc, engine.OriginalDirectoryMissing)
        stale_confirmation = isinstance(exc, youtube_queue.RelocationChanged)
        if (stale_confirmation or
                (missing_directory and (request.get('backend') == 'youtube' or request.get('action') == 'youtubeRetryFailed')
                 and request.get('action') in ('resume', 'retry', 'revealTask', 'youtubeRetryFailed'))):
            try:
                plan = youtube_queue.preview_relocation(state, request['id'])
                if plan and plan['taskIDs']:
                    response['relocation'] = plan
            except (ValueError, OSError, RuntimeError):
                pass  # Keep the original path error if the queue changed.
        if isinstance(exc, (youtube_download.YouTubeError, x_media.XMediaError)):
            response['diagnostic'] = exc.diagnostic
        print(json.dumps(response, ensure_ascii=False))
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
