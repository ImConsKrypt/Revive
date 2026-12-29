// Offline pipeline preparation and cache management (src/commands/warmup.rs).

import { language, t, tb } from '../js/i18n.js';

const STEPS = [
  'Reads the pipelines recorded while you played.',
  'Reuses matching files and builds the rest for this graphics card and driver.',
  'Saves the results for future starts. The game still loads them when you play.',
];

const PREP = {
  idle: ['Prepare before you play', ''],
  running: ['Preparing pipelines', ''],
  done: ['Preparation finished', 'ok'],
  error: ['Preparation failed', 'err'],
  cancelled: ['Preparation cancelled', 'warn'],
};
const PLAY_HINT = 'Stay on this page to start the game when preparation finishes.';

// Use only observed advances. The first report can include thousands of skipped jobs.
// A restart, a stall or a new total invalidates the recent pace.
export function remainingSeconds(samples, p, now) {
  const last = samples.at(-1);
  if (!p?.active || !(p.total > p.done)) {
    samples.length = 0;
    return null;
  }
  if (last && (p.total !== last.total || p.done < last.done || now - last.at > 5000)) samples.length = 0;
  if (samples.at(-1)?.done !== p.done) samples.push({ done: p.done, total: p.total, at: now });
  while (samples.length > 1 && samples[0].at < now - 8000) samples.shift();
  if (samples.length < 3) return null;
  const from = samples[0];
  const elapsed = samples.at(-1).at - from.at;
  if (elapsed < 1500) return null;
  return Math.max(1, Math.round((p.total - p.done) * elapsed / (p.done - from.done) / 1000));
}

function progress(api, p, seconds) {
  const { esc } = api.ui;
  const total = Math.max(0, p.total || 0);
  const done = Math.min(total, Math.max(0, p.done || 0));
  const count = t('{done} of {total} processed', { done: done.toLocaleString(language()), total: total.toLocaleString(language()) });
  if (!p.active) return total && p.phase !== 'done' ? `<div class="prep-count">${esc(count)}</div>` : '';
  const label = `role="progressbar" aria-label="${esc(t('Preparing pipelines'))}"`;
  if (!total) return `<div class="prep-bar indet" data-key="prep-scan" ${label}><i class="ambient"></i></div>`;
  const pct = Math.floor(done * 100 / total);
  const eta = !seconds ? '' : seconds < 60 ? t('About {n} s left', { n: seconds }) : t('About {n} min left', { n: Math.round(seconds / 60) });
  const text = [count, `${pct}%`, eta].filter(Boolean).join(' · ');
  return `<div class="prep-bar" data-key="prep-bar" ${label} aria-valuemin="0" aria-valuemax="${total}" aria-valuenow="${done}" aria-valuetext="${esc(text)}">
      <i style="transform:scaleX(${done / total})"></i></div>
    <div class="prep-count" data-key="prep-count" aria-hidden="true"><span>${esc(count)}</span>
      ${eta ? `<span class="prep-eta">${api.icon('clock', 14)}${esc(eta)}</span>` : ''}<b>${pct}%</b></div>`;
}

function scopePicker(ui, drawnOnly, disabled) {
  const options = [{ v: 'full', label: t('Full') }, { v: 'drawn', label: t('Drawn only') }];
  const detail = drawnOnly ? 'Compute pipelines, previously drawn graphics pipelines and their quad variants.' : 'All recorded graphics and compute pipelines.';
  return `<div class="prep-scope" data-key="prep-scope">
    ${ui.seg('prep-scope', drawnOnly ? 'drawn' : 'full', options, { disabled, aria: t('Pipelines to prepare') })}
    <span class="muted">${ui.esc(t(detail))}</span></div>`;
}

function duration(ms) {
  if (!Number.isSafeInteger(ms) || ms <= 0) return '';
  if (ms < 1000) return t('{n} ms', { n: ms });
  if (ms < 60000) return t('{n} s', { n: (ms / 1000).toLocaleString(language(), { maximumFractionDigits: 1 }) });
  const seconds = Math.round(ms / 1000);
  return t('{m} min {s} s', { m: Math.floor(seconds / 60).toLocaleString(language()), s: seconds % 60 });
}

