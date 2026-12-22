#!/usr/bin/env python3
"""P2P protocol routing and isolated aMule/aria2 execution (Python stdlib)."""
import configparser
from functools import lru_cache
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time
import http_download
import x_media
import youtube_download
from urllib.parse import parse_qs, unquote, urlsplit

DEFAULT_STATE = Path.home() / '.local/share/p2p-downloader'


MAX_CONCURRENT_VALUES = (1, 2, 4, 8)
HTTP_CONNECTION_VALUES = (1, 2, 4, 8, 16)


def _bdecode(data, index=0, depth=0):
    if depth > 64:
        raise ValueError('torrent metadata is nested too deeply')
    token = data[index:index + 1]
    if token == b'i':
        end = data.index(b'e', index + 1)
        return int(data[index + 1:end]), end + 1
    if token == b'l':
        values, index = [], index + 1
        while data[index:index + 1] != b'e':
            value, index = _bdecode(data, index, depth+1)
            values.append(value)
        return values, index + 1
    if token == b'd':
        values, index = {}, index + 1
        while data[index:index + 1] != b'e':
            key, index = _bdecode(data, index, depth+1)
            value, index = _bdecode(data, index, depth+1)
            if not isinstance(key, bytes) or key in values:
                raise ValueError("invalid or duplicate torrent key")
            values[key] = value
        return values, index + 1
    if token.isdigit():
        colon = data.index(b':', index)
        length = int(data[index:colon])
        start = colon + 1
        if length < 0 or start + length > len(data):
            raise ValueError("truncated torrent byte string")
        return data[start:start + length], start + length
    raise ValueError('invalid torrent metadata')


def _torrent_info(source):
    with Path(source).open('rb') as stream:
        data = stream.read(32*1024*1024 + 1)
    if len(data)>32*1024*1024:
        raise ValueError("torrent metadata exceeds size limit")
    root, end = _bdecode(data)
    if end != len(data):
        raise ValueError("unexpected trailing torrent data")
    info = root.get(b'info') if isinstance(root, dict) else None
    if not isinstance(info, dict):
        raise ValueError('torrent metadata lacks info dictionary')
    return root, info


def torrent_expected_files(source, directory, *, infohash=None):
    """Return explicit torrent paths and lengths without scanning a directory."""
    root, info = _torrent_info(source)
    if infohash:
        digest = hashlib.sha1(bencode_dict(info)).hexdigest()
        if digest.lower() != str(infohash).lower():
            raise ValueError('torrent metadata infohash does not match this magnet')
    raw_name = info.get(b'name.utf-8') or info.get(b'name')
    if not isinstance(raw_name,bytes):
        raise ValueError('torrent metadata lacks a file name')
    name = raw_name.decode('utf-8', 'strict')
    files = info.get(b'files')
    if isinstance(files, list):
        entries = []
        for item in files:
            if not isinstance(item, dict) or not isinstance(item.get(b'path'), list):
                raise ValueError('torrent metadata contains an invalid file path')
            parts = [part.decode('utf-8', 'strict') if isinstance(part, bytes) else str(part)
                     for part in item[b'path']]
            entries.append((Path(name, *parts), int(item.get(b'length', -1))))
    else:
        entries = [(Path(name), int(info.get(b'length', -1)))]
    result = []
    root_path = Path(directory).resolve()
    for relative, length in entries:
        if length < 0 or relative.is_absolute() or '..' in relative.parts:
            raise ValueError('torrent metadata contains an unsafe or unknown file')
        path = root_path / relative
        if any(part.is_symlink() for part in (path, *path.parents) if part != root_path and part.is_relative_to(root_path)):
            raise ValueError('torrent file crosses a symbolic link')
        if not path.is_relative_to(root_path):
            raise ValueError('torrent metadata path escapes destination')
        result.append({'path': str(path), 'bytes': length})
    return result


