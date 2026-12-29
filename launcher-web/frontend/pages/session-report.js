// Play page. Only the selected local session is read. No paths or raw log text in the UI.
import { t, language } from '../js/i18n.js';
import { esc, card, btn, select } from '../js/ui.js';

function sessionLabel(started) {
  return new Date(started * 1000).toLocaleString(language(), {
    month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit',
  });
}

function conditions(p) {
  const size = (v) => v.replace('x', ' × ');
  const info = [];
  if (p.series) info.push(`Series ${p.series}`);
  if (p.render && p.upscale) {
    const sizes = [p.render, p.upscale];
    if (p.output && p.output !== p.upscale) sizes.push(p.output);
    info.push(p.render === p.upscale && p.upscale === p.output
      ? t('Native {size}', { size: size(p.render) })
      : sizes.filter((s, i) => s !== sizes[i - 1]).map(size).join(' → '));
  } else if (p.output) info.push(t('Output {size}', { size: size(p.output) }));
  if (p.ray_tracing != null) info.push(t(p.ray_tracing ? 'RT on' : 'RT off'));
  if (p.frame_generation != null) info.push(t(p.frame_generation ? 'Frame generation used' : 'Frame generation off'));
  if (p.target_fps) info.push(t('{n} FPS cap', { n: p.target_fps }));
  return info.join(' · ');
}

function sparkline(p) {
  const values = p.trend;
  if (values.length < 2) return '';
  const max = Math.max(66, ...values);
  const x = (i) => 3 + i * 314 / (values.length - 1);
  const y = (v) => 69 - v / max * 66;
  const points = values.map((v, i) => `${x(i).toFixed(2)},${y(v).toFixed(2)}`).join(' ');
  const guide = y(60);
  const caption = t('Last {n} reports', { n: values.length });
  const series = values.map(v => v.toFixed(1)).join(', ');
  return `<div class="report-plot">
    <div><span>${esc(caption)}</span><span class="report-target">60 FPS</span></div>
    <svg viewBox="0 0 320 72" preserveAspectRatio="none" role="img" aria-label="${esc(caption)} · FPS · ${series}">
      <defs><linearGradient id="session-fill" x1="0" x2="0" y1="0" y2="1">
        <stop stop-color="currentColor" stop-opacity=".28"/><stop offset="1" stop-color="currentColor" stop-opacity="0"/>
      </linearGradient></defs>
      <path d="M3 69 L${points} L317 69Z" fill="url(#session-fill)"/>
      <path class="report-guide" d="M0 ${guide} H320" stroke-dasharray="4 4"/>
      <polyline stroke="currentColor" fill="none" stroke-width="2" stroke-linejoin="round" stroke-linecap="round" points="${points}"/>
      ${values.map((fps, i) => `<rect x="${x(i) - 157 / (values.length - 1)}" width="${314 / (values.length - 1)}" height="72" fill="transparent"><title>${fps.toFixed(1)} FPS</title></rect>`).join('')}
    </svg>
  </div>`;
}

function frameBudget(p) {
  // Only the budget follows a lower recorded cap. The plot and report share stay at 60 FPS.
  const cap = p.target_fps;
  const fps = Number.isInteger(cap) && cap > 0 && cap < 60 ? cap : 60;
  const budget = 1000 / fps;
  // Logged percentiles have one decimal place. Don't flag 16.7 as a miss.
  const tenths = Math.round((p.p95_ms - budget) * 10);
  const n = (Math.abs(tenths) / 10).toLocaleString(language(), { minimumFractionDigits: 1 });
  const note = tenths > 0 ? t('Median P95 across reports is {n} ms over budget', { n })
    : tenths < 0 ? t('Median P95 across reports is {n} ms under budget', { n })
      : t('Median P95 across reports is close to budget');
  const label = t('{fps} FPS budget · {n} ms per frame', {
    fps, n: budget.toLocaleString(language(), { maximumFractionDigits: 2 }),
  });
  return `<div class="report-budget"><span>${esc(label)}</span>
    <strong class="${tenths > 0 ? 'warn' : ''}">${esc(note)}</strong>
    ${p.frame_generation ? `<span class="muted">${esc(t('Timings include only frames rendered by the game.'))}</span>` : ''}
  </div>`;
}

