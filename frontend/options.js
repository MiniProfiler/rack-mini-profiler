const hiddenKey = 'rack-mini-profiler-start-hidden';

// Resolve root-relative URLs against the page origin, never the document's <base>.
function httpUrl(value) {
  if (typeof value !== 'string' || /[\x00-\x1f\x7f\\]/.test(value)) return null;
  if (value.startsWith('/') && !value.startsWith('//')) value = location.origin + value;
  if (!/^https?:\/\//i.test(value)) return null;

  // Reject parent segments before URL normalizes them away.
  const path = value.split(/[?#]/, 1)[0].replace(/%2e/gi, '.');
  if (path.split('/').includes('..')) return null;
  try {
    const url = new URL(value);
    if (url.username || url.password || url.pathname.startsWith('//')) return null;
    return url;
  } catch {
    return null;
  }
}

export function safeLocalUrl(value) {
  const url = httpUrl(value);
  return url?.origin === location.origin ? url.href : null;
}

export function safePath(value) {
  const href = safeLocalUrl(value);
  if (!href || /[?#]/.test(href)) return null;
  return href.endsWith('/') ? href : `${href}/`;
}

const cssVariableNames = new Set([
  'top-offset', 'z-index', 'badge-background', 'badge-color', 'badge-muted-color',
  'badge-border-color', 'badge-accent-color',
]);

function readCssVariables(value) {
  let parsed;
  try {
    parsed = JSON.parse(value || '{}');
  } catch {
    return [];
  }
  if (!parsed || typeof parsed !== 'object') return [];
  return Object.entries(parsed)
    .filter(([name, setting]) => cssVariableNames.has(name) && typeof setting === 'string')
    .map(([name, setting]) => [`--mini-profiler-${name}`, setting]);
}

export function readOptions({ dataset: data }) {
  let startHidden = data.startHidden === 'true';
  try {
    const stored = sessionStorage.getItem(hiddenKey);
    if (stored !== null) startHidden = stored === 'true';
  } catch {
    // Storage may be disabled, e.g. in an embedded app.
  }
  return {
    version: data.version,
    path: safePath(data.path),
    cssUrl: httpUrl(data.cssUrl)?.href, // Stylesheets may use an explicit CDN.
    currentId: data.currentId,
    ids: (data.ids || '').split(',').filter(Boolean),
    renderHorizontalPosition: data.horizontalPosition === 'right' ? 'right' : 'left',
    renderVerticalPosition: data.verticalPosition === 'bottom' ? 'bottom' : 'top',
    showTrivial: data.trivial === 'true',
    showChildrenTime: data.children === 'true',
    maxTracesToShow: parseInt(data.maxTraces || '20', 10),
    showControls: data.controls === 'true',
    showTotalSqlCount: data.totalSqlCount === 'true',
    authorized: data.authorized === 'true',
    toggleShortcut: (data.toggleShortcut ?? 'alt+p').toLowerCase(),
    startHidden,
    collapseResults: data.collapseResults === 'true',
    htmlContainer: data.htmlContainer || 'body',
    snapshotsSupported: data.snapshotsSupported !== 'false',
    flamegraphsSupported: data.flamegraphsSupported === 'true',
    hiddenCustomFields: (data.hiddenCustomFields || '').toLowerCase().split(','),
    hotwireTurboDriveSupport: data.turboPermanent === 'true',
    cssVariables: readCssVariables(data.cssVariables),
  };
}

export function toggleVisibility(container) {
  const hidden = container.style.display !== 'none';
  container.style.display = hidden ? 'none' : '';
  try {
    sessionStorage.setItem(hiddenKey, String(hidden));
  } catch {
    // The shortcut still works without sessionStorage.
  }
}

// Accept the jquery.hotkeys names used by existing toggle_shortcut settings.
export function matchesShortcut(event, shortcut) {
  if (!shortcut || event.metaKey || event.isComposing || event.target?.isContentEditable ||
      event.target?.closest?.('input, textarea, select, [contenteditable="true"], [contenteditable=""]')) return false;
  const parts = shortcut.replace(/\s/g, '').split(/\+(?=.)/);
  const last = parts.pop();
  shortcut = [...parts.sort(), last].join('+');
  const modifiers = ['alt', 'ctrl', 'shift'].filter(key => event[`${key}Key`]);
  const prefix = modifiers.map(key => `${key}+`).join('');
  const key = event.key?.toLowerCase();
  const aliases = { ' ': 'space', enter: 'return', escape: 'esc' };
  // Alt/Option can change event.key even though the physical key is unchanged.
  const physicalKey = event.code?.replace(/^(Key|Digit|Numpad)/, '').toLowerCase();
  const fallback = String.fromCharCode(event.which).toLowerCase();
  return [key, aliases[key], physicalKey, fallback].some(value => value && prefix + value === shortcut);
}