def bencode_dict(value):
    """Canonical bencode for the info dictionary used to validate a magnet."""
    if isinstance(value, int):
        return f'i{value}e'.encode()
    if isinstance(value, bytes):
        return str(len(value)).encode() + b':' + value
    if isinstance(value, list):
        return b'l' + b''.join(bencode_dict(item) for item in value) + b'e'
    if isinstance(value, dict):
        return b'd' + b''.join(bencode_dict(key) + bencode_dict(value[key]) for key in sorted(value)) + b'e'
    raise TypeError('unsupported bencode value')


def transfer_settings(state):
    """Read the settings used by aria2 and by every YouTube dispatcher."""
    try:
        saved = json.loads((state / 'gui/transfer-settings.json').read_text())
    except (FileNotFoundError, ValueError):
        saved = {}
    if not isinstance(saved, dict):
        saved = {}
    def setting(name, default, choices):
        value = saved.get(name)
        return value if type(value) is int and value in choices else default
    return dict(max_concurrent=setting('max_concurrent', 2, MAX_CONCURRENT_VALUES),
                http_connections=setting('http_connections', 4, HTTP_CONNECTION_VALUES))


def emit(value):
    print(json.dumps(value, ensure_ascii=False, indent=2), flush=True)


def classify(source):
    source = source.strip()
    if not source or any(ord(c) < 32 or ord(c) == 127 for c in source):
        raise ValueError('Input is empty or contains control characters.')
    if source.lower().startswith('ed2k://'):
        match = re.fullmatch(r'ed2k://\|file\|([^|]+)\|([0-9]+)\|([0-9a-fA-F]{32})\|([^\r\n]*)', source, re.I)
        if not match or not re.fullmatch(r'(?:[^|\r\n]+\|)*/(?:\|sources,[^|\r\n]+\|/)?', match[4]):
            raise ValueError('Expected an ed2k file link with filename, size, 32-hex hash and trailing |/.')
        name = unquote(match[1], errors='strict')
        if name in ('.', '..') or any(c in name for c in '/\\\x00\r\n') or any(ord(c) < 32 for c in name):
            raise ValueError('Unsafe filename in ed2k link.')
        size = int(match[2])
        if size <= 0:
            raise ValueError('File size must be positive.')
        return dict(protocol='ed2k', backend='amule', name=name, size=size,
                    id=match[3].lower(), source='ed2k://' + source[7:])
    if source.lower().startswith('magnet:?'):
        query = parse_qs(urlsplit(source).query)
        hashes = [v[9:] for v in query.get('xt', []) if v.lower().startswith('urn:btih:')]
        if not hashes or not re.fullmatch(r'(?:[a-fA-F0-9]{40}|[a-zA-Z2-7]{32})', hashes[0]):
            raise ValueError('This backend needs a BitTorrent v1 btih magnet; v2-only btmh and other magnet namespaces need another backend.')
        import base64
        digest = hashes[0].lower() if len(hashes[0]) == 40 else base64.b32decode(hashes[0].upper()).hex()
        return dict(protocol='magnet', backend='aria2', id=digest, source=source,
                    name=query.get('dn', [''])[0])
    if source.lower().startswith(('http://', 'https://')):
        source = http_download.normalize_url(source)
        host = urlsplit(source).hostname.rstrip('.')
        if host in x_media.X_HOSTS:
            post = x_media.normalize_url(source)
            return dict(protocol='x', platform='x', backend='youtube', kind='post',
                        source=post['source'], post_id=post['post_id'], media_index=post['media_index'],
                        name=f"X 帖子 {post['post_id']}", id=hashlib.sha256(post['source'].encode()).hexdigest())
        if host in youtube_download.YOUTUBE_HOSTS or host in youtube_download.SHORT_HOSTS:
            return youtube_download.classify_source(source)
        return dict(protocol='http', backend='aria2', source=source,
                    name=unquote(urlsplit(source).path.rsplit('/', 1)[-1]),
                    id=hashlib.sha256(source.encode()).hexdigest())
    if '://' in source:
        raise ValueError('Unsupported URL. Use HTTP/HTTPS, ed2k, magnet or a local torrent.')
    path = Path(source).expanduser().resolve()
    if path.suffix.lower() != '.torrent' or not path.is_file():
        raise ValueError('Expected an ed2k file link, btih magnet or existing local .torrent file.')
    return dict(protocol='torrent', backend='aria2', source=str(path), name=path.name,
                id=hashlib.sha256(path.read_bytes()).hexdigest())


