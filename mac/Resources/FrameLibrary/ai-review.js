'use strict';

// AI review stays in its own module so the normal Frame list remains easy to
// inspect. It only creates and edits a durable review draft. The archive is
// changed by ai_organize_commit after the user approves individual items.
let aiConfig = { provider: 'codex', model: '', base_url: '', has_key: false };
let aiDraft = null;
let aiTask = null;
let aiRead = null;
let aiConfigRead = null;
let aiConfigLoaded = false;
let aiBusy = false;
let aiDragged = null;
let aiDraftSaveTimer = null;
let aiDraftSavePromise = null;
let aiDraftDirty = false;
let aiFilter = 'all';
let aiStatus = { status: 'empty' };
let aiDraftReadOnce = false;
let aiStatusSignature = '';

function normalizeAiDraft(value) {
  const draft = value?.draft || value?.result || value;
  if (!draft || !Array.isArray(draft.items)) return null;

  const items = draft.items.map((item, index) => ({
    candidate_id: String(item.candidate_id || item.id || ''),
    kind: item.kind || 'unknown',
    title: item.title || '',
    edition: item.edition || '',
    group_key: item.group_key || null,
    work_title: item.work_title || null,
    tags: Array.isArray(item.tags) ? item.tags : [],
    season_number: Number.isInteger(item.season_number) ? item.season_number : null,
    episode_number: Number.isInteger(item.episode_number) ? item.episode_number : null,
    sequence_number: Number.isInteger(item.sequence_number) ? item.sequence_number : null,
    decision: item.decision === 'suggested' ? 'suggested' : 'needs_review',
    approved: item.approved === true || (item.approved === undefined && item.decision === 'suggested'),
    apply_status: item.apply_status || 'pending',
    applied_asset_uuid: item.applied_asset_uuid || null,
    apply_error: item.apply_error || '',
    reason: item.reason || '',
    index,
  })).filter(item => item.candidate_id);

  const groups = Array.isArray(draft.groups)
    ? draft.groups.map((group, index) => ({
      key: String(group.key || `new:${index + 1}`),
      existing_series_uuid: group.existing_series_uuid || null,
      title: group.title || t('待命名系列','Untitled series'),
      kind: group.kind || 'series',
    }))
    : [];
  const groupKeys = new Set(groups.map(group => group.key));
  items.forEach(item => {
    if (item.group_key && !groupKeys.has(item.group_key)) item.group_key = null;
  });

  return {
    draft_id: draft.draft_id || value?.draft_id || null,
    revision: typeof draft.revision === 'string'
      ? draft.revision
      : typeof value?.revision === 'string' ? value.revision : '',
    status: draft.status || value?.status || 'review',
    groups,
    items,
    candidates: draft.candidates || value?.candidates || [],
    provider: draft.provider || value?.provider || aiConfig.provider,
    model: draft.model || value?.model || aiConfig.model,
    task_id: draft.task_id || value?.task_id || null,
    created_at: draft.created_at || value?.created_at || null,
  };
}

function aiProviderLabel(provider) {
  return ({ codex: 'Codex', deepseek: 'DeepSeek', kimi: 'Kimi', custom: t('自定义 API','Custom API') }[provider]
    || provider || 'Codex');
}

function aiTreeStats() {
  if (!aiDraft) return { items: 0, groups: 0, review: 0, saved: 0 };
  const active = aiDraft.items.filter(item => item.apply_status !== 'saved');
  return {
    items: active.length,
    groups: new Set(active.map(item => item.group_key || null)).size,
    review: active.filter(item => item.decision === 'needs_review').length,
    saved: aiDraft.items.length - active.length,
  };
}

async function readAiConfig(force = false) {
  if (aiConfigRead || (aiConfigLoaded && !force)) return;
  const token = {};
  aiConfigRead = token;
  try {
    const value = await rpc('ai_config');
    if (aiConfigRead === token && value) {
      aiConfig = { ...aiConfig, ...value, provider: value.provider || 'codex' };
    }
  } catch (error) {
    if (aiConfigRead === token && error?.message
      && !/Unknown library action|Demo mode/.test(error.message)) notice(error.message);
  } finally {
    aiConfigLoaded = true;
    if (aiConfigRead === token) aiConfigRead = null;
  }
}

