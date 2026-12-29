import '../mock.js';
import { setLanguage } from '../../frontend/js/i18n.js';
import { sessionReport } from '../../frontend/pages/session-report.js';
import { morph } from '../../frontend/js/morph.js';

const $ = s => document.querySelector(s);
const check = (v, label) => { if (!v) throw new Error(label); };
const tick = () => new Promise(resolve => setTimeout(resolve, 20));
const until = async (test, label) => {
  for (let i = 0; i < 150; i++) { if (test()) return; await tick(); }
  throw new Error('timeout ' + label);
};
const backend = window.__REVIVE_MOCK__;
const original = backend.invoke;
const requests = [];
backend.invoke = async (cmd, args) => {
  if (cmd === 'run_performance') requests.push(args.started);
  return original(cmd, args);
};
function choose(index) {
  $('.session-report [role="combobox"]').click();
  document.querySelectorAll('.select-menu [role="option"]')[index].click();
}
const tests = {
  async 'latest session shows measured native settings and timing'() {
    await until(() => $('.report-figure'), 'session report');
    const text = $('.session-report').textContent;
    for (const word of ['55.9', '520.7', '21.2', '27%', 'Native 2560 × 1440', 'RT on',
                        'Frame generation off', '2.4 s pipeline wait']) check(text.includes(word), word);
    check($('.report-plot svg').getAttribute('aria-label').includes('43.9'), 'text plot alternative');
    check($('.report-budget').textContent.includes('60 FPS budget · 16.67 ms per frame'), 'frame budget');
    check($('.report-budget .warn').textContent === 'Median P95 across reports is 4.5 ms over budget', 'P95 gap');
    check(!$('.session-report [data-act="warmup"]'), 'zero compiled should not suggest extra preparation');
  },
  async 'the budget uses the report P95 median even with a different cap and an isolated long frame'() {
    const node = document.createElement('div');
    const sample = await original('run_performance', { started: 1798475000 });
    const panel = sessionReport({ render: morph, invoke: async (_, { started }) => ({
      ...sample, target_fps: 120, p95_ms: started === 12 ? 16.7 : 15.2,
    }) });
    panel.show(node, [{ started: 12, modified: 13 }, { started: 10, modified: 11 }]);
    await until(() => node.querySelector('.report-budget'), 'rounded P95');
    check(node.textContent.includes('120 FPS cap') && node.textContent.includes('60 FPS budget'), 'cap and reference');
    check(node.textContent.includes('close to budget') && !node.querySelector('.report-budget .warn'), 'rounded to a tenth');
    panel.select('10');
    await until(() => node.querySelector('.report-budget'), 'below budget');
    check(node.textContent.includes('1.5 ms under budget') && !node.querySelector('.report-budget .warn'), 'headroom');
    panel.show(null);
  },
  async 'lower caps change the frame budget while the plot and share keep the 60 FPS reference'() {
    const node = document.createElement('div');
    const sample = await original('run_performance', { started: 1798475000 });
    const cases = [
      [{ target_fps: 30, p95_ms: 33.3, frame_generation: true }, '30 FPS budget · 33.33 ms'],
      [{ target_fps: 40, p95_ms: 25 }, '40 FPS budget · 25 ms'],
      [{ target_fps: 40, p95_ms: 26.5 }, '40 FPS budget · 25 ms', '1.5 ms over budget'],
      [{ target_fps: null, p95_ms: 16.7 }, '60 FPS budget · 16.67 ms'],
      [{ target_fps: 0, p95_ms: 16.7 }, '60 FPS budget · 16.67 ms'],
    ];
    const panel = sessionReport({ render: morph, invoke: async (_, { started }) => ({
      ...sample, ...cases[started - 1][0],
    }) });
    panel.show(node, cases.map((_, i) => ({ started: i + 1, modified: i + 1 })));
    for (const [i, [run, label, warning]] of cases.entries()) {
      if (i) panel.select(String(i + 1));
      await until(() => node.querySelector('.report-budget'), label);
      const budget = node.querySelector('.report-budget');
      check(budget.textContent.includes(label), label);
      check(budget.textContent.includes('only frames rendered by the game') === !!run.frame_generation, 'frame generation scope');
      if (warning) check(budget.querySelector('.warn')?.textContent.includes(warning), warning);
      else check(!budget.querySelector('.warn'), 'no false over-budget warning');
      check(node.querySelector('.report-target').textContent === '60 FPS', 'fixed plot reference');
      const share = node.querySelector('.report-figure:nth-child(2)');
      check(share.title.includes('60 FPS') && share.textContent.includes('≥ 59.5 FPS'), 'fixed report threshold');
    }
    panel.show(null);
  },
  async 'pin compares two local runs, warns on different scale and uses the existing reads'() {
    const current = $('.report-load').textContent;
    for (const word of ['6,058', '100%', '9.05 GiB', '81%', '2/15']) check(current.includes(word), word);
    const before = requests.length;
    $('.session-report [data-act="report-pin"]').click();
    check($('.report-compare').textContent.includes('Choose another'), 'pin instruction');
    check(requests.length === before, 'pin must not reread');
    choose(1);
    await until(() => $('.report-compare strong'), 'comparison');
    check($('.report-compare strong').textContent === '-5.1 FPS · +2.6 ms P95', 'signed current minus reference');
    check($('.report-compare .warn').textContent.includes('Settings differ'), 'scale mismatch');
    check(!$('.report-load').textContent.includes('VRAM'), 'unknown memory omitted');
    $('.session-report [data-act="report-pin"]').click();
    check(!$('.report-compare'), 'clear reference');
    choose(0);
    await until(() => $('.report-load').textContent.includes('9.05 GiB'), 'back to native');
    check(requests.length === before + 1, 'cached reference');
  },
  async 'a changed reference log invalidates the comparison and unknown settings never match'() {
    const node = document.createElement('div');
    const panel = sessionReport({ render: morph, invoke: async (_, { started }) => ({
      ...await original('run_performance', { started: 1798475000 }),
      ray_tracing: started === 12 ? true : null,
    }) });
    const dates = [{ started: 12, modified: 13 }, { started: 10, modified: 11 }];
    panel.show(node, dates);
    await until(() => node.querySelector('.report-body'), 'initial metrics');
    panel.toggleReference();
    panel.select('10');
    await until(() => node.querySelector('.report-compare .warn'), 'unknown settings');
    check(node.textContent.includes('Some settings are unknown'), 'missing RT');
    panel.show(node, [{ started: 12, modified: 14 }, dates[1]]);
    check(!node.querySelector('.report-compare'), 'changed reference removed');
    panel.show(null);
  },
  async 'the session selector distinguishes upscaling and startup compilation'() {
    choose(1);
    await until(() => $('.session-report [data-act="warmup"]'), 'cold cache');
    const text = $('.session-report').textContent;
    check(text.includes('1712 × 960 → 2560 × 1440'), 'render and output sizes');
    check(!text.includes('Native') && !text.includes('pipeline wait'), 'avoid invented measurements');
  },
  async 'incomplete sessions are honest, and returning to a session uses the cache'() {
    choose(2);
    await until(() => $('.report-status')?.textContent.includes('No gameplay'), 'no data');
    check(!$('.report-figure') && !$('.report-budget'), 'previous metrics cleared');
    const before = requests.length;
    choose(0);
    await until(() => $('.report-figure'), 'cached data');
    check(requests.length === before, 'duplicate read');
  },
  async 'changing selection during a read ignores stale data and changing the log refreshes it'() {
    const node = document.createElement('div');
    const pending = [];
    const panel = sessionReport({ render: morph, invoke: () => new Promise(resolve => pending.push(resolve)) });
    const dates = [{ started: 12, modified: 13 }, { started: 10, modified: 11 }];
    panel.show(node, dates);
    panel.show(node, dates);
    check(pending.length === 1, 'deduplicate outstanding reads');
    panel.select('10');
    pending[1](null);
    await tick();
    pending[0](await original('run_performance', { started: 1798475000 }));
    await tick();
    check(node.textContent.includes('No gameplay') && !node.querySelector('.report-body'), 'stale response');
    panel.show(node, [dates[0], { started: 10, modified: 14 }]);
    check(pending.length === 3, 'changed log stamp triggers read');
    panel.show(null);
    pending[2](null);
    await tick();
    check(node.textContent.includes('Reading performance'), 'no render after unmount');
  },
  async 'refresh skips duplicate paints and changing language reuses the data'() {
    const node = document.createElement('div');
    let paints = 0, reads = 0;
    const panel = sessionReport({
      render(el, body) { paints++; morph(el, body); },
      async invoke() {
        reads++;
        return { ...await original('run_performance', { started: 1798475000 }), frame_generation: true };
      },
    });
    const dates = [{ started: 12, modified: 13 }];
    try {
      panel.show(node, dates);
      await until(() => node.querySelector('.report-body'), 'initial metrics');
      const before = paints;
      panel.show(node, dates.map(r => ({ ...r })));
      check(paints === before, 'identical sessions repainted');
      setLanguage('hu');
      panel.show(node, dates);
      check(node.textContent.includes('Natív 2560 × 1440'), 'Hungarian size');
      check(node.textContent.includes('16,67 ms képkockánként') && node.textContent.includes('4,5 ms-mal meghaladja'), 'Hungarian budget');
      check(node.textContent.includes('csak a játék által renderelt'), 'Hungarian frame generation scope');
      setLanguage('de');
      panel.show(node, dates);
      check(node.textContent.includes('Leistung im Spiel'), 'German report');
      check(node.textContent.includes('16,67 ms pro Frame') && node.textContent.includes('4,5 ms über dem Budget'), 'German budget');
      check(node.textContent.includes('nur die vom Spiel gerenderten'), 'German frame generation scope');
      check(reads === 1, 'language change re-read the log');
    } finally { panel.show(null); setLanguage('en'); }
  },
  async 'unequal swap and upscale sizes never earn the native label'() {
    const node = document.createElement('div');
    const sample = await original('run_performance', { started: 1798475000 });
    const panel = sessionReport({ render: morph, invoke: async () => ({ ...sample, output: '3840x2160' }) });
    panel.show(node, [{ started: 12, modified: 13 }]);
    await until(() => node.querySelector('.report-body'), 'initial metrics');
    check(!node.textContent.includes('Native'), 'output does not match');
    check(node.textContent.includes('2560 × 1440 → 3840 × 2160'), 'show both sizes');
  },
  async 'an unreadable report is distinct from an empty one and retryable'() {
    const node = document.createElement('div');
    let reads = 0;
    const panel = sessionReport({ render: morph, invoke: async () => {
      if (++reads === 1) throw new Error('test read');
      return original('run_performance', { started: 1798475000 });
    } });
    panel.show(node, [{ started: 12, modified: 13 }]);
    await until(() => node.textContent.includes('Could not read'), 'failed read');
    check(node.querySelector('[data-act="retry-report"]'), 'retry button with a single run');
    panel.retry();
    await until(() => node.querySelector('.report-body'), 'retry');
  },
  async 'Quick setup opens settings without changing preferences'() {
    $('.session-report [data-act="setup"]').click();
    await until(() => $('.page-settings .cat-title'), 'settings shortcut');
    check($('.cat-title').textContent === 'Quick setup', 'quick setup');
  },
};

async function run() {
  location.hash = '#play';
  await import('../../frontend/js/main.js');
  const results = [];
  let failed = 0;
  for (const [label, test] of Object.entries(tests)) {
    try { await test(); results.push('ok    ' + label); }
    catch (e) { results.push('FAIL  ' + label + ' ' + e.message); failed++; }
  }
  results.push((failed ? 'FAILED ' : 'PASSED ') + (results.length - failed) + ' of ' + results.length);
  return results;
}
const el = document.createElement('pre');
el.id = 'test-results';
el.textContent = (await run().catch(e => ['FAILED ' + e.message])).join('\n');
document.body.replaceChildren(el);
