export function formatDuration(duration) {
  return (duration || 0).toFixed(1);
}

export function renderDate(date, { utc = false } = {}) {
  // Page#extra_json uses the /Date(1308024322065)/ wire format.
  if (typeof date !== 'string') return date;
  const start = new Date(parseInt(date.replace('/Date(', ''), 10));
  return utc ? start.toUTCString() : start.toLocaleString();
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

export function getClientTimings(clientTimings) {
  const list = (clientTimings.timings || []).map(({ Name, Duration, Start }) => ({
    name: Name,
    duration: Duration,
    start: Start,
    isTrivial: Duration < 2 && Name !== 'Dom Complete' && Name !== 'Response',
  }));
  const firstPaint = window.performance?.getEntriesByName?.('first-paint')?.[0];
  if (firstPaint) {
    list.push({
      isTrivial: false,
      name: 'First Paint Time',
      duration: firstPaint.duration,
      start: firstPaint.startTime,
    });
  }
  return list.sort((a, b) => a.start - b.start);
}
