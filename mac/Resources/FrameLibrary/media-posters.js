'use strict';

const mediaPosterCache = new Map();
const mediaPosterTargets = new Map();
const visibleMediaPosters = new Set();
let loadingMediaPosters = false;
let localPosterRevision = '';

const videoPosterFormats = new Set([
    'mp4', 'm4v', 'mkv', 'mov', 'webm', 'avi', 'mpg', 'mpeg', 'ts', 'm2ts', 'wmv',
    'rm', 'rmvb', 'flv', 'vob', 'mts', '3gp', 'asf',
]);
const audioPosterFormats = new Set(['mp3', 'm4a', 'aac', 'wav', 'flac', 'ogg', 'opus', 'wma', 'ape', 'aiff']);
const imagePosterFormats = new Set(['jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'tif', 'tiff', 'bmp', 'avif']);

function mediaFileExtension(asset) {
    const file = asset.file || {};
    const savedFile = asset.metadata?.file || {};
    const name = asset.relative_path?.split('/').pop() || file.name || savedFile.name;
    const suffix = typeof name === 'string' ? name.match(/\.([a-z0-9]{1,10})$/i)?.[1] : '';
    for (const value of [file.extension, savedFile.extension, suffix]) {
        if (typeof value !== 'string') continue;
        const extension = value.trim().replace(/^\./, '').toLowerCase();
        if (/^[a-z0-9]{1,10}$/.test(extension)) return extension;
    }
    return '';
}

function isMediaImage(asset) {
    const file = {...asset?.metadata?.file, ...asset?.file};
    return file.kind === 'image' || imagePosterFormats.has(mediaFileExtension(asset)) ||
        (typeof file.mime_type === 'string' && file.mime_type.toLowerCase().startsWith('image/'));
}

function mediaPlaybackKind(asset) {
    const metadata = asset?.metadata || {};
    const file = {...metadata.file, ...asset?.file};
    const declaredKind = file.kind;
    const extension = declaredKind === 'folder' ? '' : mediaFileExtension(asset);
    const mime = typeof file.mime_type === 'string' ? file.mime_type.toLowerCase() : '';
    const reportedStreams = asset?.technical?.streams || metadata.technical?.streams;
    const streams = Array.isArray(reportedStreams) ? reportedStreams : [];
    if (declaredKind === 'image' || imagePosterFormats.has(extension) || mime.startsWith('image/')) return 'image';
    if (declaredKind === 'video' || videoPosterFormats.has(extension) || mime.startsWith('video/') ||
        streams.some(stream => stream?.codec_type === 'video' && !stream.disposition?.attached_pic)) return 'video';
    if (declaredKind === 'audio' || audioPosterFormats.has(extension) || mime.startsWith('audio/') ||
        streams.some(stream => stream?.codec_type === 'audio')) return 'audio';
    return '';
}

function mediaPosterKey(asset, drive, format = mediaFileExtension(asset)) {
    return JSON.stringify([drive ? 'drive' : 'local', drive?.scope, asset.asset_uuid, asset.status,
        asset.updated_at || asset.relative_path, format]);
}

function mediaPosterImageData(value) {
    return typeof value === 'string' && /^data:image\/(jpeg|png|webp);base64,/.test(value) ? value : null;
}

async function readLocalMediaPoster(asset) {
    const cached = cachedMediaPoster(mediaPosterKey(asset));
    if (cached?.data) return cached.data;
    try {
        const images = await rpc('media_posters', {asset_uuids: [asset.asset_uuid]});
        return mediaPosterImageData(images?.[asset.asset_uuid]);
    } catch {
        return null;
    }
}

function mediaPoster(asset, title, drive) {
    const metadata = asset.metadata || {};
    const declaredKind = {...metadata.file, ...asset.file}.kind;
    const extension = declaredKind === 'folder' ? '' : mediaFileExtension(asset);
    const playbackKind = mediaPlaybackKind(asset);
    const kind = ['folder', 'video', 'audio'].includes(declaredKind) ? declaredKind :
        playbackKind || 'file';
    const canLoad = drive ? drive.hasThumbnail : kind === 'video' || kind === 'audio' || asset.thumbnail || metadata.thumbnail || metadata.thumbnail_path ||
        metadata.legacy_frame?.thumbnail_cached;
    const kindLabel = {folder: t('文件夹', 'Folder'), image: t('图片', 'Image'), video: t('视频', 'Video'),
        audio: t('音频', 'Audio'), file: t('文件', 'File')}[kind];
    const format = extension ? `<span class="media-poster-format">${esc(extension.toUpperCase())}</span>` : '';
    const fullTitle = esc(title);
    const titleClass = Array.from(title).length > 13 ? 'media-poster-title long' : 'media-poster-title';
    // Keep the same accents when pages, sorting or language change.
    let tone = 0;
    for (const character of String(asset.asset_uuid || asset.relative_path || title)) {
        tone = (tone * 31 + character.codePointAt(0)) % 5;
    }

    const key = mediaPosterKey(asset, drive, extension);
    const attributes = canLoad ? `data-poster-key="${esc(key)}" data-poster-id="${esc(asset.asset_uuid)}"${drive ? ' data-poster-source="drive"' : ''}` : '';
    return `<div class="media-poster" data-poster-kind="${kind}"
        data-poster-format="${extension}" data-poster-tone="${tone}" ${attributes}>
      <div class="media-poster-fallback">
        <span class="media-poster-kind">${kindLabel}</span>
        <strong class="${titleClass}" title="${fullTitle}">${fullTitle}</strong>
        ${format}
      </div>
      ${canLoad ? '<img class="media-poster-image" alt="" decoding="async" hidden>' : ''}
    </div>`;
}

function showMediaPosterImage(tile, image, ready) {
    image.hidden = !ready;
    tile.querySelector('.media-poster-fallback').hidden = ready;
    tile.classList.toggle('has-preview-image', ready);
}

function paintMediaPoster(tile, data) {
    const image = tile.querySelector('img');
    if (!data) {
        image.removeAttribute('src');
        showMediaPosterImage(tile, image, false);
        return;
    }
    if (image.getAttribute('src') !== data) image.src = data;
    showMediaPosterImage(tile, image, image.complete && image.naturalWidth > 0);
}

function cachedMediaPoster(key) {
    const cached = mediaPosterCache.get(key);
    if (cached && (!cached.until || Date.now() < cached.until)) return cached;
    mediaPosterCache.delete(key);
    return null;
}

function rememberMediaPoster(key, data) {
    mediaPosterCache.set(key, { data, until: data ? 0 : Date.now() + 20000 });
    if (mediaPosterCache.size > 96) mediaPosterCache.delete(mediaPosterCache.keys().next().value);
}

function updateLocalPosterRevision(revision = '') {
    if (revision === localPosterRevision) return false;
    localPosterRevision = revision;
    for (const [key, cached] of mediaPosterCache) {
        if (key.startsWith('["local",') && !cached.data) mediaPosterCache.delete(key);
    }
    return true;
}

async function loadMediaPosters() {
    if (loadingMediaPosters || !visibleMediaPosters.size) return;
    const batch = [...visibleMediaPosters].slice(0, 6);
    batch.forEach(key => visibleMediaPosters.delete(key));
    const targets = batch.map(key => [key, mediaPosterTargets.get(key)?.dataset]).filter(([, info]) => info?.posterId);
    if (!targets.length) return;

    loadingMediaPosters = true;
    const revision = localPosterRevision;
    let images;
    try {
        const ids = [...new Set(targets.map(([, info]) => info.posterId))];
        images = targets[0][1].posterSource === 'drive'
            ? await rpc('cloudThumbnails', {ids})
            : await rpc('media_posters', {asset_uuids: ids});
    } catch {}
    for (const [key, info] of targets) {
        const data = mediaPosterImageData(images?.[info.posterId]);
        if (!data && info.posterSource !== 'drive' && revision !== localPosterRevision) {
            if (mediaPosterTargets.has(key)) visibleMediaPosters.add(key);
            continue;
        }
        visibleMediaPosters.delete(key);
        rememberMediaPoster(key, data);
        const tile = mediaPosterTargets.get(key);
        if (tile) paintMediaPoster(tile, data);
    }
    loadingMediaPosters = false;
    if (visibleMediaPosters.size) void loadMediaPosters();
}

const mediaPosterObserver = new IntersectionObserver(entries => {
    for (const entry of entries) {
        const tile = entry.target, key = tile.dataset.posterKey;
        if (mediaPosterTargets.get(key) !== tile) continue;
        if (!entry.isIntersecting) {
            visibleMediaPosters.delete(key);
            continue;
        }
        const cached = cachedMediaPoster(key);
        if (cached) paintMediaPoster(tile, cached.data);
        else visibleMediaPosters.add(key);
    }
    void loadMediaPosters();
}, { rootMargin: '260px' });

function observeMediaPosters(root) {
    mediaPosterObserver.disconnect();
    mediaPosterTargets.clear();
    visibleMediaPosters.clear();
    for (const tile of root.querySelectorAll('[data-poster-key]')) {
        const key = tile.dataset.posterKey;
        mediaPosterTargets.set(key, tile);
        const cached = cachedMediaPoster(key);
        if (cached) paintMediaPoster(tile, cached.data);
        mediaPosterObserver.observe(tile);
    }
}

document.addEventListener('load', event => {
    const image = event.target;
    if (!image.classList?.contains('media-poster-image')) return;
    const tile = image.closest('[data-poster-key]');
    if (tile && mediaPosterTargets.get(tile.dataset.posterKey) === tile) {
        showMediaPosterImage(tile, image, image.naturalWidth > 0);
    }
}, true);

document.addEventListener('error', event => {
    const image = event.target;
    if (!image.classList?.contains('media-poster-image')) return;
    const tile = image.closest('[data-poster-key]');
    if (!tile || mediaPosterTargets.get(tile.dataset.posterKey) !== tile) return;
    rememberMediaPoster(tile.dataset.posterKey, null);
    paintMediaPoster(tile, null);
}, true);
