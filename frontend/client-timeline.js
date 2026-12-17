// Browser timings arrive with names derived from Navigation Timing keys
// (`domainLookupStart` becomes "Domain Lookup", `domLoading` stays as is).
// Give them one naming style and a phase; anything else is an app probe.
const events = {
  Navigation: ['Navigation start', 'network'],
  Redirect: ['Redirect', 'network'],
  Fetch: ['Fetch', 'network'],
  'Domain Lookup': ['DNS lookup', 'network'],
  Connect: ['Connect', 'network'],
  'Secure Connection': ['TLS handshake', 'network'],
  Request: ['Request sent', 'server'],
  Response: ['Response', 'server'],
  'Unload Event': ['Unload previous page', 'parsing'],
  domLoading: ['DOM loading', 'parsing'],
  domInteractive: ['DOM interactive', 'scripts'],
  'First paint': ['First paint', 'scripts'],
  'Dom Content Loaded Event': ['DOM content loaded', 'load'],
  'Load Event': ['Load', 'load'],
  domComplete: ['DOM complete', 'load'],
};

// Each phase runs from its event's start to the next phase's start.
const phases = [
  ['network', 'Network', 'Navigation'],
  ['server', 'Server', 'Request'],
  ['parsing', 'Parsing', 'Response'],
  ['scripts', 'Scripts and styles', 'domInteractive'],
  ['load', 'Load', 'Dom Content Loaded Event'],
];

const milestones = [
  ['Response', 'Response'],
  ['First paint', 'First paint'],
  ['Dom Content Loaded Event', 'DOM ready'],
  ['Load Event', 'Load'],
];

// Milestones closer than this share a label.
const mergeDistance = 0.03;

export function getClientTimings(clientTimings, { paint = false } = {}) {
  const list = (clientTimings.timings || []).map(({ Name, Duration, Start }) => ({
    name: Name, duration: Duration, start: Start,
  }));
  // Paint timing only describes the document this script runs in.
  const firstPaint = paint && window.performance?.getEntriesByName?.('first-paint')?.[0];
  if (firstPaint) list.push({ name: 'First paint', duration: firstPaint.duration, start: firstPaint.startTime });
  return list.sort((a, b) => a.start - b.start);
}

export function clientTimeline(rows) {
  const byName = new Map(rows.map(row => [row.name, row]));
  const end = row => row.start + Math.max(row.duration ?? 0, 0);
  const total = rows.reduce((max, row) => Math.max(max, end(row)), 0);

  const bounds = phases
    .filter(([, , name]) => byName.has(name))
    .map(([key, label, name]) => ({ key, label, start: byName.get(name).start }));
  const segments = total > 0 && bounds.length > 1 ? bounds.map((phase, index) => {
    const finish = index + 1 < bounds.length ? bounds[index + 1].start : total;
    return { ...phase, end: Math.max(finish, phase.start) };
  }).filter(phase => phase.end > phase.start) : [];

  const marks = [];
  for (const [name, label] of milestones) {
    const row = byName.get(name);
    if (!row || !(total > 0)) continue;
    const at = row.start / total;
    const previous = marks.at(-1);
    if (previous && at - previous.at < mergeDistance) {
      previous.labels.push(label);
      previous.values.push(row.start);
    } else {
      marks.push({ at, labels: [label], values: [row.start] });
    }
  }

  const network = [], documentEvents = [], probes = [];
  for (const row of rows) {
    const known = events[row.name];
    const event = { label: known?.[0] ?? row.name, start: row.start, duration: row.duration, phase: known?.[1] };
    if (!known) probes.push(event);
    else if (known[1] === 'network' || known[1] === 'server') network.push(event);
    else documentEvents.push(event);
  }
  const groups = [['Network', network], ['Document', documentEvents], ['Probes', probes]]
    .filter(([, list]) => list.length)
    .map(([title, list]) => ({ title, events: list }));

  return { total, segments, milestones: segments.length ? marks : [], groups };
}