// These are operations within one preparation. Neither group is a share of the jobs processed.
function prepResults({ esc }, stats) {
  if (!stats) return '';
  const valid = (n) => Number.isSafeInteger(n) && n >= 0;
  const group = (title, items) => {
    const counts = items.filter(([, n]) => valid(n));
    if (!counts.some(([, n]) => n > 0)) return '';
    const rows = counts.map(([label, n]) => `<div><dt>${esc(t(label))}</dt><dd>${esc(n.toLocaleString(language()))}</dd></div>`);
    return `<div class="prep-group"><h3>${esc(t(title))}</h3><dl>${rows.join('')}</dl></div>`;
  };
  const pipelines = [['Loaded from cache', stats.loaded], ['Built from scratch', stats.made], ['Already on disk', stats.passed || null]];
  const reused = valid(stats.link_hits) && valid(stats.link_shared) ? stats.link_hits + stats.link_shared : null;
  const links = [['Reused', reused || null], ['Translation attempts', stats.link_misses || null]];
  const body = group('Pipeline operations', pipelines) + group('Linked shader stages', links);
  return body ? `<div class="prep-results selectable" lang="${language()}" data-key="prep-results">${body}</div>` : '';
}

function prepCard(api, v, { pending, drawnOnly, seconds, playJob }) {
  const { ui } = api;
  const p = v.prep;
  if (!p) return '';
  const empty = !v.filled && !v.running && !v.copying && !p.active;
  const phase = p.active ? 'running' : !empty && p.phase !== 'running' && Object.hasOwn(PREP, p.phase) ? p.phase : 'idle';
  const [heading, tone] = PREP[phase];
  const canChoose = typeof p.drawn_only === 'boolean' && !empty;
  const canPlayAfter = canChoose && Number.isSafeInteger(p.job_id);
  const stopping = p.active && pending === 'cancel';
  const title = stopping ? 'Cancelling…' : empty ? 'No recorded pipelines yet' : heading;
  const blocked = p.active || empty ? '' : v.running ? 'Close the game first.'
    : v.copying ? 'Wait for the copy to finish first.'
      : p.available ? ''
        : p.blocked || 'Preparation is not available right now.';
  const idleMessage = canPlayAfter ? 'Prepare now builds pipelines without starting the game.'
    : 'Builds the pipelines ReVIve already knows, without starting the game.';
  let message = p.message || blocked || idleMessage;
  if (empty) message = v.custom ? 'Play once to record pipelines in your custom folder.' : 'Import an earlier cache or play once to record pipelines.';
  else if (stopping) message = 'Waiting for work already in progress to finish.';
  else if (p.active) {
    if (p.total && p.done >= p.total) message = 'Finishing preparation…';
    else if (!playJob && (!p.message || p.message === 'Preparing pipelines…')) message = 'Keep the launcher open. You can use other pages while preparation runs.';
  }
  const hint = playJob ? `<div class="sub prep-hint">${ui.esc(t(PLAY_HINT))}</div>` : '';
  // Keep the original Prepare / Cancel button in place for keyboard users.
  const action = { cls: 'prep-btn', data: { key: 'prep-action' } };
  let buttons;
  if (empty) {
    buttons = ui.btn(t('Open Play'), { act: 'open-play' }) + (v.custom ? '' : ui.btn(t('Import cache'), { act: 'show-import', kind: 'primary', icon: 'folder' }));
  } else if (p.active) {
    buttons = ui.btn(t(stopping ? 'Cancelling…' : 'Cancel'), { ...action, act: 'cancel-prep', kind: 'danger' });
  } else {
    const startingPlay = pending === 'start-play' || pending === 'play';
    buttons = ui.btn(t(pending === 'start' ? 'Starting…' : phase === 'idle' ? 'Prepare now' : 'Prepare again'), {
      ...action, act: 'prepare', kind: 'primary', disabled: !!blocked || startingPlay, title: tb(blocked) || null,
    });
    if (canPlayAfter) buttons += ui.btn(t(startingPlay ? 'Starting…' : 'Prepare and play'), {
      act: 'prepare-play', cls: 'prep-btn', icon: 'play', data: { key: 'prep-play' },
      disabled: !!blocked || pending === 'start' || pending === 'play', title: tb(blocked) || t(PLAY_HINT),
    });
  }
  const why = blocked && blocked !== message ? `<div class="sub">${ui.esc(tb(blocked))}</div>` : '';
  const result = canChoose && !p.active && phase !== 'idle' ? t(p.drawn_only ? 'Drawn only' : 'Full') + ' · ' : '';
  const icon = phase === 'done' ? 'check' : phase === 'error' ? 'warn' : 'bolt';
  const stats = phase === 'done' && !pending && !v.running ? p.stats : null;
  const elapsed = duration(stats?.elapsed_ms);
  const time = elapsed ? `<span class="prep-time" lang="${language()}">${api.icon('clock', 14)}${ui.esc(elapsed)}</span>` : '';
  const checkpointNote = p.active && v.cache_ready
    ? `<div class="prep-checkpoint" data-key="prep-checkpoint">${api.icon('check', 14)}<span>${ui.esc(t('Incremental checkpoints active — safe to resume if interrupted.'))}</span></div>`
    : (phase === 'cancelled' || phase === 'error') && v.cache_ready?.compiled_blobs > 0
      ? `<div class="prep-checkpoint ok" data-key="prep-checkpoint">${api.icon('check', 14)}<span>${ui.esc(t('Checkpointed progress ({n} blobs) stays saved on disk. Prepare again to resume.', { n: v.cache_ready.compiled_blobs.toLocaleString(language()) }))}</span></div>`
      : '';
  // Only announce stage changes, leaving rapidly changing counts on the progress bar.
  return ui.card(`<div class="prep-head" data-key="prep-head"><div class="icon-tile ${tone}">${api.icon(icon, 18)}</div>
      <div class="grow"><div role="status" data-key="prep-status"><h2 class="h2 prep-title ${tone}">${ui.esc(t(title))}${time}</h2>
        <div class="sub selectable">${ui.esc(result + tb(message))}</div>${hint}</div>${why}</div>
      <div class="hstack">${buttons}${phase === 'error' ? ui.link(t('Tools'), { act: 'open-tools' }) : ''}</div></div>
    ${prepResults(ui, stats)}
    ${canChoose ? scopePicker(ui, drawnOnly, !!pending || p.active) : ''}
    ${phase === 'idle' ? '' : progress(api, p, stopping ? null : seconds)}
    ${checkpointNote}`, { accent: true, key: 'prep' });
}