function loadSummary(p) {
  const values = [];
  if (Number.isFinite(p.mean_draws)) values.push(t('{n} draws/frame', { n: Math.round(p.mean_draws).toLocaleString(language()) }));
  if (Number.isFinite(p.median_busy_pct)) values.push(t('GPU queues active ≈ {n}%', { n: Math.round(p.median_busy_pct) }));
  if (Number.isFinite(p.peak_local_mib)) values.push(t('Peak VRAM {n} GiB', { n: (p.peak_local_mib / 1024).toFixed(2) }));
  if (Number.isFinite(p.peak_budget_pct)) values.push(t('Peak budget use {n}%', { n: Math.round(p.peak_budget_pct) }));
  if (Number.isFinite(p.slow_reports)) values.push(t('Reports with a 50 ms frame or longer · {n}/{total}', { n: p.slow_reports, total: p.samples }));
  return values.length ? `<div class="report-load">${values.map(v => `<span>${esc(v)}</span>`).join('')}</div>` : '';
}

// Pin one immutable snapshot without reading all the other logs. Compare only
// the recorded initial conditions. A similar draw count can't identify a scene.
function comparison(p, pin, pinned) {
  if (!pin) return '';
  const ref = pin.data;
  const keys = ['series', 'render', 'upscale', 'output', 'frame_generation', 'ray_tracing', 'target_fps'];
  const differs = keys.some(k => ref[k] != null && p[k] != null && ref[k] !== p[k]);
  const unknown = keys.some(k => ref[k] == null || p[k] == null);
  const note = pinned ? 'Choose another session to compare it with this one.'
    : differs ? 'Settings differ. Compare the numbers with care.'
      : unknown ? 'Some settings are unknown. Check the original logs.'
        : 'Shown settings match. Scenes and cache state may differ.';
  const signed = (value, units, digits = 1) => {
    const n = Number(value.toFixed(digits));
    return `${n > 0 ? '+' : ''}${n.toFixed(digits)} ${units}`;
  };
  const diff = [signed(p.avg_fps - ref.avg_fps, 'FPS'), signed(p.p95_ms - ref.p95_ms, 'ms P95')];
  if (p.peak_local_mib != null && ref.peak_local_mib != null) {
    diff.push(signed((p.peak_local_mib - ref.peak_local_mib) / 1024, 'GiB VRAM', 2));
  }
  return `<div class="report-compare" role="status" data-key="report-compare">
    <div><b>${esc(t('Reference · {date}', { date: sessionLabel(pin.started) }))}</b>
      <span class="sub">${esc([conditions(ref), t('{n} gameplay reports', { n: ref.samples })].filter(Boolean).join(' · '))}</span></div>
    ${pinned ? '' : `<strong>${esc(diff.join(' · '))}</strong>`}
    <span class="${!pinned && (differs || unknown) ? 'warn' : ''}">${esc(t(note))}</span>
  </div>`;
}

function details(p, pin, pinned) {
  const figure = (label, value, units, tip) => `<div class="report-figure" title="${esc(t(tip))}" role="group" aria-label="${esc(t(tip))}">
    <span>${esc(t(label))}</span><b>${esc(value)}<small>${esc(units)}</small></b></div>`;
  const showWarm = p.uncached > 0;
  const cache = [];
  if (p.uncached != null) cache.push(t('{n} compiled at startup', { n: p.uncached.toLocaleString(language()) }));
  if (p.pipeline_wait_ms != null) cache.push(t('{n} s pipeline wait', { n: (p.pipeline_wait_ms / 1000).toFixed(1) }));
  const detail = [
    t('{n} gameplay reports', { n: p.samples }),
    ...cache,
  ].join(' · ');
  return `<div class="report-body">
    <div class="report-figures">
      ${figure('Average', p.avg_fps.toFixed(1), 'FPS', 'Mean game FPS across reports with at least 3,000 draws per frame.')}
      ${figure('≥ 59.5 FPS', p.at_target_percent === 100 ? 100 : Math.min(99, Math.round(p.at_target_percent)), '%', 'Share of reports at 59.5 FPS or higher, using 60 FPS as the reference.')}
      ${figure('Typical P95', p.p95_ms.toFixed(1), 'ms', 'Median of the individual reports’ 95th-percentile frame times.')}
      ${figure('Longest frame', p.worst_ms.toFixed(1), 'ms', 'Longest interval in these reports, including scene transitions.')}
    </div>
    ${sparkline(p)}
  </div>
  ${frameBudget(p)}
  ${loadSummary(p)}
  ${comparison(p, pin, pinned)}
  <div class="report-foot">
    <div class="grow">
      <div>${esc(detail)}</div>
      <div class="sub">${esc(t('Approximate gameplay filter · 3,000+ draws per frame. Settings reflect the start of the session.'))}</div>
    </div>
    ${showWarm ? btn(t('Warm-up'), { act: 'warmup', icon: 'bolt', kind: 'sm' }) : ''}
    ${btn(t('Quick setup'), { act: 'setup', icon: 'sliders', kind: 'sm' })}
  </div>`;
}