window.setMoraAIProvider = provider => {
  aiConfigRead = null;
  aiConfigLoaded = true;
  aiConfig.provider = provider;
  updateAiToolbarStatus();
};

async function readAiDraft(force = false) {
  if (aiRead || tab !== 'sources' || (aiDraftReadOnce && !force)) return;
  const token = {};
  aiRead = token;
  try {
    const value = await rpc('ai_organize_draft');
    const next = normalizeAiDraft(value);
    if (aiRead !== token) return;
    const previousStatus = aiStatus;
    const nextStatus = value || { status: 'empty' };
    const nextSignature = JSON.stringify([
      nextStatus.status, nextStatus.task_id, nextStatus.done, nextStatus.total, nextStatus.error,
      next?.draft_id, next?.revision, next?.items.length,
    ]);
    const changed = nextSignature !== aiStatusSignature;
    aiStatus = nextStatus;
    if (next) aiDraft = next;
    else if (value === null || value?.status === 'empty') aiDraft = null;
    aiDraftReadOnce = true;
    aiStatusSignature = nextSignature;
    if (changed && tab === 'sources') {
      const progressOnly = previousStatus.status === 'running' && nextStatus.status === 'running' && !next;
      if (progressOnly) updateAiToolbarStatus();
      else draw();
    }
  } catch (error) {
    if (aiRead === token && !/Unknown library action|Demo mode/.test(error?.message || '')) {
      aiStatus = { status: 'failed', error: error?.message || String(error) };
      draw();
    }
  } finally {
    if (aiRead === token) aiRead = null;
  }
}

function updateAiReviewMeta() {
  const stats = aiTreeStats();
  const meta = el('aiReviewMeta');
  if (!meta) return;
  meta.textContent = aiDraft
    ? aiProviderLabel(aiDraft.provider) + ' · ' + t(
      `${stats.groups} 个待收录分组 · ${stats.items} 个待处理文件`,`${stats.groups} groups · ${stats.items} files to review`)
      + (stats.saved ? t(` · ${stats.saved} 个已收录`,` · ${stats.saved} added`) : '')
      + t(` · ${stats.review} 项待核对。`,` · ${stats.review} need attention.`)
    : '';
}

function aiItemVisible(item) {
  return aiFilter === 'all'
    || (aiFilter === 'needs_review' && item.decision === 'needs_review')
    || (aiFilter === 'standalone' && item.kind === 'standalone')
    || (aiFilter === 'episode' && item.kind === 'episode')
    || (aiFilter === 'collection_item' && item.kind === 'collection_item');
}

function aiItemLabel(item) { return item.title || item.candidate_id; }

function aiNumber(item, key) {
  return Number.isInteger(item[key]) ? String(item[key]) : '';
}

