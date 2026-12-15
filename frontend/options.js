const hiddenKey = 'rack-mini-profiler-start-hidden';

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
    path: data.path,
    cssUrl: data.cssUrl,
    currentId: data.currentId,
    ids: (data.ids || '').split(',').filter(Boolean),
    renderHorizontalPosition: data.horizontalPosition || 'left',
    renderVerticalPosition: data.verticalPosition || 'top',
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