def binary(name):
    if name == 'yt-dlp':
        return youtube_download.find_executable()
    private = DEFAULT_STATE / 'runtime/aMule.app/Contents/MacOS'
    for folder in (os.environ.get('P2P_AMULE_BIN'), str(private),
                   '/Applications/aMule.app/Contents/MacOS'):
        if folder and name in ('amuled', 'amulecmd'):
            candidate = Path(folder) / name
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
    return shutil.which(name)


def require(name):
    result = binary(name)
    if not result:
        raise RuntimeError(f'Missing {name}; run p2p install-backend amule or p2p install-backend aria2.')
    return result


def volume_offline(path):
    """Identify an absent /Volumes mount, including leftover ordinary folders."""
    parts = Path(path).parts
    return parts[:2] == ('/', 'Volumes') and (
        len(parts) < 3 or not os.path.ismount(Path('/Volumes') / parts[2]))


class OriginalDirectoryMissing(RuntimeError):
    """An existing download cannot access its originally selected directory."""


@lru_cache(maxsize=32)
def _volume_uuid(mount, device):
    # The mount and device together key this process-local cache. diskutil
    # returns the filesystem UUID, which survives a macOS device renumbering.
    try:
        result = subprocess.run(['/usr/sbin/diskutil', 'info', '-plist', str(mount)],
                                capture_output=True, timeout=4, check=False)
        if result.returncode == 0:
            return plistlib.loads(result.stdout).get('VolumeUUID') or None
    except (OSError, subprocess.TimeoutExpired, plistlib.InvalidFileException, ValueError):
        pass
    return None


def download_volume_uuid(path):
    parts = Path(path).parts
    if sys.platform != 'darwin' or parts[:2] != ('/', 'Volumes') or len(parts) < 3:
        return None
    mount = Path(*parts[:3])
    try:
        if os.path.ismount(mount):
            return _volume_uuid(mount, mount.stat().st_dev)
    except OSError:
        pass
    return None


def matches_download_identity(path, expected, actual, volume_uuid=None, *, allow_legacy_remount=False):
    if not expected or not actual or list(expected[1:]) != list(actual[1:]):
        return False
    if volume_uuid:
        return download_volume_uuid(path) == volume_uuid
    if expected[0] == actual[0]:
        return True
    return allow_legacy_remount and bool(download_volume_uuid(path))


def existing_output_dir(value):
    """Check a saved destination without recreating it."""
    directory = Path(value or '')
    if not directory.is_absolute():
        raise RuntimeError('任务没有记录有效的原下载目录。')
    if volume_offline(directory):
        raise OriginalDirectoryMissing(f'原下载目录不存在或未挂载：{directory}')
    if not directory.is_dir():
        raise OriginalDirectoryMissing(f'原下载目录不存在：{directory}')
    return directory


def output_dir(value):
    target = Path(value).expanduser().absolute()
    if any(c in str(target) for c in '\r\n\x00'):
        raise ValueError('Invalid output directory.')
    # Do not create a phantom /Volumes/<disk> directory on the system disk.
    if volume_offline(target):
        raise RuntimeError('Requested external volume is not mounted; no local fallback was made.')
    target.mkdir(parents=True, exist_ok=True)
    return target.resolve()


def private_write(path, content):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as out:
        out.write(content)


