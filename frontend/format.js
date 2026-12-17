export function formatDuration(duration) {
  return (duration || 0).toFixed(1);
}

// Offsets read more easily without a trailing ".0".
export function formatOffset(duration) {
  return formatDuration(duration).replace(/\.0$/, '');
}

// Keep both ends of long request names: the start identifies the route and
// the end often holds the distinguishing query parameters.
export function elideMiddle(text, max = 30, keep = 15) {
  return text.length > max ? `${text.slice(0, keep)}…${text.slice(-keep)}` : text;
}

export function formatPercentage(duration, total) {
  const value = total ? duration / total * 100 : 0;
  return value > 0 && value < 0.5 ? '<1' : String(Math.round(value));
}

export function renderDate(date, { utc = false, timeOnly = false } = {}) {
  // Page#extra_json uses the /Date(1308024322065)/ wire format.
  if (typeof date !== 'string') return date;
  const start = new Date(parseInt(date.replace('/Date(', ''), 10));
  if (utc) return start.toUTCString();
  return timeOnly ? start.toLocaleTimeString() : start.toLocaleString();
}

export function timestampToRelative(timestamp) {
  const seconds = Math.round(Date.now() / 1000) - Math.round(timestamp / 1000);
  if (seconds < 60) return '< 1 minute';
  const minutes = Math.round(seconds / 60);
  const hours = Math.round(minutes / 60);
  const label = (n, unit) => `${n} ${unit}${n === 1 ? '' : 's'}`;
  if (minutes <= 60) return label(minutes, 'minute');
  if (hours <= 24) return label(hours, 'hour');
  return label(Math.round(hours / 24), 'day');
}

export function moreUrl(requestName) {
  // Browsers strip some control characters and can treat backslashes as slashes.
  const path = typeof requestName === 'string' && requestName.startsWith('/') && !requestName.startsWith('//') &&
    !/[\x00-\x1f\x7f-\x9f\\]/.test(requestName) ? requestName : '/';
  return `${path}${path.includes('?') ? '&' : '?'}pp=help`;
}