function renderAiTree() {
  const tree = el('aiTree');
  if (!tree || !aiDraft) return;
  const expandedGroups = new Set([...tree.querySelectorAll('.ai-group[open]')].map(item => item.dataset.aiGroup));
  const expandedSeasons = new Set([...tree.querySelectorAll('.ai-season[open]')].map(item => item.dataset.aiSeasonDetails));
  const scrollTop = tree.scrollTop;
  updateAiReviewMeta();

  const groups = [...aiDraft.groups]
    .sort((a, b) => a.title.localeCompare(b.title, 'zh-CN', { numeric: true }))
    .map(renderAiGroup).join('');
  const unassigned = aiDraft.items.filter(item => item.apply_status !== 'saved'
    && !item.group_key && aiItemVisible(item));

  tree.innerHTML = `<div class="ai-tree-actions"><span>${t('作品','Works')}</span><div>
    <label class="ai-filter-label">${t('筛选','Filter')}<select id="aiFilter">
      <option value="all">${t('全部','All')}</option><option value="needs_review">${t('待核对','Needs review')}</option>
      <option value="standalone">${t('独立媒体','Individual media')}</option><option value="episode">${t('剧集','Episodes')}</option>
      <option value="collection_item">${t('专辑 / 课程','Albums / courses')}</option>
    </select></label><small>${t('拖动文件可调整归属，展开作品可修改编号','Drag files to regroup them. Expand a work to edit numbering.')}</small>
    <button type="button" data-action="ai-add-group">${t('添加分组','Add group')}</button>
  </div></div>${groups}${unassigned.length ? `<details class="ai-group ai-unassigned">
    <summary><span class="ai-grip" aria-hidden="true">⋮⋮</span><strong>${t('待归类 / 独立媒体','Unassigned / individual media')}</strong>
      <span class="ai-group-meta">${t(`${unassigned.length} 个文件`,`${unassigned.length} files`)}</span></summary>
    <ul class="ai-dropzone" data-ai-drop="" data-ai-season="">${unassigned.map(item => renderAiItem(item)).join('')}</ul>
  </details>` : ''}${!groups && !unassigned.length ? empty(t('当前筛选下没有待收录的文件','No matching files to add')) : ''}`;

  tree.querySelectorAll('.ai-group[data-ai-group]').forEach(item => { item.open = expandedGroups.has(item.dataset.aiGroup); });
  tree.querySelectorAll('.ai-season[data-ai-season-details]').forEach(item => { item.open = expandedSeasons.has(item.dataset.aiSeasonDetails); });
  tree.scrollTop = scrollTop;

  const filter = el('aiFilter');
  if (filter) {
    filter.value = aiFilter;
    filter.onchange = () => { aiFilter = filter.value; renderAiTree(); };
  }
  tree.querySelectorAll('[data-ai-group-title]').forEach(input => input.addEventListener('change', event => {
    const group = aiDraft.groups.find(item => item.key === event.target.dataset.aiGroupTitle);
    if (group) {
      group.title = event.target.value.trim() || t('待命名系列','Untitled series');
      scheduleAiDraftSave();
    }
  }));
  tree.querySelectorAll('[data-ai-drop]').forEach(zone => {
    zone.addEventListener('dragover', event => { event.preventDefault(); zone.classList.add('drag-over'); });
    zone.addEventListener('dragleave', () => zone.classList.remove('drag-over'));
    zone.addEventListener('drop', event => {
      event.preventDefault();
      zone.classList.remove('drag-over');
      const item = aiDraft.items.find(value => value.candidate_id === aiDragged);
      if (item) {
        moveAiItem(item, zone.dataset.aiDrop || null, zone.dataset.aiSeason);
        renderAiTree();
        scheduleAiDraftSave();
      }
    });
  });
  tree.querySelectorAll('[data-ai-drop-summary]').forEach(summary => {
    summary.addEventListener('dragover', event => { event.preventDefault(); summary.classList.add('drag-over'); });
    summary.addEventListener('dragleave', () => summary.classList.remove('drag-over'));
    summary.addEventListener('drop', event => {
      event.preventDefault();
      summary.classList.remove('drag-over');
      const item = aiDraft.items.find(value => value.candidate_id === aiDragged);
      if (item) { moveAiItem(item, summary.dataset.aiDropSummary, undefined); renderAiTree(); scheduleAiDraftSave(); }
    });
  });
  tree.querySelectorAll('[data-ai-item]').forEach(item => item.addEventListener('dragstart', () => {
    aiDragged = item.dataset.aiItem;
  }));
  tree.querySelectorAll('[data-ai-field]').forEach(input => input.addEventListener('change', event => {
    const item = aiDraft.items.find(value => value.candidate_id === event.target.dataset.aiCandidate);
    if (!item) return;
    const key = event.target.dataset.aiField;
    const raw = event.target.value.trim();
    item[key] = raw === '' ? null : Number.isInteger(Number(raw)) ? Number(raw) : raw;
    item.decision = 'needs_review';
    item.approved = false;
    if (key === 'season_number') renderAiTree();
    scheduleAiDraftSave();
  }));
  tree.querySelectorAll('[data-classification-field]').forEach(field => field.addEventListener('change', () => {
    const item = aiDraft.items.find(row => row.candidate_id === field.dataset.candidate);
    if (!item || item.apply_status === 'saved') return;
    if (field.dataset.classificationField === 'tags') item.tags = readClassificationTags(field.value);
    else item.work_title = field.value.trim() || null;
    scheduleAiDraftSave();
  }));
  tree.querySelectorAll('[data-ai-approve]').forEach(input => input.addEventListener('change', event => {
    const item = aiDraft.items.find(value => value.candidate_id === event.target.dataset.aiApprove);
    if (item) { item.approved = event.target.checked; scheduleAiDraftSave(); }
  }));
  tree.querySelectorAll('[data-ai-move]').forEach(input => input.addEventListener('change', event => {
    const item = aiDraft.items.find(value => value.candidate_id === event.target.dataset.aiCandidate);
    if (item) { moveAiItem(item, event.target.value || null, undefined); renderAiTree(); scheduleAiDraftSave(); }
  }));
}

