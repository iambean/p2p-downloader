'use strict';

const cloud = {status: null, folder: null, action: '', error: '', needsAccountRefresh: false,
    layout: window.moraLibraryPosition?.cloudLayout === 'list' ? 'list' : 'card'};

function cloudView() {
    const waiting = !!cloud.action;
    const head = `<div class="head"><div><h1>Google Drive</h1>
        <p>${esc(cloud.status?.email || t('账号接入', 'Account connection'))}</p></div>
        <div class="actions">${cloud.status?.connected
            ? button('open-settings', t('管理账号…', 'Manage account…'), 'accounts') : ''}</div></div>`;
    const error = cloud.error ? `<p class="cloud-error" role="alert">${esc(cloud.error)}</p>` : '';
    if (!cloud.status && waiting) return head + empty(t('正在读取连接…', 'Checking connection…'));
    if (!cloud.status && cloud.error) {
        return head + error + button('cloud-refresh', t('重试', 'Retry'));
    }
    if (!cloud.status?.connected) {
        const configured = cloud.status?.configured;
        const reconnect = cloud.status?.reconnect;
        return head + error + `<section class="cloud-connection">${empty(configured
            ? t('连接 Google Drive 后即可浏览目录和媒体。', 'Connect Google Drive to browse its folders and media.')
            : t('这台 Mac 尚未配置 Google Drive 的桌面 OAuth 客户端。', 'No Google Drive desktop OAuth client is configured on this Mac.'))}
            ${button('open-settings', configured
                ? reconnect ? t('重新连接 Google Drive…', 'Reconnect Google Drive…') : t('连接 Google Drive…', 'Connect to Google Drive…')
                : t('管理账号…', 'Manage account…'), 'accounts', 'primary')}</section>`;
    }

    const parts = [{name: t('我的云端硬盘', 'My Drive'), id: 'root'}, ...(cloud.folder?.path || [])];
    const crumbs = parts.map((part, index) => index === parts.length - 1
        ? `<span aria-current="location">${esc(part.name)}</span>`
        : button('cloud-folder', part.name, part.id, '', waiting))
        .join('<span aria-hidden="true">›</span>');
    return head + `<section class="cloud-browser" aria-label="${t('云盘文件','Drive files')}">
        <div class="toolbar cloud-toolbar">
            <nav class="cloud-path" aria-label="${t('云盘路径', 'Drive path')}">${crumbs}</nav>
            <div class="actions cloud-tools" id="cloudTools">
                ${mediaLayoutSwitch(cloud.layout, 'cloud-layout', waiting)}
                ${button('cloud-reload', t('刷新', 'Refresh'), '', '', waiting)}
            </div>
        </div>${cloud.folder ? '' : error}${cloud.folder?.offline ? '<p class="cloud-progress">'+t('云端暂时不可用，显示本地目录。','Drive is unavailable. Showing the local folder.')+'</p>' : ''}
        <div id="cloudItems" class="cloud-items">${cloudItemsMarkup()}</div>
    </section>`;
}

function cloudItemsMarkup() {
    const items = cloud.folder?.items || [];
    const folders = items.filter(item => item.kind === 'folder');
    const media = items.filter(item => item.kind === 'video' || item.kind === 'audio');
    const images = items.filter(item => item.kind === 'image');
    if (!folders.length && !media.length && !images.length) {
        return !cloud.action && cloud.folder ? empty(t('此目录没有子目录或可打开的媒体。', 'This folder has no subfolders or media to open.')) : '';
    }
    const list = rows => `<div class="${cloud.layout === 'card' ? 'series-list' : 'cloud-list'}">${rows.map(cloudItemMarkup).join('')}</div>`;
    const section = (rows, title, action, label) => `<section class="cloud-media-section"><div class="cloud-section-head">
        <h2>${title} <small>${rows.length}</small></h2>${button(action,label,'','',!rows.length || !!cloud.action)}
        </div>${list(rows)}</section>`;
    let markup = folders.length ? list(folders) : '';
    if (media.length || images.length) {
        markup += section(media,t('音视频','Audio and video'),'cloud-play-folder',t('目录播放视频','Play folder videos'));
        markup += section(images,t('图片','Images'),'cloud-slideshow',t('幻灯片查看所有图片','View all images as a slideshow'));
    }
    return markup;
}