function statusCard(api, v, counted) {
  const { ui } = api;
  const s = v.stats;
  // Counted up once (fx.countUp); later renders carry data-counted so they do not count again.
  const fig = (value, what, count = true) => {
    const c = count ? ` data-count="${ui.esc(value)}"${counted ? ` data-counted="${ui.esc(value)}"` : ''}` : '';
    return `<div class="fig"><div class="fig-v"${c}>${ui.esc(value)}</div><div class="fig-k">${ui.esc(what)}</div></div>`;
  };
  const figures = s
    ? fig(String(s.pipeline_files), 'pipeline files') + fig(String(s.shader_files), 'shader files') + fig(s.size_text, 'cache size')
    : `<div class="fig"><div class="fig-v counting">Counting…</div><div class="fig-k">the cache</div></div>`;
  const blobsFig = v.cache_ready?.compiled_blobs > 0
    ? fig(v.cache_ready.compiled_blobs.toLocaleString(language()), t('Compiled blobs'), false)
    : '';
  const last = v.last_run
    ? fig(v.last_run.ago, v.last_run.crashed ? `last run · ${v.last_run.end}` : 'last run', false)
    : fig('Not yet', 'last run', false);
  const built = v.built ? fig(v.built, 'pipeline folder changed', false) : '';
  const seedNotice = !v.running && !v.prep?.active && v.seeds?.new_pipelines > 0
    ? `<div class="wu-seed-note" data-key="wu-seeds">${api.icon('bolt', 14)}<span>${ui.esc(t('{n} new pipelines captured in your last session — prepare now to compile them.', { n: v.seeds.new_pipelines.toLocaleString(language()) }))}</span></div>`
    : '';
  // The runtime reports no exact share: a bar that moves while the game builds.
  const bar = v.running && !v.filled
    ? '<div class="wu-bar" data-key="bar" role="progressbar" aria-label="Building pipelines in the game"><i></i></div>'
    : '';
  const showGameState = !v.prep || v.running;
  const tone = showGameState ? v.tone : v.filled ? 'ok' : 'warn';
  const path = v.custom ? v.pipeline_dir : v.cache_dir;
  return ui.card(`<div class="wu-state ${tone}" data-key="state">
      <span class="sq"></span><div class="grow"><div class="h2">${ui.esc(showGameState ? tb(v.state) : t('Graphics cache'))}</div>
      ${showGameState ? `<div class="sub">${ui.esc(tb(v.sub))}</div>` : ''}</div>
      ${v.filled ? ui.badge(t('Cache found'), 'green') : ui.badge(t(v.running ? 'Building' : 'First start'), 'yellow')}</div>
    ${bar}
    ${seedNotice}
    ${v.custom ? '<p class="muted">Using a custom pipeline folder. File counts cover the default cache.</p>' : ''}
    <div class="figs" data-key="figs">${figures}${blobsFig}${last}${built}</div>
    <div class="hstack folder-line" data-key="folder">${ui.btn(t('Open cache folder'), { act: 'open-cache', icon: 'folder' })}
      <span class="faint mono path selectable" title="${ui.esc(path)}">${ui.esc(path)}</span></div>`, { key: 'status' });
}

