"""Hand a scoped session from Mora's own WebKit store to its approved downloads."""
from contextlib import contextmanager, ExitStack
import fcntl
import hashlib
import os
from pathlib import Path
import re
import stat
import tempfile
import time
import json
import uuid

import youtube_download

SESSION_FD_ENV = "MORA_YOUTUBE_SESSION_FD"
MAX_COOKIE_TEXT = 2 * 1024 * 1024


def _root(state):
    base = Path(state)
    if not base.is_absolute() or base in (Path('/'), Path.home()):
        raise ValueError('YouTube 会话必须使用独立的绝对 state 目录。')
    root = base / 'runtime/youtube-session'
    if any(p.is_symlink() for p in (base, root.parent, root)):
        raise RuntimeError('YouTube 会话目录不可用，拒绝使用符号链接。')
    return root


def _marker(state):
    path = _root(state) / 'webkit-enabled'
    if path.is_symlink():
        raise RuntimeError('YouTube 会话开关不可用，拒绝使用符号链接。')
    return path


def status(state):
    path = _marker(state)
    if not path.is_file():
        return {'enabled': False, 'profileID': None, 'generation': 0, 'epoch': None}
    try:
        value = json.loads(path.read_text())
    except (OSError, ValueError, json.JSONDecodeError):
        value = {}
    if not isinstance(value, dict):
        value = {}
    return {'enabled': True, 'profileID': value.get('profileID'),
            'epoch': value.get('epoch'), 'generation': value.get('generation', 0)}



def _write_marker(state, profile_id=None, generation=None):
    path = _marker(state)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    current = status(state)
    value = {
        'enabled': True,
        # A normal enable keeps the default WebKit profile unnamed. Account
        # switching supplies a UUID explicitly.
        'profileID': profile_id if profile_id is not None else current.get('profileID'),
        'generation': int(generation if generation is not None else current.get('generation', 0) + 1),
        'epoch': current.get('epoch') or str(uuid.uuid4()),
    }
    fd, name = tempfile.mkstemp(prefix='.webkit-', suffix='.tmp', dir=path.parent)
    temporary = Path(name)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(value, stream, separators=(',', ':'))
            stream.flush()
            os.fsync(stream.fileno())
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)
    return value


def enable(state):
    current = status(state)
    if not current['enabled']:
        current = _write_marker(state)
    return {**current, 'message': '已启用 Mora 内的 YouTube 会话。'}


def has_authenticated_cookies(cookies):
    """Reject a WebKit visitor-only cookie set for account switching."""
    if not isinstance(cookies, list):
        return False
    account_names = {
        'SID', 'HSID', 'SSID', 'APISID', 'SAPISID',
        '__Secure-1PSID', '__Secure-3PSID', '__Secure-1PAPISID',
        '__Secure-3PAPISID', 'LOGIN_INFO',
    }
    return any(isinstance(item, dict) and item.get('name') in account_names
               and item.get('value') and isinstance(item.get('domain'), str)
               and re.fullmatch(r'\.?([A-Za-z0-9-]+\.)*youtube\.com', item['domain'])
               and type(item.get('expires', 0)) is int
               and (not item.get('expires') or item['expires'] > time.time()) for item in cookies)


def commit_candidate(state, profile_id=None):
    """Atomically make a verified candidate the active account generation."""
    return _write_marker(state, profile_id=profile_id)


def disconnect(state):
    _marker(state).unlink(missing_ok=True)
    return {'enabled': False, 'message': '已停用 YouTube 登录会话。'}


def _header(state):
    identity = hashlib.sha256(os.fsencode(_root(state).resolve())).hexdigest()
    value = status(state)
    if not value.get('epoch') and not value.get('generation') and value.get('profileID') is None:
        return f'# Netscape HTTP Cookie File\n# Mora session {identity}\n'.encode()
    epoch = value.get('epoch') or 'legacy'
    return (f'# Netscape HTTP Cookie File\n# Mora session {identity}\n'
            f'# Mora epoch {epoch}\n# Mora profile {value.get("profileID") or "legacy"}\n'
            f'# Mora generation {value.get("generation", 0)}\n').encode()


def _cookie_data(state, cookies):
    if not isinstance(cookies, list) or not cookies or len(cookies) > 10000:
        raise ValueError('Mora 内没有可用的 YouTube 会话，请打开验证页。')
    data = bytearray(_header(state))
    for item in cookies:
        if not isinstance(item, dict):
            raise ValueError('YouTube 登录会话格式无效。')
        domain, path, name, value = [item.get(key) for key in ('domain', 'path', 'name', 'value')]
        if not all(isinstance(field, str) and not re.search(r'[\x00-\x1f\x7f]', field)
                   for field in (domain, path, name, value)):
            raise ValueError('YouTube 登录会话格式无效。')
        if not re.fullmatch(r'\.?([a-zA-Z0-9-]+\.)*youtube\.com', domain) or not name or not path.startswith('/'):
            raise ValueError('YouTube 登录会话包含无效的网站或字段。')
        expires = item.get('expires', 0)
        if type(expires) is not int or expires < 0:
            raise ValueError('YouTube 登录会话格式无效。')
        fields = (('#HttpOnly_' if item.get('httpOnly') is True else '') + domain,
                  'TRUE' if domain.startswith('.') else 'FALSE', path,
                  'TRUE' if item.get('secure') is True else 'FALSE', str(expires), name, value)
        data.extend(('\t'.join(fields) + '\n').encode())
        if len(data) > MAX_COOKIE_TEXT:
            raise ValueError('YouTube 登录会话数据过大。')
    return data