function renderAiGroup(group) {
  const allItems = aiDraft.items.filter(item => item.group_key === group.key);
  const readOnly = allItems.some(item => item.apply_status === 'saved');
  const items = allItems.filter(item => item.apply_status !== 'saved' && aiItemVisible(item));
  // An explicitly created empty group is a drop target until the user adds its first file.
  const emptyDropTarget = !allItems.length && group.key.startsWith('new:manual-');
  if (!items.length && !emptyDropTarget) return '';
  items.sort((a, b) => (
    (a.episode_number ?? a.sequence_number ?? Infinity)
      - (b.episode_number ?? b.sequence_number ?? Infinity)
  ) || aiItemLabel(a).localeCompare(aiItemLabel(b), 'zh-CN', { numeric: true }));
  let body = '';

  if (group.kind === 'collection') {
    body = `<ul class="ai-dropzone" data-ai-drop="${esc(group.key)}" data-ai-season="">
      ${items.map(item => renderAiItem(item)).join('') || '<li class="ai-empty">'+t('拖动文件到这里','Drop files here')+'</li>'}</ul>`;
  } else {
    const bySeason = new Map();
    const unseasoned = [];
    for (const item of items) {
      if (Number.isInteger(item.season_number)) {
        if (!bySeason.has(item.season_number)) bySeason.set(item.season_number, []);
        bySeason.get(item.season_number).push(item);
      } else {
        unseasoned.push(item);
      }
    }
    const showSeasonField = allItems.some(item => Number.isInteger(item.season_number));
    const renderEpisode = item => renderAiItem(item, showSeasonField);
    const seasons = [...bySeason.keys()].sort((a, b) => a - b);
    const seasonBodies = seasons.map(season => `<details class="ai-season" data-ai-season-details="${esc(`${group.key}:${season}`)}"><summary>
      ${t(`第 ${season} 季`,`Season ${season}`)} <span class="ai-group-meta">${t(`${bySeason.get(season).length} 集`,`${bySeason.get(season).length} episodes`)}</span></summary>
      <ul class="ai-dropzone" data-ai-drop="${esc(group.key)}" data-ai-season="${season}">
        ${bySeason.get(season).map(renderEpisode).join('')}
      </ul></details>`).join('');
    const unseasonedBody = unseasoned.length ? `<ul class="ai-dropzone ai-unseasoned" data-ai-drop="${esc(group.key)}" data-ai-season="">
      ${unseasoned.map(renderEpisode).join('')}
    </ul>` : '';
    body = seasonBodies + unseasonedBody
      || `<ul class="ai-dropzone" data-ai-drop="${esc(group.key)}" data-ai-season=""></ul>`;
  }
  return `<details class="ai-group" data-ai-group="${esc(group.key)}"><summary data-ai-drop-summary="${esc(group.key)}">
    <span class="ai-grip" aria-hidden="true">⋮⋮</span>
    <input class="ai-group-title" data-ai-group-title="${esc(group.key)}" value="${esc(group.title)}"
      aria-label="${t('作品名称','Work title')}" ${readOnly ? 'disabled' : ''}>
    <span class="ai-group-meta">${t(`${items.length} 个文件`,`${items.length} files`)}</span></summary>${body}</details>`;
}