function explainCards(api) {
  const { ui } = api;
  const steps = STEPS.map((t, i) => `<li><span class="n">${i + 1}</span><span>${ui.esc(t)}</span></li>`).join('');
  return `<div class="grid2 collapse" data-key="explain">
    ${ui.card(`${ui.cardHead('What it does', null, 'flame')}<ol class="steps">${steps}</ol>`, { key: 'what' })}
    ${ui.card(`${ui.cardHead('When to prepare again', null, 'history')}
      <p class="lilac para">Run warm-up again after changing your graphics card, driver, shader settings or ReVIve version. A large recording can take several minutes.</p>
      <p class="muted para">New areas and effects can still stutter the first time you see them.</p>`, { key: 'when' })}
  </div>`;
}

function copyBlock(api, c) {
  const { ui } = api;
  if (!c) return '';
  const pct = Math.round((c.fraction || 0) * 100);
  return `<div class="copy" data-key="copy">
    <div class="copy-bar${c.counting ? ' indet ambient' : ''}"><i style="width:${c.counting ? 35 : pct}%"></i><span>${ui.esc(c.text)}</span></div>
    <div class="hstack">${c.done ? '' : ui.btn('Cancel', { act: 'cancel-copy', kind: 'danger sm' })}<span class="faint mono path">${ui.esc(c.current)}</span></div></div>`;
}

function toolsFold(api, v, open) {
  const { ui } = api;
  // The cache is being written: nothing else may change it.
  const busy = v.prep?.active ? 'Wait for the preparation to finish, or cancel it.' : '';
  const rebuild = `<div class="tool" data-key="rebuild">
    <div class="h3">Clear the graphics cache</div>
    <p class="muted para">Use this only to recover from a broken cache. It deletes the pipeline recording and compiled shaders. Play again or import a cache to replace the recording. Saves, settings and the streaming cache stay in place.</p>
    ${ui.btn(t('Clear graphics cache…'), { act: 'rebuild', disabled: !!busy || !v.rebuild.can, title: busy || (v.rebuild.can ? 'Asks once more before anything is deleted.' : v.rebuild.why_not) })}</div>`;
  const im = v.import;
  const check = im.folder || im.check.ok
    ? `<div class="check ${im.check.ok ? 'ok' : 'warn'}">${api.icon(im.check.ok ? 'check' : 'warn', 14)}<span>${ui.esc(im.check.text)}</span></div>`
    : '';
  const problem = im.problem ? `<div class="check err">${api.icon('cross', 14)}<span>${ui.esc(im.problem)}</span></div>` : '';
  const rec = !v.custom && !v.filled && im.check.ok && !im.problem ? im.recording : null;
  const quick = rec?.files > 0 && rec.bytes > 0;
  const notice = quick ? `<div class="recording-note" data-key="recording-note" role="status">
    <strong>${ui.esc(t('Recording found'))} · ${ui.esc(t('{n} files', { n: rec.files }))} · ${ui.esc(rec.size_text)}</strong>
    <div class="muted">${ui.esc(t('Skip the old driver cache. After import, choose Prepare now to build for this PC.'))}</div></div>`
    : rec?.reason ? `<p class="muted para">${ui.esc(tb(rec.reason))}</p>` : '';
  const imp = `<div class="tool" data-key="import">
    <div class="h3">${ui.esc(t('Import an existing cache'))}</div>
    <p class="muted para">${ui.esc(t('Choose an earlier install you trust. A full import replaces matching cache files.'))}</p>
    <label class="muted lbl" for="wu-install">Earlier install (the folder with bin\\ and data\\)</label>
    <div class="pick"><input id="wu-install" class="field" spellcheck="false" placeholder="pick its folder with Browse, or paste its path" value="${ui.esc(im.folder)}">${ui.btn('Browse…', { act: 'browse' })}</div>
    ${check}${problem}${notice}
    <div class="hstack go">
      ${quick ? ui.btn(t('Import recording only'), { act: 'import-recording', kind: 'primary', disabled: !!busy || !im.can || v.running || v.copying }) : ''}
      ${ui.btn(t('Import full cache…'), { act: 'import', kind: quick ? '' : 'primary', disabled: !!busy || !im.can, title: busy || (im.can ? `Copies its cache\\ into ${im.into}` : 'Pick an earlier install that has a cache folder, and close the game.') })}</div>
    ${copyBlock(api, v.copy)}</div>`;
  const head = `<div class="grow"><div class="h3">Fix or import the cache</div><div class="sub">Bring a cache from an earlier install or clear a broken cache</div></div>`;
  return `<div class="glass card fold-card" data-key="tools">${ui.fold('cache-tools', head, `${imp}<hr class="divider">${rebuild}`, open)}</div>`;
}

