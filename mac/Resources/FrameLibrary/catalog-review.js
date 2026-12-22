'use strict';

function readClassificationTags(value) {
  return [...new Set(value.split(/[,，、]/u).map(tag => tag.trim()).filter(Boolean))];
}

(() => {
  const dialog = document.getElementById('catalogReview');
  const body = document.getElementById('catalogReviewBody');
  const meta = document.getElementById('catalogReviewMeta');
  const error = document.getElementById('catalogError');
  const submit = document.getElementById('catalogSubmit');
  const keep = document.getElementById('catalogKeep');
  const close = document.getElementById('catalogClose');
  const skip = document.getElementById('catalogSkip');
  let state = null;
  let busy = false;
  let timer;
  let dirty = false;
  let opening = 0;

  function statusError(message) {
    error.textContent = message || '';
    error.hidden = !message;
  }
  function selectionCount() {
    const rows = (state?.rows || []).filter(row => row.checked);
    const count = rows.reduce((n, row) => n + row.count, 0);
    submit.textContent = count ? t(`确认更新 ${count} 个文件`, `Update ${count} files`) : t('确认更新分类', 'Apply classification changes');
    submit.disabled = busy || (state?.status === 'review' && !count);
    skip.hidden = state?.status !== 'review' || count !== 0;
  }
  function fields(row) {
    return '<article class="catalog-entry" data-row="' + esc(row.id) + '">'
      + '<label class="entry-check"><input type="checkbox" data-field="checked" ' + (row.checked ? 'checked' : '') + '><strong>'
      + esc(row.title) + '</strong><small>' + t(`${row.count} 个文件`, `${row.count} files`) + '</small></label>'
      + '<p class="catalog-evidence">' + esc(row.reason) + '</p>'
      + '<div class="catalog-fields"><label>' + t('关联作品', 'Related work') + '<input data-field="work_title" maxlength="240" placeholder="'
      + t('独立作品可留空', 'Optional for standalone titles') + '" value="' + esc(row.work_title || '') + '"></label>'
      + '<label>' + t('标签', 'Tags') + '<input data-field="tags" placeholder="' + t('多个标签用逗号分隔', 'Separate tags with commas')
      + '" value="' + esc(row.tags.join(t('，', ', '))) + '"></label></div></article>';
  }
  function drawReview() {
    const phase = state?.status || 'loading';
    keep.hidden = phase !== 'review'; skip.hidden = true;
    submit.hidden = !['empty','complete','review','failed','interrupted'].includes(phase);
    body.replaceChildren();
    if (phase === 'review') {
      const count = state.rows.reduce((n,r) => n + r.count, 0);
      meta.textContent = state.provider + ' · ' + t(`${state.rows.length} 项建议，涉及 ${count} 个文件。确认后更新片库分类。`,
        `${state.rows.length} suggestions for ${count} files. Review before applying.`);
      const groups = new Map();
      for (const row of state.rows) {
        const bbc = row.tags.some(tag => tag.toUpperCase() === 'BBC') && row.tags.includes('纪录片');
        const label = bbc ? t('BBC 纪录片','BBC documentaries') : row.work_title || t('其他作品','Other works');
        if (!groups.has(label)) groups.set(label, []);
        groups.get(label).push(row);
      }
      body.innerHTML = [...groups].map(([title,rows],i) => '<details class="catalog-set"' + (i === 0 ? ' open' : '')
        + '><summary>' + esc(title) + ' · ' + t(`${rows.length} 项`, `${rows.length} suggestions`) + '</summary>' + rows.map(fields).join('') + '</details>').join('');
      selectionCount();
    } else if (phase === 'empty' || phase === 'complete') {
      meta.textContent = phase === 'empty'
        ? t('可为现有片库生成作品关联和标签建议，完成后由你审核。','Generate work associations and tags for review.')
        : t('本次分类审核已完成。','Classification review complete.');
      body.innerHTML = '<label>' + t('整理要求（可选）','Optional instructions')
        + '<input id="catalogInstructions" maxlength="2000" placeholder="' + t('例如：把同一部剧的配乐关联到正片','For example, associate a soundtrack with its series') + '"></label>';
      submit.textContent = t('生成分类建议','Generate suggestions'); submit.disabled = busy;
    } else if (phase === 'failed' || phase === 'interrupted') {
      meta.textContent = state.error || t('整理任务中断。','Classification was interrupted.'); submit.textContent = t('重试','Retry'); submit.disabled = busy;
    } else {
      meta.textContent = phase === 'loading' ? t('正在读取分类草稿…','Loading classification draft…')
        : t('正在生成分类建议… ','Generating suggestions… ') + (state.done || 0) + ' / ' + (state.total || '—');
    }
  }
  async function read() {
    const generation = opening;
    const value = await rpc('catalog_review_status');
    if (generation !== opening || !dialog.open) return;
    state = value; drawReview();
    if (['running','queued'].includes(value.status)) timer = setTimeout(() => read().catch(e => statusError(e.message)), 1200);
  }
  document.addEventListener('click', event => {
    if (!event.target.closest('[data-action="catalog-review"]') || dialog.open) return;
    opening++; dirty = false; state = null; statusError(''); drawReview(); dialog.showModal();
    read().catch(e => statusError(e.message));
  });
  body.addEventListener('input', event => {
    const input = event.target;
    const entry = input.closest('[data-row]');
    if (!entry || busy) return;
    const row = state.rows.find(r => r.id === entry.dataset.row);
    if (input.dataset.field === 'tags') row.tags = readClassificationTags(input.value);
    else if (input.dataset.field === 'work_title') row.work_title = input.value.trim() || null;
    else if (input.dataset.field === 'checked') row.checked = input.checked;
    dirty = true; selectionCount();
  });
  function payload() {
    return {task_id:state.task_id, revision:state.revision, rows:state.rows.map(({id, work_title, tags, checked}) => ({id, work_title, tags, checked}))};
  }
  function lock(value) {
    busy = value; skip.disabled = value; body.inert = value; close.disabled = value; keep.disabled = value; submit.disabled = value;
  }
  async function leave() {
    if (busy) return;
    lock(true);
    try {
      if (dirty) { await rpc('catalog_review_save', payload()); dirty = false; }
      opening++; clearTimeout(timer); dialog.close();
    } catch (e) { statusError(e.message); }
    finally { lock(false); if (dialog.open && state?.status === 'review') selectionCount(); }
  }
  skip.onclick = async () => {
    if (busy || state?.status !== 'review' || state.rows.some(row => row.checked)) return;
    lock(true);
    try {
      state = await rpc('catalog_review_skip', {task_id: state.task_id, revision: state.revision, skip: true});
      dirty = false; dialog.close(); notice(t('已跳过其余分类建议','Remaining suggestions skipped'));
    } catch (e) { statusError(e.message); }
    finally { lock(false); }
  };
  close.onclick = leave; keep.onclick = leave;
  dialog.addEventListener('cancel', e => { e.preventDefault(); leave(); });
  document.getElementById('catalogReviewForm').onsubmit = async e => {
    e.preventDefault(); if (busy || !state) return;
    const previous = state.status;
    lock(true); statusError('');
    try {
      if (previous === 'review') {
        state = await rpc('catalog_review_apply', {...payload(), approved:true}); dirty = false;
        if (state.error) statusError(state.error);
        await refresh();
        if (state.status === 'complete') {
          dialog.close(); notice(t('已更新作品关联和标签','Work associations and tags updated')); return;
        }
      } else if (previous === 'empty' || previous === 'complete') {
        state = await rpc('catalog_review_start', {instructions:document.getElementById('catalogInstructions').value});
      } else {
        state = await rpc('catalog_review_retry');
      }
      drawReview();
      if (state.status === 'running' || state.status === 'queued') await read();
    } catch (err) { statusError(err.message); }
    finally { lock(false); if (state.status === 'review') selectionCount(); }
  };
})();