def setup_ed2k(state, destination, port):
    profile = state / 'amule'
    config = profile / 'config'
    if (config / 'amule.conf').exists() or (config / 'remote.conf').exists():
        raise RuntimeError('Profile already exists. Keep its settings; inspect it before making targeted changes.')
    target = output_dir(destination)
    if target in (Path.home(), Path('/')):
        raise ValueError('Use a dedicated P2P download directory, not the home or filesystem root.')
    config.mkdir(parents=True, mode=0o700, exist_ok=True)
    config.chmod(0o700)
    temp = output_dir(str(target / '.incomplete'))
    password_hash = hashlib.md5(secrets.token_bytes(32)).hexdigest()
    private_write(config / 'amule.conf', f'''[eMule]
Nick=P2PDownloader
IncomingDir={target}
TempDir={temp}
Port=4662
UDPPort=4672
MaxUpload=100
MaxDownload=0
Autoconnect=0
ConnectToKad=1
ConnectToED2K=1
UPnPEnabled=0
AddServerListFromServer=0
AddServerListFromClient=0
[ExternalConnect]
AcceptExternalConnections=1
ECAddress=127.0.0.1
ECPort={port}
ECPassword={password_hash}
UPnPECEnabled=0
[WebServer]
Enabled=0
''')
    private_write(config / 'remote.conf', f'[EC]\nHost=127.0.0.1\nPort={port}\nPassword={password_hash}\n')
    emit(dict(status='configured_not_started', profile=str(profile), incoming=str(target), ec_port=port))


def ec(state, command, timeout=30):
    profile = state / 'amule'
    if not (profile / 'config/remote.conf').is_file():
        raise RuntimeError('Run p2p init first.')
    # aMule 3.1 portable mode uses <cwd>/config/remote.conf. An absolute -f
    # is unsafe: this release concatenates the config directory and filename.
    result = subprocess.run([require('amulecmd'), '-l', 'en', '-c', command],
                            cwd=profile, capture_output=True, text=True, timeout=timeout)
    output = result.stdout + result.stderr
    if result.returncode or re.search(r'connection failed|failed to connect|authentication failed|invalid link|cannot connect|not connected to amule|FATAL ERROR|password.*incorrect|wrong password', output, re.I):
        raise RuntimeError(output.strip() or f'amulecmd exit {result.returncode}')
    return output


def start_ed2k(state):
    profile = state / 'amule'
    config = profile / 'config/amule.conf'
    if not config.is_file():
        raise RuntimeError('Run p2p init first.')
    try:
        status = ec(state, 'status')
        emit(dict(status='already_running', output=status))
        return
    except RuntimeError:
        pass
    conf = configparser.ConfigParser(interpolation=None)
    conf.read(config)
    port = conf.getint('ExternalConnect', 'ECPort')
    with socket.socket() as sock:
        try:
            sock.bind(('127.0.0.1', port))
        except OSError:
            raise RuntimeError(f'EC port {port} is occupied but authentication failed. Do not start another daemon.')
    output_dir(conf.get('eMule', 'IncomingDir'))
    output_dir(conf.get('eMule', 'TempDir'))
    pidfile = config.parent / 'amuled.pid'
    if pidfile.exists():
        try:
            os.kill(int(pidfile.read_text().strip()), 0)
        except (ValueError, ProcessLookupError):
            pass
        else:
            raise RuntimeError('The recorded daemon is still starting or unresponsive. Inspect its PID/log before restarting.')
    # Let Python detach the process. aMule's own fork-based --full-daemon can
    # exit during macOS initialization without ever opening the EC socket.
    startup_log = config.parent / 'startup.log'
    with startup_log.open('ab') as log:
        process = subprocess.Popen([require('amuled'), '--config-dir', str(config.parent), '--log-stdout'],
                                   cwd=profile, stdin=subprocess.DEVNULL, stdout=log,
                                   stderr=subprocess.STDOUT, start_new_session=True)
    pidfile.write_text(str(process.pid) + '\n')
    pidfile.chmod(0o600)
    last_error = ''
    # macOS full-hostname lookup can take about a minute on first launch.
    for _ in range(75):
        time.sleep(1)
        if process.poll() is not None:
            pidfile.unlink(missing_ok=True)
            raise RuntimeError(f'aMuled exited with code {process.returncode}. See {startup_log}')
        try:
            emit(dict(status='running', output=ec(state, 'status')))
            return
        except RuntimeError as exc:
            last_error = str(exc)
    raise RuntimeError(f'Daemon not ready; inspect {startup_log}. Recorded PID: {process.pid}. {last_error}')