function html(api, v, open, counted, prepState) {
  const { ui } = api;
  return `<div class="page-head" data-key="head"><div><h1 class="h1">${ui.esc(t('Warm-up'))}</h1>
      <div class="sub">Prepare recorded pipelines for this PC to reduce stutter while you play.</div></div></div>
    ${prepCard(api, v, prepState)}
    ${statusCard(api, v, counted)}
    ${toolsFold(api, v, open)}
    ${explainCards(api)}`;
}

export function mount(el, api) {
  let view = null;
  let open = false; // the fold, opened by hand or while a copy runs
  let counted = false; // the figures were shown (and counted up) once
  // Only the mount that requested this particular job may follow it with Play.
  const prepState = { pending: '', drawnOnly: false, seconds: null, playJob: 0 };
  let mounted = true;
  const live = () => mounted && el.isConnected && !el.closest('#page.leave');
  const samples = [];
  let asked = 0; // requests are numbered: an answer older than the one shown is not drawn
  let shown = 0;
  const paint = () => {
    if (!view || !live()) return;
    const focusCancel = view.prep?.active && document.activeElement === el.querySelector('[data-act="prepare-play"]');
    api.render(el, html(api, view, open, counted, prepState));
    if (focusCancel) el.querySelector('[data-act="cancel-prep"]')?.focus({ preventScroll: true });
  };
  const draw = (v, n) => {
    if (!live() || !v || n < shown || (prepState.playJob && n < asked)) return false;
    shown = n;
    const jobId = prepState.playJob;
    const sameJob = jobId && v.prep?.job_id === jobId && v.prep.drawn_only === prepState.drawnOnly
      && v.filled && !v.running && !v.copying && v.pipeline_dir === view.pipeline_dir;
    if (!sameJob || !v.prep.active || v.prep.phase !== 'running') prepState.playJob = 0;
    if (!v.prep?.active && prepState.pending === 'cancel') prepState.pending = '';
    if (!view || v.prep?.active || v.prep?.phase !== view.prep?.phase) prepState.drawnOnly = !!v.prep?.drawn_only;
    prepState.seconds = remainingSeconds(samples, v.prep, performance.now());
    if ((v.copying && !view?.copying) || (!view && !v.filled && !v.running && !v.custom)) open = true;
    view = v;
    if (sameJob && v.prep.active === false && v.prep.phase === 'done' && v.prep.available) {
      // The one-time request is already consumed, even if the command fails or another wake arrives.
      prep('play', 'play_prepared', { jobId });
    } else paint();
    if (v.stats) counted = true;
    return true;
  };
  const load = async () => {
    // Let the start response establish ownership before processing progress wakes.
    if (!live() || prepState.pending === 'start-play') return;
    const n = ++asked;
    draw(await api.invoke('warmup_view'), n);
  };
  // A refresh may have been drawn meanwhile (the folder dialog stays open for long): read again then.
  const act = async (cmd, args) => {
    const n = ++asked;
    try { if (!draw(await api.call(cmd, args), n)) await load(); } catch { await load(); }
  };
  const prep = async (what, cmd, args) => {
    if (!live() || prepState.pending) return;
    const previousId = view.prep?.job_id;
    prepState.playJob = 0; // A cancel request wins even if the child has just finished.
    prepState.pending = what;
    paint();
    const n = ++asked;
    shown = n; // A pre-click refresh must not replace the pending action.
    try {
      const v = await api.call(cmd, args);
      if (!live()) return;
      if (what !== 'cancel') prepState.pending = '';
      // A refused start can return a view of another job, including a previous success.
      if (what === 'start-play' && n >= shown && Number.isSafeInteger(v?.play_job_id) && v.play_job_id > previousId) {
        prepState.playJob = v.play_job_id;
      }
      if (!draw(v, n)) { paint(); await load(); }
    } catch {
      prepState.playJob = 0;
      prepState.pending = '';
      paint();
      await load();
    }
  };

  // The moving bar costs a little drawing: it moves only while the window is in front.
  const sync = () => el.classList.toggle('wu-still', !(document.hasFocus() && !document.hidden));
  window.addEventListener('focus', sync);
  window.addEventListener('blur', sync);
  document.addEventListener('visibilitychange', sync);
  sync();

  // Counting the figures and preparing run on threads that wake the page; read again meanwhile, just in case.
  let timer = setInterval(() => { if (view && (!view.stats || view.prep?.active)) load(); }, 2000);

  el.addEventListener('click', async (e) => {
    const b = e.target.closest('[data-act]');
    if (!b || !el.contains(b) || b.disabled) return;
    switch (b.dataset.act) {
      case 'open-play': api.go('play'); break;
      case 'open-tools': api.go('tools', { tab: 'fix' }); break;
      case 'show-import': {
        open = true;
        api.ui.setFold(el.querySelector('.fold'), true);
        el.querySelector('#wu-install').focus({ preventScroll: true });
        el.querySelector('[data-key="tools"]').scrollIntoView({ block: 'start', behavior: api.fx.live() ? 'smooth' : 'auto' });
        break;
      }
      case 'fold': {
        open = !open;
        api.ui.setFold(b.closest('.fold'), open);
        break;
      }
      case 'open-cache': api.invoke('warmup_open_cache').catch((err) => api.toast(String(err), 'err')); break;
      case 'rebuild': {
        const ok = await api.confirm({
          title: 'Clear the graphics cache?',
          text: 'This permanently deletes the pipeline recording and compiled shaders. Play again or import a cache before preparing pipelines.',
          yes: 'Clear graphics cache', danger: true,
        });
        if (ok && !view?.prep?.active) act('warmup_rebuild');
        break;
      }
      case 'prepare': {
        const choose = typeof view.prep?.drawn_only === 'boolean';
        prep('start', 'prepare_pipelines', choose ? { drawnOnly: prepState.drawnOnly } : undefined);
        break;
      }
      case 'prepare-play': prep('start-play', 'prepare_pipelines', { drawnOnly: prepState.drawnOnly, playAfter: true }); break;
      case 'cancel-prep': prep('cancel', 'cancel_preparation'); break;
      case 'browse': act('warmup_pick_install'); break;
      case 'import-recording': {
        const path = view.import.folder;
        if (path && path === el.querySelector('#wu-install').value.trim()) act('warmup_import_recording', { path });
        break;
      }
      case 'import': {
        const { folder, into } = view.import;
        if (folder !== el.querySelector('#wu-install').value.trim()) break;
        const ok = await api.confirm({
          title: t('Import the full cache?'),
          text: t('Matching files in {path} will be replaced. Prepare again after importing.', { path: into }),
          yes: t('Import full cache'), danger: true,
        });
        if (ok && live() && view.import.can && view.import.folder === folder && view.import.into === into) {
          act('warmup_import', { path: folder, destination: into });
        }
        break;
      }
      case 'cancel-copy': act('warmup_cancel_copy'); break;
    }
  });
  el.addEventListener('ui-change', ({ detail }) => {
    if (detail.name !== 'prep-scope' || view?.prep?.active || prepState.pending) return;
    prepState.drawnOnly = detail.value === 'drawn';
    paint();
  });
  el.addEventListener('change', (e) => {
    if (e.target.id === 'wu-install') act('warmup_set_install', { path: e.target.value });
  });
  el.addEventListener('keydown', (e) => {
    if (e.target.id === 'wu-install' && e.key === 'Enter') e.target.blur();
  });

  load();
  return {
    refresh: load,
    unmount() {
      mounted = false;
      prepState.playJob = 0;
      clearInterval(timer);
      timer = 0;
      window.removeEventListener('focus', sync);
      window.removeEventListener('blur', sync);
      document.removeEventListener('visibilitychange', sync);
    },
  };
}