function moveAiItem(item, groupKey, season) {
  // A move to an existing unseasoned work has the same meaning as a drop on its episode list.
  if (groupKey && groupKey !== item.group_key && season === undefined) {
    const episodes = aiDraft.items.filter(row => row.group_key === groupKey && row.kind === 'episode');
    if (episodes.length && episodes.every(row => row.season_number == null)) season = '';
  }
  item.group_key = groupKey || null;
  if (!groupKey) {
    item.kind = 'standalone';
    item.season_number = null;
    item.episode_number = null;
    item.sequence_number = null;
  } else {
    const group = aiDraft.groups.find(value => value.key === groupKey);
    item.kind = group?.kind === 'collection' ? 'collection_item' : 'episode';
    if (item.kind === 'collection_item') {
      item.season_number = null;
      item.episode_number = null;
    } else {
      item.sequence_number = null;
      if (season !== undefined) item.season_number = season === '' ? null : Number(season);
    }
    item.decision = 'needs_review';
  }
  item.approved = false;
}

function addAiGroup() {
  if (!aiDraft) return;
  aiDraft.groups.push({ key: `new:manual-${crypto.randomUUID()}`, existing_series_uuid: null, title: t('新分组','New group'), kind: 'series' });
  renderAiTree();
  scheduleAiDraftSave();
}

function aiKindLabel(item) {
  return item.kind === 'standalone' ? t('独立媒体','Individual media')
    : item.kind === 'collection_item' ? t('专辑 / 课程','Album / course')
      : item.kind === 'episode' ? t('剧集','Episode') : t('待确认','Unassigned');
}

function aiFieldsHtml(item, saved, showSeasonField) {
  const disabled = saved ? 'disabled' : '';
  if (item.kind === 'episode') {
    const seasonField = showSeasonField ? `<label>${t('季','Season')}<input type="number" min="0" max="10000"
      data-ai-field="season_number" data-ai-candidate="${esc(item.candidate_id)}"
      value="${esc(aiNumber(item, 'season_number'))}" placeholder="—" ${disabled}></label>` : '';
    return `${seasonField}<label>${t('集','Episode')}<input type="number" min="1" max="10000" data-ai-field="episode_number"
    data-ai-candidate="${esc(item.candidate_id)}" value="${esc(aiNumber(item, 'episode_number'))}"
    placeholder="—" ${disabled}></label>`;
  }
  if (item.kind === 'collection_item') return `<label>${t('序号','Order')}<input type="number" min="0" max="10000"
    data-ai-field="sequence_number" data-ai-candidate="${esc(item.candidate_id)}"
    value="${esc(aiNumber(item, 'sequence_number'))}" placeholder="—" ${disabled}></label>`;
  return '';
}