def download(state, item, destination):
    if item['backend'] == 'amule':
        if destination:
            raise ValueError('ed2k uses the IncomingDir chosen by p2p init. Do not change it per download.')
        # Read back the queue: an exit code alone does not prove acceptance.
        before = ec(state, 'show dl')
        if item['id'] in before.lower():
            emit(dict(status='already_queued', id=item['id'], output=before))
            return
        result = ec(state, 'add ' + item['source'])
        after = ec(state, 'show dl')
        emit(dict(status='queued' if item['id'] in after.lower() else 'submission_unconfirmed',
                  id=item['id'], response=result, queue=after))
        if item['id'] not in after.lower():
            raise RuntimeError('Submission was not confirmed. Inspect p2p list / p2p shared before retrying.')
        return
    if item['protocol'] in ('http', 'youtube', 'x'):
        # CLI and GUI use the same background task and destination ownership.
        import gui_bridge
        if item['protocol'] == 'x':
            preview = gui_bridge.handle(state, {'action': 'preview', 'source': item['source'],
                                                'output': destination or ''})['preview']
            emit(gui_bridge.handle(state, {'action': 'confirmX', 'source': preview['source'],
                                           'previewToken': preview['previewToken'], 'entries': preview['entries'],
                                           'output': preview['destination']}))
            return
        if item.get('kind') == 'playlist':
            resolved = gui_bridge.handle(state, {'action': 'preview', 'source': item['source'], 'output': destination or ''})['preview']
            emit(gui_bridge.handle(state, {'action': 'confirmYouTube', 'entries': resolved['entries'], 'output': resolved['destination']}))
            return
        emit(gui_bridge.handle(state, {'action': 'add', 'source': item['source'], 'output': destination or ''}))
        return
    target = output_dir(destination or str(Path.home() / 'Downloads/P2P/bittorrent'))
    work = state / 'aria2' / item['id']
    work.mkdir(parents=True, exist_ok=True)
    expected_files = None
    archive_reason = None
    if item['protocol'] == 'torrent':
        try:
            expected_files = torrent_expected_files(item['source'], target)
        except (OSError, ValueError):
            archive_reason = 'torrent_metadata_unavailable'
    with (work / 'lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('This source already has a running download.')
        log_path = work / 'aria2.log'
        args = [require('aria2c'), '--no-conf=true', '--check-integrity=true',
                '--allow-overwrite=false', '--auto-file-renaming=false', '--seed-time=0',
                '--max-overall-upload-limit=100K', '--file-allocation=none', '--summary-interval=10',
                '--enable-rpc=false', '--bt-save-metadata=true', '--dir=' + str(target),
                '--log=' + str(log_path), '--log-level=notice']
        args += ['--torrent-file=' + item['source']] if item['protocol'] == 'torrent' else [item['source']]
        emit(dict(status='starting', backend='aria2', output_dir=str(target), log=str(work / 'aria2.log')))
        result = subprocess.run(args)
        if result.returncode == 0 and item['protocol'] == 'magnet':
            # This is often the first run: aria2 saves metadata during transfer.
            metadata = target / (item['id'] + '.torrent')
            if metadata.is_file() and not metadata.is_symlink():
                try:
                    expected_files = torrent_expected_files(metadata, target, infohash=item['id'])
                except (OSError, ValueError):
                    pass
            if expected_files is None:
                archive_reason = 'magnet_metadata_unavailable'
        completed_files = []
        if result.returncode == 0 and expected_files:
            completed_files = [item for item in expected_files
                               if Path(item['path']).is_file() and not Path(item['path']).is_symlink()
                               and Path(item['path']).stat().st_size == item['bytes']]
            if len(completed_files) != len(expected_files):
                completed_files = []
                archive_reason = 'torrent_file_size_unverified'
        elif result.returncode == 0 and not expected_files:
            archive_reason = archive_reason or 'torrent_file_list_unavailable'
        emit(dict(status='client_finished_verify_files' if result.returncode == 0 else 'incomplete_or_failed',
                  exit_code=result.returncode, output_dir=str(target), log=str(log_path),
                  completed_files=completed_files, archive_reason=archive_reason))
        if result.returncode:
            raise SystemExit(result.returncode)
        return {'status': 'complete', 'completed_files': completed_files, 'output_dir': str(target),
                'archive_reason': archive_reason}