def inherited_fds(state):
    raw = os.environ.get(SESSION_FD_ENV, '')
    if not raw.isdigit() or not status(state)['enabled']:
        return ()
    fd = int(raw)
    try:
        st = os.fstat(fd)
        if (fd <= 2 or not stat.S_ISREG(st.st_mode) or st.st_nlink or st.st_uid != os.getuid()
                or st.st_mode & 0o077 or not 0 < st.st_size <= MAX_COOKIE_TEXT
                or fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE != os.O_RDONLY
                or not os.pread(fd, len(_header(state)), 0).startswith(_header(state))):
            return ()
    except (OSError, OverflowError):
        return ()
    return (fd,)


@contextmanager
def attach(state, cookies):
    if cookies is None or not status(state)['enabled']:
        yield None
        return
    with candidate_attach(state, cookies) as fd:
        yield fd


@contextmanager
def candidate_attach(state, cookies):
    """Create a one-shot grant for an account switch validation.

    This deliberately does not require the current account marker. The
    candidate must prove it can access the requested video before it replaces
    the marker used by future workers.
    """
    if cookies is None:
        yield None
        return
    data = _cookie_data(state, cookies)
    _root(state).mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, name = tempfile.mkstemp(dir=_root(state))
    with os.fdopen(fd, 'wb') as out:
        try:
            reader = os.open(name, os.O_RDONLY)
        finally:
            os.unlink(name)
        # No pathname refers to this file when the first secret is written.
        with os.fdopen(reader, 'rb') as grant:
            out.write(data)
            out.flush()
            previous = os.environ.get(SESSION_FD_ENV)
            os.environ[SESSION_FD_ENV] = str(grant.fileno())
            try:
                yield grant.fileno()
            finally:
                if previous is None:
                    os.environ.pop(SESSION_FD_ENV, None)
                else:
                    os.environ[SESSION_FD_ENV] = previous


@contextmanager
def _extraction_from_fd(state, fd):
    if fd is None:
        yield []
        return
    header = _header(state)
    data = os.pread(fd, MAX_COOKIE_TEXT, 0)
    if not data.startswith(header):
        raise RuntimeError('YouTube 登录状态已变化，请重新验证。')
    rows = []
    now = time.time()
    for line in data[len(header):].splitlines(keepends=True):
        fields = line.split(b'\t', 6)
        if len(fields) == 7 and fields[4].isdigit():
            expires = int(fields[4])
            if not expires or expires > now:
                rows.append(line)
    if not rows:
        raise RuntimeError('Mora 已保存的 YouTube 会话已过期，请重新验证。')
    with tempfile.TemporaryFile(dir=_root(state)) as jar:
        jar.write(header)
        jar.writelines(rows)
        jar.seek(0)
        yield ['--cookies', f'/dev/fd/{jar.fileno()}']


@contextmanager
def candidate_extraction(state, cookies):
    """Yield extractor arguments for a candidate account without activation."""
    with candidate_attach(state, cookies) as fd:
        with _extraction_from_fd(state, fd) as args:
            yield args


@contextmanager
def extraction(state):
    if not status(state)['enabled']:
        yield []
        return
    grants = inherited_fds(state)
    if not grants:
        raise RuntimeError('请在 Mora 的内置验证页确认 YouTube 会话，再重试下载。')
    with _extraction_from_fd(state, grants[0]) as args:
        yield args


@contextmanager
def optional_grant(state, cookies):
    """A missing or unusable fallback grant must not prevent anonymous work."""
    with ExitStack() as stack:
        try:
            stack.enter_context(attach(state, cookies))
        except (OSError, ValueError, RuntimeError):
            pass
        yield


def anonymous_first(state, attempt, *, cancelled=None):
    """Use the saved session at most once, and only after an explicit challenge."""
    try:
        return attempt([])
    except youtube_download.YouTubeError as challenge:
        if not challenge.requires_authenticated_session or (cancelled and cancelled()) or not inherited_fds(state):
            raise
        with ExitStack() as stack:
            try:
                args = stack.enter_context(extraction(state))
            except (OSError, RuntimeError, ValueError):
                # Preserve the classified challenge for the verification UI.
                raise challenge from None
            if not args or (cancelled and cancelled()):
                raise challenge
            return attempt(args)
