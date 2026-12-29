// The command palette (Ctrl+K): fuzzy search over every setting, the pages and actions.
// Items: { title, desc, where, icon, words, run() }. Providers are functions returning items
// (or a promise of them); main.js adds the pages and the shell's actions, pages add their own.
import { icon } from './icons.js';
import { esc, closeMenu } from './ui.js';
import { t as tr } from './i18n.js';

const providers = [];
export function addProvider(fn) { providers.push(fn); }

/** Lower case, without accents (one letter stays one): "kepernyo" finds "Képernyő". */
const fold = (s) => Array.from(s.toLowerCase(), (c) => c.normalize('NFD')[0]).join('');

/** Fuzzy score of `q` in `text` (higher is better), with the matched positions; null: no match. */
export function fuzzy(q, text) {
  const t = fold(text);
  q = fold(q).trim();
  if (!q) return { score: 0, hits: [] };
  const sub = t.indexOf(q);
  if (sub >= 0) {
    const start = sub === 0 || /[\s\-_(/]/.test(t[sub - 1]);
    return { score: 100 + (start ? 40 : 0) - sub * 0.2 - t.length * 0.05, hits: Array.from({ length: q.length }, (_, i) => sub + i) };
  }
  let score = 0, ti = 0, run = 0;
  const hits = [];
  for (const ch of q) {
    if (ch === ' ') continue;
    const at = t.indexOf(ch, ti);
    if (at < 0) return null;
    const start = at === 0 || /[\s\-_(/]/.test(t[at - 1]);
    run = at === ti ? run + 1 : 0;
    score += 1 + run * 2 + (start ? 5 : 0) - Math.min(4, (at - ti) * 0.3);
    hits.push(at);
    ti = at + 1;
  }
  return { score, hits };
}

function marked(text, hits) {
  const set = new Set(hits);
  let out = '';
  for (let i = 0; i < text.length; i++) out += set.has(i) ? `<mark>${esc(text[i])}</mark>` : esc(text[i]);
  return out;
}

let open = null;

export async function openPalette(initial = '') {
  if (document.querySelector('.scrim')) return;
  if (open) { open.input.focus(); return; }
  closeMenu(); // an open drop-down would take the palette's keys
  const from = document.activeElement;
  const scrim = document.createElement('div');
  scrim.className = 'palette-scrim';
  scrim.innerHTML = `<div class="glass palette" role="dialog" aria-modal="true" aria-label="${esc(tr('Search'))}"><div class="pin">${icon('search', 18)}<input placeholder="${esc(tr('Search every setting, page and action…'))}" spellcheck="false" role="combobox" aria-label="${esc(tr('Search every setting, page and action'))}" aria-expanded="true" aria-controls="palette-results" aria-autocomplete="list"><span class="kbd">Esc</span></div>
    <div class="results" id="palette-results" role="listbox" aria-label="${esc(tr('Results'))}"></div><div class="foot"><span><span class="kbd">↑</span> <span class="kbd">↓</span> ${esc(tr('to move'))}</span><span><span class="kbd">Enter</span> ${esc(tr('to open'))}</span><span><span class="kbd">Esc</span> ${esc(tr('to close'))}</span></div></div>`;
  document.body.appendChild(scrim);
  const input = scrim.querySelector('input');
  const box = scrim.querySelector('.results');
  const items = [];
  let shown = [];
  let hi = 0;
  const mark = () => {
    box.querySelectorAll('.item').forEach((el) => {
      const on = Number(el.dataset.n) === hi;
      el.classList.toggle('hi', on);
      el.setAttribute('aria-selected', String(on));
    });
    if (shown.length) input.setAttribute('aria-activedescendant', `palette-${hi}`);
    else input.removeAttribute('aria-activedescendant');
  };
  const draw = () => {
    const q = input.value;
    if (!q.trim()) {
      shown = items.filter((i) => i.top).map((i) => ({ i, hits: [] }));
    } else {
      shown = items
        .map((i) => {
          const a = fuzzy(q, i.title);
          const b = fuzzy(q, `${i.title} ${i.desc || ''} ${i.where || ''} ${i.words || ''}`);
          if (!a && !b) return null;
          return { i, hits: a ? a.hits : [], score: Math.max(a ? a.score + 15 : -1e9, b ? b.score : -1e9) };
        })
        .filter(Boolean)
        .sort((x, y) => y.score - x.score)
        .slice(0, 40);
    }
    hi = Math.min(hi, Math.max(0, shown.length - 1));
    if (!shown.length) {
      mark();
      box.innerHTML = `<div class="empty">${esc(tr('Nothing matches “{q}”. Try a shorter word, such as “frame”, “upscal” or “trigger”.', { q }))}</div>`;
      return;
    }
    let group = null;
    box.innerHTML = shown
      .map(({ i, hits }, n) => {
        const g = i.group || '';
        const head = !q.trim() && g !== group ? `<div class="group eyebrow">${esc((group = g))}</div>` : '';
        return `${head}<button class="item" id="palette-${n}" role="option" tabindex="-1" data-n="${n}"><span class="ic">${icon(i.icon || 'setting', 16)}</span><span><div class="t">${marked(i.title, hits)}</div>${i.desc ? `<div class="d">${esc(i.desc)}</div>` : ''}</span><span class="where">${esc(i.where || '')}</span></button>`;
      })
      .join('');
    mark();
  };
  const close = () => {
    scrim.remove();
    document.removeEventListener('keydown', keys, true);
    open = null;
    from?.focus?.({ preventScroll: true });
  };
  const run = (n) => {
    const it = shown[n]?.i;
    close();
    it?.run?.();
  };
  const keys = (e) => {
    if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); close(); }
    else if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault();
      hi = (hi + (e.key === 'ArrowDown' ? 1 : -1) + shown.length) % Math.max(1, shown.length);
      mark();
      box.querySelector('.item.hi')?.scrollIntoView({ block: 'nearest' });
    } else if (e.key === 'Enter') { e.preventDefault(); run(hi); }
    else if (e.key === 'Tab') e.preventDefault(); // the search field is the only stop
  };
  document.addEventListener('keydown', keys, true);
  input.addEventListener('input', () => { hi = 0; draw(); });
  box.addEventListener('click', (e) => { const b = e.target.closest('.item'); if (b) run(Number(b.dataset.n)); });
  box.addEventListener('mousemove', (e) => {
    const b = e.target.closest('.item');
    if (b && Number(b.dataset.n) !== hi) { hi = Number(b.dataset.n); mark(); }
  });
  scrim.addEventListener('pointerdown', (e) => { if (e.target === scrim) close(); });
  input.value = initial;
  input.focus();
  open = { input, close };
  box.innerHTML = `<div class="empty">${esc(tr('Loading…'))}</div>`;
  const lists = await Promise.all(providers.map((p) => Promise.resolve(p()).catch(() => [])));
  items.push(...lists.flat());
  if (open) draw();
}

export function paletteOpen() { return !!open; }