export function sessionReport(api) {
  let el = null;
  let runs = [];
  let locale;
  let chosen = null;
  let pin = null;
  let active = null;
  const cache = new Map();

  function paint() {
    if (!el || !runs.length) return;
    const run = runs.find(r => r.started === chosen) ?? runs[0];
    const key = `${run.started}/${run.modified}`;
    chosen = run.started;
    active = key;
    if (!cache.has(key)) {
      // Repeated shell refreshes must not start additional reads.
      const entry = { loading: true };
      cache.set(key, entry);
      api.invoke('run_performance', { started: run.started })
        .then(p => { entry.data = p; })
        .catch(() => { entry.failed = true; })
        .finally(() => {
          entry.loading = false;
          if (el && active === key) paint();
        });
    }
    const { loading, data, failed } = cache.get(key);
    const opts = runs.map(r => ({ v: String(r.started), label: sessionLabel(r.started) }));
    const choice = opts.length === 1 ? `<span class="sub">${esc(opts[0].label)}</span>`
      : select('report-session', run.started, opts, { aria: t('Choose a session') });
    const status = loading ? t('Reading performance data…')
      : failed ? t('Could not read the session report.') : t('No gameplay timings were recorded. Try another session.');
    const body = `<div class="report-head">
      <div class="grow"><div class="h2">${esc(t('Session performance'))}</div>
      ${data ? `<div class="sub">${esc(conditions(data))}</div>` : ''}</div>
      ${pin || (data && runs.length > 1)
        ? btn(t(pin ? 'Clear reference' : 'Set as reference'), { act: 'report-pin', kind: 'sm' }) : ''}
      ${choice}
    </div>
    ${data ? details(data, pin, pin?.key === key) : `<div class="report-status" role="status">${esc(status)}
      ${failed ? btn(t('Try again'), { act: 'retry-report', kind: 'sm' }) : ''}</div>`}`;
    api.render(el, card(body, { key: 'session' }));
  }
  return {
    show(node, sessions = []) {
      if (node && node === el && language() === locale && runs.length === sessions.length
          && runs.every((r, i) => r.started === sessions[i].started && r.modified === sessions[i].modified)) return;
      locale = language();
      el = node;
      if (!el) {
        runs = [];
        pin = active = chosen = null;
        cache.clear();
        return;
      }
      if (runs[0]?.started !== sessions[0]?.started) chosen = null;
      runs = sessions;
      if (pin && !runs.some(r => `${r.started}/${r.modified}` === pin.key)) pin = null;
      for (const key of cache.keys()) {
        if (!runs.some(r => `${r.started}/${r.modified}` === key)) cache.delete(key);
      }
      paint();
    },
    toggleReference() {
      if (pin) pin = null;
      else {
        const data = cache.get(active)?.data;
        if (!data || runs.length < 2) return;
        pin = { key: active, started: chosen ?? runs[0].started, data };
      }
      paint();
    },
    retry() {
      if (!cache.get(active)?.failed) return;
      cache.delete(active);
      paint();
    },
    select(value) {
      if (!runs.some(r => String(r.started) === value)) return;
      chosen = Number(value);
      if (cache.get(active)?.failed) cache.delete(active);
      paint();
    },
  };
}