function renderAiItem(item, showSeasonField = false) {
  const candidate = db.candidates.find(value => value.candidate_id === item.candidate_id)
    || aiDraft.candidates.find(value => value.candidate_id === item.candidate_id);
  const moveOptions = `<option value="">${t('独立媒体','Individual media')}</option>${aiDraft.groups.map(group => `
    <option value="${esc(group.key)}" ${item.group_key === group.key ? 'selected' : ''}>${t('移到','Move to')} ${esc(group.title)}</option>`).join('')}`;
  const saved = item.apply_status === 'saved';
  return `<li class="ai-item ${item.decision === 'needs_review' ? 'needs-review' : ''} ${saved ? 'ai-saved' : ''}"
    draggable="${saved ? 'false' : 'true'}" data-ai-item="${esc(item.candidate_id)}">
    <span class="ai-grip" aria-hidden="true">⠿</span><div class="ai-item-main">
      <b title="${esc(candidate?.relative_path || '')}">${esc(aiItemLabel(item))}</b>
      <small>${esc(candidate?.relative_path || '')}${item.reason ? ` · ${esc(item.reason)}` : ''}${item.apply_error ? ` · ${esc(item.apply_error)}` : ''}</small>
      <div class="ai-item-fields"><span class="ai-kind">${aiKindLabel(item)}</span>${aiFieldsHtml(item, saved, showSeasonField)}
        <select data-ai-move data-ai-candidate="${esc(item.candidate_id)}" aria-label="${t('移动文件','Move file')}" ${saved ? 'disabled' : ''}>${moveOptions}</select>
      </div>
      <details class="candidate-classification"><summary>${t('作品关联与标签','Work associations and tags')} · ${esc([item.work_title, ...(item.tags || [])].filter(Boolean).join(' / ') || t('未设置','Unset'))}</summary>
        <label>${t('关联作品','Related work')}<input data-classification-field="work_title" data-candidate="${esc(item.candidate_id)}" value="${esc(item.work_title || '')}" placeholder="${t('可留空','Optional')}" maxlength="240" ${saved ? 'disabled' : ''}></label>
        <label>${t('标签','Tags')}<input data-classification-field="tags" data-candidate="${esc(item.candidate_id)}" value="${esc((item.tags || []).join(t('，',', ')))}" placeholder="${t('多个标签用逗号分隔','Separate tags with commas')}" ${saved ? 'disabled' : ''}></label>
      </details></div>${saved ? '<span class="ai-decision">'+t('已收录','Added')+'</span>' : `<label class="ai-approve">
        <input type="checkbox" data-ai-approve="${esc(item.candidate_id)}" ${item.approved ? 'checked' : ''}>${t('收录','Add')}</label>
        <span class="ai-decision">${item.decision === 'suggested' ? t('已识别','Matched') : t('待核对','Needs review')}</span>`}</li>`;
}

function scheduleAiDraftSave() {
  clearTimeout(aiDraftSaveTimer);
  if (!aiDraft) return;
  aiDraftDirty = true;
  aiDraftSaveTimer = setTimeout(saveAiDraft, 450);
}

async function saveAiDraft() {
  clearTimeout(aiDraftSaveTimer);
  if (!aiDraft) return;
  if (aiDraftSavePromise) {
    await aiDraftSavePromise;
    if (aiDraftDirty) return saveAiDraft();
    return;
  }
  const draft = JSON.parse(JSON.stringify(aiDraft));
  aiDraftDirty = false;
  aiDraftSavePromise = (async () => {
    try {
      const value = await rpc('ai_organize_save_draft', { draft });
      const next = normalizeAiDraft(value);
      if (next && aiDraft?.draft_id === draft.draft_id && !aiDraftDirty) aiDraft = next;
    } catch (error) {
      if (el('aiReview').open) el('aiReviewError').textContent = error?.message || String(error);
    }
  })();
  try { await aiDraftSavePromise; } finally { aiDraftSavePromise = null; }
  if (aiDraftDirty) return saveAiDraft();
}

async function runAi() {
  if (aiBusy) return;
  const rows = visibleRows();
  const ids = selection.size
    ? [...selection].filter(id => rows.some(row => row.candidate_id === id))
    : rows.map(row => row.candidate_id);
  if (!ids.length) { notice(t('没有可整理的候选文件','No files to organize')); return; }
  aiBusy = true;
  notice(t(`正在使用 ${aiProviderLabel(aiConfig.provider)} 整理 ${ids.length} 个文件…`,`Organizing ${ids.length} files with ${aiProviderLabel(aiConfig.provider)}…`));
  draw();
  try {
    const result = await rpc('ai_organize_start', { candidate_ids: ids });
    aiStatus = result || { status: 'running' };
    const next = normalizeAiDraft(result);
    if (next) { aiDraft = next; showAiReview(); }
    else if (result?.task_id) { aiTask = result.task_id; draw(); await waitAi(result.task_id); }
    else throw Error(t('AI 未返回可审阅的整理草稿','The provider returned no review draft'));
  } catch (error) {
    aiStatus = { ...aiStatus, status: 'failed', error: error?.message || String(error) };
    notice(error?.message || String(error));
  } finally { aiTask = null; aiBusy = false; draw(); }
}

