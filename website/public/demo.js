const demo = document.querySelector('#demo');
const requests = [...demo.querySelectorAll('[data-path]')];
const repeat = demo.querySelector('#repeat');
const log = demo.querySelector('#history');
const empty = demo.querySelector('#empty');
const status = demo.querySelector('#status');
const limit = 20;
const pending = new Set();
let sent = 0;
let next = 0;
let interval;

// Use the browser's normal request APIs so Mini Profiler sees the same
// requests and response headers it would in a host application.
function xhr(path, signal) {
  return new Promise((resolve, reject) => {
    const request = new XMLHttpRequest();
    request.open('GET', path);
    request.setRequestHeader('X-Requested-With', 'XMLHttpRequest');
    request.onload = () => resolve({ status: request.status, id: request.getResponseHeader('X-MiniProfiler-Ids') });
    request.onerror = request.onabort = reject;
    signal.addEventListener('abort', () => request.abort());
    request.send();
  });
}

async function fetchRequest(path, signal) {
  const response = await fetch(path, { signal });
  await response.json();
  return { status: response.status, id: response.headers.get('X-MiniProfiler-Ids') };
}

function updateStatus() {
  status.textContent = sent ? `${sent} sent` + (pending.size ? ` · ${pending.size} pending` : '') : '';
  demo.querySelectorAll('[data-path], [data-count]').forEach(button => {
    button.disabled = pending.size + Number(button.dataset.count || 1) > limit;
  });
}

async function send(path) {
  const transport = demo.querySelector('input:checked').value;
  const controller = new AbortController();
  pending.add(controller);
  // Distinguish repeated requests in the stack and avoid queueing identical GETs.
  const url = `${path}?n=${++sent}`;
  updateStatus();
  empty.hidden = true;
  const row = log.insertRow(0);
  if (log.rows.length > limit) log.deleteRow(-1);
  row.insertCell().textContent = url;
  row.insertCell().textContent = transport;
  const duration = row.insertCell();
  const profile = row.insertCell();
  duration.textContent = 'Pending';
  const start = performance.now();
  try {
    const request = transport === 'XHR' ? xhr : fetchRequest;
    const { status, id } = await request(url, controller.signal);
    duration.textContent = `${Math.round(performance.now() - start)} ms`;
    if (status !== 200 || !id) {
      profile.textContent = status !== 200 ? `HTTP ${status}` : 'Not profiled';
      return;
    }
    const link = document.createElement('a');
    link.href = MiniProfiler.shareUrl(id);
    link.textContent = 'View ↗';
    link.setAttribute('aria-label', `View profile for ${url} in a new tab`);
    link.target = '_blank';
    profile.append(link);
  } catch {
    duration.textContent = 'Failed';
  } finally {
    pending.delete(controller);
    updateStatus();
  }
}

function sendNext() {
  if (pending.size < limit) send(requests[next++ % requests.length].dataset.path);
}

function stop() {
  clearInterval(interval);
  interval = null;
  repeat.textContent = 'Start 1/sec';
  repeat.setAttribute('aria-pressed', 'false');
}

for (const button of requests) button.onclick = () => send(button.dataset.path);
for (const button of demo.querySelectorAll('[data-count]')) {
  button.onclick = () => {
    for (let i = 0; i < Number(button.dataset.count); i++) sendNext();
  };
}
repeat.onclick = () => {
  if (interval) return stop();
  sendNext();
  interval = setInterval(sendNext, 1000);
  repeat.textContent = 'Stop';
  repeat.setAttribute('aria-pressed', 'true');
};
document.addEventListener('visibilitychange', () => { if (document.hidden) stop(); });

demo.querySelector('#clear').onclick = () => {
  stop();
  for (const controller of pending) controller.abort();
  pending.clear();
  window.MiniProfiler?.pageTransition({ cancelPending: true });
  log.replaceChildren();
  sent = next = 0;
  empty.textContent = 'Cleared. Send a request to start a new stack.';
  empty.hidden = false;
  updateStatus();
};

// The profiler is injected as an async script. Wait for it before enabling the controls.
window.addEventListener('load', () => {
  if (!window.MiniProfiler?.options?.authorized) {
    demo.querySelector('#warning').hidden = false;
    return;
  }
  requestAnimationFrame(() => { demo.querySelector('fieldset').disabled = false; });
});
