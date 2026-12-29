// The launcher's own language (not the game's, nor its F10 menu's: those are settings of the game).
// The English text is the key: t('Save') looks it up in the chosen language's table and gives the
// English back when it is not there, so a page or a new backend text without a translation still works.
// Another language: a table in i18n/<id>.js (copy hu.js) and ONE line in LANGUAGES.
import hu from './i18n/hu.js';
import de from './i18n/de.js';

export const LANGUAGES = [
  { id: 'en', name: 'English', table: {} },
  { id: 'hu', name: 'Magyar', table: hu },
  { id: 'de', name: 'Deutsch', table: de },
];

const STORE = 'revive.language';
const find = (id) => LANGUAGES.find((l) => l.id === id);

function stored() {
  try { return localStorage.getItem(STORE); } catch { return null; }
}

let current = find(stored()) || LANGUAGES[0];
document.documentElement.lang = current.id;

export const language = () => current.id;

/** Picks a language and keeps it for the next start; an unknown one is English. */
export function setLanguage(id) {
  current = find(id) || LANGUAGES[0];
  document.documentElement.lang = current.id;
  try { localStorage.setItem(STORE, current.id); } catch { /* this window only */ }
}

const lookup = (text) => (Object.hasOwn(current.table, text) ? current.table[text] : null);

/** The text in the launcher's language, with {name} filled from `vars`. Not escaped: esc() it as usual. */
export function t(text, vars = {}) {
  return (lookup(text) ?? text).replace(/\{(\w+)\}/g, (m, k) => (Object.hasOwn(vars, k) ? String(vars[k]) : m));
}

// Texts the backend builds around a value: the table's key has {0} for it (itself translated).
const BUILT = [
  [/^(\d+) pipelines prepared\.$/, '{0} pipelines prepared.'],
  [/^(\d+) shaders packed\.$/, '{0} shaders packed.'],
  [/^(\d+) fps cap$/, '{0} fps cap'],
  [/^frame generation (.+)$/, 'frame generation {0}'],
  [/^(.+) \(auto\)$/, '{0} (auto)'],
  [/^(.+) \(default\)$/, '{0} (default)'],
  [/^(.+) \(recommended\)$/, '{0} (recommended)'],
  [/^(.+) \(not used\)$/, '{0} (not used)'],
  [/^(.+) \(not offered\)$/, '{0} (not offered)'],
  [/^Auto \((.+)\)$/, 'Auto ({0})'],
];

/** A text from the backend: as t(), and the few it builds around a value. */
export function tb(text) {
  if (typeof text !== 'string') return text;
  const whole = lookup(text);
  if (whole != null) return whole;
  for (const [re, key] of BUILT) {
    const m = re.exec(text);
    if (m) return t(key, { 0: tb(m[1]) });
  }
  return text;
}

/** The settings view (settings_view) with its shown texts translated. Keys, values and profile
 *  names (they are sent back as they are) stay, the performance HUD's rows are in English for now;
 *  the view given is not changed. */
export function localizeSettings(v) {
  if (current.id === 'en') return v;
  const option = (o) => ({ ...o, label: tb(o.label), title: tb(o.title) });
  const row = (r) => ({
    ...r, title: tb(r.title), help: tb(r.help), tip: tb(r.tip),
    ...(r.control && { control: { ...r.control, label: tb(r.control.label), ...(r.control.options && { options: r.control.options.map(option) }) } }),
    ...(r.rec && { rec: { ...r.rec, label: tb(r.rec.label) } }),
  });
  return {
    ...v,
    profiles: { ...v.profiles, items: v.profiles.items.map((p) => ({ ...p, desc: tb(p.desc) })) },
    categories: v.categories.map((c) => ({ ...c, name: tb(c.name), about: tb(c.about), main: c.main.map(row), more: c.more.map(row) })),
  };
}