async function waitAi(taskId) {
  for (let attempt = 0; attempt < 600; attempt += 1) {
    const result = await rpc('ai_organize_status', { task_id: taskId });
    aiStatus = result || aiStatus;
    updateAiToolbarStatus();
    const next = normalizeAiDraft(result);
    if (next) { aiDraft = next; showAiReview(); return; }
    if (result?.status === 'failed') throw Error(result.error || t('AI 整理失败','AI organization failed'));
    if (result?.status === 'cancelled' || result?.status === 'interrupted') throw Error(result.error || t('AI 整理已中断','AI organization was interrupted'));
    notice(t('AI 正在整理… ','Organizing with AI… ') + `${result?.done ?? result?.processed ?? 0} / ${result?.total || '—'}`);
    await new Promise(resolve => setTimeout(resolve, 1000));
  }
  throw Error(t('AI 整理等待超时','AI organization timed out'));
}

async function retryAiJob() {
  if (aiBusy || !aiStatus?.task_id) return;
  aiBusy = true;
  aiStatus = { ...aiStatus, status: 'running', error: '' };
  draw();
  try {
    let result;
    try { result = await rpc('ai_organize_retry', { task_id: aiStatus.task_id }); }
    catch (error) {
      if (!aiDraft) throw error;
      result = await rpc('ai_organize_retry', {
        candidate_ids: aiDraft.items.filter(item => item.apply_status !== 'saved').map(item => item.candidate_id),
        previous_draft: aiDraft,
      });
    }
    aiStatus = result || aiStatus;
    const next = normalizeAiDraft(result);
    if (next) { aiDraft = next; showAiReview(); }
    else if (result?.task_id) await waitAi(result.task_id);
    else throw Error(result?.error || t('无法重试 AI 整理','Could not retry AI organization'));
  } catch (error) {
    aiStatus = { ...aiStatus, status: 'failed', error: error?.message || String(error) };
    notice(error?.message || String(error));
  } finally { aiBusy = false; draw(); }
}

function showAiReview() {
  if (!aiDraft) return;
  renderAiTree();
  el('aiReviewError').textContent = '';
  if (!el('aiReview').open) el('aiReview').showModal();
}

function closeAiReview() { if (aiDraft) saveAiDraft(); el('aiReview').close(); }

function setAiReviewBusy(value, count = 0) {
  const dialog = el('aiReview');
  if (!dialog) return;
  dialog.classList.toggle('ai-saving', value);
  dialog.querySelectorAll('#aiTree input, #aiTree select, #aiRetry, #aiReviewCancel, #aiReviewClose').forEach(control => {
    control.disabled = value;
  });
  if (value) el('aiReviewError').textContent = t(`正在核验并收录 ${count} 项，请稍候…`,`Verifying and adding ${count} items…`);
}

async function retryAi() {
  const ids = aiDraft?.items.filter(item => item.apply_status !== 'saved' && item.decision === 'needs_review')
    .map(item => item.candidate_id) || [];
  if (!ids.length) { el('aiReviewError').textContent = t('当前没有待核对项目','No items need review'); return; }
  el('aiReviewError').textContent = '';
  aiBusy = true;
  try {
    const result = await rpc('ai_organize_retry', { candidate_ids: ids, provider: aiConfig.provider, previous_draft: aiDraft });
    const next = normalizeAiDraft(result);
    if (next) { aiDraft = next; renderAiTree(); }
    else if (result?.task_id) await waitAi(result.task_id);
    else throw Error(t('AI 未返回新的草稿','The provider returned no new draft'));
  } catch (error) { el('aiReviewError').textContent = error?.message || String(error); }
  finally { aiBusy = false; }
}