function cloudItemMarkup(item) {
    const folder = item.kind === 'folder';
    const label = {folder:t('文件夹','Folder'), audio:t('音频','Audio'), video:t('视频','Video'), image:t('图片','Image')}[item.kind];
    const format = folder ? '' : mediaFileExtension({file: {name: item.name}}).toUpperCase();
    const metadata = [label, format, Number.isFinite(item.bytes) ? bytes(item.bytes) : ''].filter(Boolean).join(' · ');
    const action = folder ? t('打开','Open') : item.kind === 'image' ? t('预览','Preview') : t('播放','Play');
    const event = folder ? 'cloud-folder' : 'cloud-open';
    const itemAttributes = `data-cloud-kind="${esc(item.kind)}" data-cloud-id="${esc(item.id)}"`;
    const title = esc(item.name);
    const accessibleLabel = `${action} ${item.name}`;
    const asset = {asset_uuid: item.id, file: {name: item.name, kind: item.kind}, updated_at: item.modified,
        content_rating: {status: 'sensitive'}};
    const poster = mediaPoster(asset, item.name, {hasThumbnail: item.has_thumbnail, scope: cloud.folder.thumbnail_scope});
    if (cloud.layout === 'list') {
        return `<button type="button" class="row cloud-row" data-action="${event}" data-id="${esc(item.id)}" ${itemAttributes}
            aria-label="${esc(accessibleLabel)}" ${cloud.action ? 'disabled' : ''}>
            ${window.moraEmbedded && !folder ? poster : ''}
            <span class="desc"><b title="${title}">${title}</b><small>${esc(metadata)}</small></span></button>`;
    }
    return `<article class="media-file-card cloud-card" ${itemAttributes}>
        ${poster}
        <div class="desc">
            <div class="media-original-details"><b title="${title}">${title}</b><small>${esc(metadata)}</small></div>
            <div class="media-lettered-details"><small>${esc(metadata)}</small></div>
        </div>
        ${button(event, '', item.id, 'cloud-card-hit', !!cloud.action, accessibleLabel)}
    </article>`;
}

function toggleCloudLayout(control) {
    const listing = el('cloudItems');
    if (!listing) return;
    closeMediaContextMenu();
    cloud.layout = cloud.layout === 'card' ? 'list' : 'card';
    updateLayoutSwitch(control, cloud.layout);
    listing.innerHTML = cloudItemsMarkup();
    observeMediaPosters(listing);
    rememberPosition();
}

function cloudDraw() {
    if (tab === 'cloud') draw();
}

window.moraCloudAccountChanged = () => {
    if (tab === 'cloud') closeMediaContextMenu();
    cloud.status = null;
    cloud.folder = null;
    cloud.error = '';
    cloud.needsAccountRefresh = Boolean(cloud.action);
    cloudDraw();
    if (tab === 'cloud' && !cloud.action) void cloudAction('refresh');
};

async function loadCloudFolder(id, refresh = false) {
    const params = id ? {id} : {};
    if (refresh) params.refresh = true;
    cloud.folder = await rpc('cloudFolder', params);
    if (tab === 'cloud' && id) window.scrollTo(0,0);
}

async function showCloudFolderMenu(id, x, y) {
    const requestID = crypto.randomUUID();
    const state = {
        select: action => cloudAction(action === 'play' ? 'play-folder' : 'slideshow', id, requestID),
        dismiss: () => rpc('cancelCloudFolderMenu', {requestID}).catch(() => {})
    };
    folderMenuState = state;
    setFolderMenuCounts(null);
    openMediaMenu(folderMenu, x, y);
    try {
        const counts = await rpc('cloudFolderMenu', {id, requestID});
        if (folderMenuState !== state) return;
        setFolderMenuCounts(counts);
        openMediaMenu(folderMenu, x, y);
    } catch (error) {
        if (folderMenuState !== state) return;
        closeMediaContextMenu();
        notice(error.message || String(error));
    }
}

async function cloudAction(action, id, requestID) {
    if (cloud.action) return;
    closeMediaContextMenu();
    const opensMedia = ['open', 'play-folder', 'slideshow'].includes(action);
    if (opensMedia) return operation(() => performCloudAction(action, id, true, requestID), t('正在打开媒体…', 'Opening media…'));
    return performCloudAction(action, id, false);
}

async function performCloudAction(action, id, opensMedia, requestID) {
    cloud.action = action;
    cloud.error = '';
    let progressTimer;
    if (!opensMedia) {
        notice();
        progressTimer = setTimeout(() => { if (tab === 'cloud') notice(t('正在读取云盘…', 'Loading Drive…')); }, 300);
        if (!cloud.folder) cloudDraw();
    }
    try {
        switch (action) {
            case 'refresh':
                cloud.status = await rpc('cloudStatus');
                cloud.folder = null;
                if (cloud.status?.connected) await loadCloudFolder(null);
                break;
            case 'folder': await loadCloudFolder(id); break;
            case 'reload': await loadCloudFolder(null,true); break;
            case 'open': await rpc('openCloudItem', {id}); break;
            case 'play-folder':
            case 'slideshow':
                await rpc(action === 'slideshow' ? 'showCloudSlideshow' : 'playCloudFolder',
                    requestID ? {id, requestID} : {});
                break;
        }
    } catch (error) {
        cloud.error = error.message || String(error);
        try {
            cloud.status = await rpc('cloudStatus');
            if (!cloud.status?.connected) cloud.folder = null;
        } catch { /* Keep the existing connection state if reading it also fails. */ }
        if (opensMedia && cloud.folder) throw error;
    } finally {
        clearTimeout(progressTimer);
        cloud.action = '';
        if (!opensMedia && tab === 'cloud') notice(cloud.folder ? cloud.error : '');
        if (cloud.needsAccountRefresh) {
            window.moraCloudAccountChanged();
        } else {
            if (!opensMedia || !cloud.folder) cloudDraw();
            if (tab === 'cloud' && pendingPosition) applyPosition(pendingPosition);
        }
    }
}