async function commitAi(event) {
  event.preventDefault();
  if (aiBusy || !aiDraft) return;
  const error = el('aiReviewError');
  error.textContent = '';
  aiBusy = true;
  el('aiCommit').disabled = true;
  try {
    await saveAiDraft();
    const approved_ids = aiDraft.items.filter(item => item.apply_status !== 'saved' && item.approved)
      .map(item => item.candidate_id);
    if (!approved_ids.length) throw Error(t('请至少勾选一项后再确认收录','Select at least one item to add'));
    setAiReviewBusy(true, approved_ids.length);
    const result = await rpc('ai_organize_commit', { draft: aiDraft, approved_ids });
    if (result?.error) throw Error(result.error);
    const remaining = normalizeAiDraft(result?.draft);
    if (remaining && result?.remaining) {
      aiDraft = remaining;
      renderAiTree();
      error.textContent = t(`已收录 ${result.count || approved_ids.length} 项，${result.remaining} 项保留在草稿中`,
        `Added ${result.count || approved_ids.length} items. ${result.remaining} remain in the draft.`);
      return;
    }
    aiDraft = null;
    el('aiReview').close();
    selection.clear();
    notice(t(`已收录 ${result?.count || approved_ids.length} 个文件`,`Added ${result?.count || approved_ids.length} files`));
    await refresh();
  } catch (errorValue) { error.textContent = errorValue?.message || String(errorValue); }
  finally { setAiReviewBusy(false); aiBusy = false; el('aiCommit').disabled = false; draw(); }
}

function aiToolbar(cs) {
  const n = cs.length;
  const provider = aiProviderLabel(aiConfig.provider);
  const status = aiStatus?.status || 'empty';
  let detail = provider + ' · ' + t(`${n} 个待处理文件`,`${n} files to review`);
  let action = aiDraft ? 'ai-review' : 'ai-run';
  let label = aiDraft ? t('查看 AI 草稿','Review draft') : t('AI 整理','Organize with AI');
  let disabled = aiBusy || (!aiDraft && !n);
  if (status === 'running') {
    detail = aiProviderLabel(aiStatus.provider || aiConfig.provider) + ' · ' + aiProgressLabel(n);
    label = t('整理中…','Organizing…'); disabled = true;
  } else if (status === 'failed' || status === 'interrupted') {
    detail = `${provider} · ${aiStatus.error || t('上次整理未完成','Previous run was interrupted')}`;
    action = 'ai-retry-job'; label = t('重试未完成部分','Retry unfinished items'); disabled = aiBusy || !aiStatus.task_id;
  } else if (aiDraft && status === 'review') detail = provider + ' · ' + t('已生成待审草稿','Draft ready for review');
  return `<div class="ai-toolbar"><div><b>${t('AI 整理','AI organization')}</b><small data-ai-status title="${esc(detail)}">${esc(detail)}</small></div>
    <div class="actions">${button('ai-settings', t('AI 设置…','AI Settings…'))}${button(action, label, '', 'primary', disabled)}</div></div>`;
}

function aiProgressLabel(total) {
  const progress = `${aiStatus.done ?? 0} / ${aiStatus.total || total}`;
  return t(`AI 正在整理 ${progress} 个文件`, `Organizing ${progress} files with AI`);
}

function updateAiToolbarStatus() {
  const text = document.querySelector('[data-ai-status]');
  if (!text) return;
  const total = aiStatus.total || visibleRows().length;
  const detail = aiStatus.status === 'running'
    ? `${aiProviderLabel(aiStatus.provider || aiConfig.provider)} · ${aiProgressLabel(total)}`
    : aiStatus.error || aiProviderLabel(aiConfig.provider) + ' · ' + t(`${total} 个待处理文件`,`${total} files to review`);
  text.textContent = detail;
  text.title = detail;
}
