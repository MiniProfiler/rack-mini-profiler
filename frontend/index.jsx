import { createRef, render } from 'preact';
import * as format from './format.js';
import { matchesShortcut, readOptions, toggleVisibility } from './options.js';
import { FullResult, Profiler } from './profiler.jsx';
import { createRequests, responseIds } from './requests.js';
import { Snapshots } from './snapshots.jsx';
import { formatParameters, getSqlTimings, getSqlTimingsCount, renderExecuteType } from './sql.js';
import './includes.scss';

const previous = window.MiniProfiler;
const profiler = createRef();
let controller, container, stylesheet, requests, options, prefetched, activeVisit;

function pageTransition({ cancelPending = false } = {}) {
  requests?.transition(cancelPending);
  profiler.current?.clear();
  activeVisit = prefetched = null;
}

function cleanUp() {
  controller?.abort();
  requests?.transition(true);
  if (container) {
    render(null, container);
    if (!container.classList.contains('profiler-result-full')) container.remove();
  }
  stylesheet?.remove();
  controller = container = stylesheet = requests = activeVisit = prefetched = null;
  api.script = null;
  api.patchesApplied = false;
}

function attachContainer() {
  const parent = document.querySelector(options.htmlContainer) || document.body;
  if (container && container.parentElement !== parent) parent.appendChild(container);
  if (stylesheet && !stylesheet.isConnected) document.head.appendChild(stylesheet);
}

// Turbo may use a hover response for a later visit, even across a redirect.
// Mark its profile viewed immediately, but keep it out of the current badge.
const prefetchResponses = new WeakSet();
function beginPrefetch(url) {
  const visit = { url, ids: [], results: [] };
  prefetched = visit;
  return response => {
    prefetchResponses.add(response);
    visit.finalUrl = response.url;
    visit.ids = responseIds(response).slice(0, 1);
    requests.fetchResults(visit.ids, null, (page, id) => {
      if (visit === activeVisit) profiler.current?.add(page, id);
      else visit.results.push({ page, id });
    });
  };
}

function watchNavigation(signal) {
  if (window.Turbolinks?.supported) {
    document.addEventListener('turbolinks:request-start', event => {
      event.data.xhr.__miniProfilerSkipResultsFetch = true;
    }, { signal });
    document.addEventListener('turbolinks:before-cache', () => {
      pageTransition({ cancelPending: true });
      container?.remove();
    }, { signal });
    document.addEventListener('turbolinks:load', attachContainer, { signal });
  }
  if (!options.hotwireTurboDriveSupport) return;

  document.addEventListener('turbo:before-fetch-response', event => {
    const { response } = event.detail.fetchResponse;
    if (prefetchResponses.has(response)) return;
    // Turbo may have captured fetch before the profiler was installed.
    if (event.target.matches?.('a[href]')) return beginPrefetch(event.target.href)(response);
    const ids = responseIds(response);
    prefetched = { url: response.url, ids, results: [] };
    requests.fetchResults(ids);
  }, { signal });
  document.addEventListener('turbo:before-visit', event => {
    if (event.defaultPrevented) return;
    const { url } = event.detail;
    // A prefetch may have reported its timings before the visit started.
    const current = window.Turbo?.session?.view?.lastRenderedLocation?.href || location.href;
    if (prefetched && (url === prefetched.url || url === prefetched.finalUrl) && url !== current) {
      requests.transition(true, prefetched.ids);
      activeVisit = prefetched;
      profiler.current?.clear();
      for (const { page, id } of prefetched.results) profiler.current?.add(page, id);
      prefetched = null;
    } else {
      pageTransition({ cancelPending: true });
    }
  }, { signal });
  // Turbo caches a clone, which would leave a second, non-interactive badge.
  document.addEventListener('turbo:before-cache', () => container?.remove(), { signal });
  document.addEventListener('turbo:load', attachContainer, { signal });
}

function mount(signal) {
  const snapshots = document.getElementById('snapshots-data');
  if (snapshots) {
    container = document.createElement('div');
    snapshots.after(container);
    render(<Snapshots data={JSON.parse(snapshots.textContent)} hiddenCustomFields={options.hiddenCustomFields} />, container);
    return;
  }

  const data = document.getElementById('profiler-data');
  container = document.querySelector('.profiler-result-full');
  if (container && (data || window.profiler)) {
    const params = new URLSearchParams(location.search);
    if (params.get('trivial') === '1') options.showTrivial = true;
    options.snapshotGroup = params.get('group');
    // Also accept pages rendered by the previous share template.
    const page = data ? JSON.parse(data.textContent) : window.profiler;
    render(<FullResult page={page} options={options} />, container);
    return;
  }

  if (options.authorized) {
    container = document.createElement('div');
    container.className = `profiler-results profiler-${options.renderHorizontalPosition} profiler-${options.renderVerticalPosition}`;
    if (!options.showControls) container.classList.add('profiler-no-controls');
    if (options.startHidden) container.style.display = 'none';
    attachContainer();
    render(<Profiler ref={profiler} options={options} container={container} />, container);
    // Match while the modifier is still pressed, regardless of key release order.
    document.addEventListener('keydown', event => {
      if (event.repeat) return;
      if (matchesShortcut(event, options.toggleShortcut) && !container.querySelector('.profiler-more[open]')) {
        toggleVisibility(container);
      }
    }, { signal });
  }

  requests?.start();
}

function init() {
  const script = document.getElementById('mini-profiler');
  if (!script || controller) return;
  api.script = script;
  api.options = options = readOptions(script);
  controller = new AbortController();
  const { signal } = controller;
  if (options.authorized && options.cssUrl) {
    stylesheet = document.createElement('link');
    if (script.nonce) stylesheet.nonce = script.nonce;
    stylesheet.rel = 'stylesheet';
    stylesheet.href = options.cssUrl;
    document.head.appendChild(stylesheet);
  }

  if (!document.getElementById('profiler-data') && !document.getElementById('snapshots-data') &&
      !(window.profiler && document.querySelector('.profiler-result-full'))) {
    requests = createRequests(options, api.fetchedIds, signal, (page, id) => {
      if (prefetched?.ids.includes(id)) prefetched.results.push({ page, id });
      profiler.current?.add(page, id);
    }, options.hotwireTurboDriveSupport ? beginPrefetch : null);
    api.patchesApplied = true;
    watchNavigation(signal);
  }

  // Wait for loadEventEnd before sending the navigation timings. Don't let a
  // slow third-party resource delay the badge indefinitely.
  if (document.readyState === 'complete') {
    mount(signal);
  } else {
    let timer = setTimeout(start, 10000);
    function start() {
      clearTimeout(timer);
      window.removeEventListener('load', loaded);
      mount(signal);
    }
    function loaded() {
      clearTimeout(timer);
      timer = setTimeout(start, 0);
    }
    window.addEventListener('load', loaded, { once: true, signal });
    signal.addEventListener('abort', () => clearTimeout(timer));
  }
}

// Keep the browser API available to host applications and manually injected SPAs.
const api = {
  init, cleanUp, pageTransition,
  fetchedIds: previous?.fetchedIds || [],
  get fetchingIds() { return requests?.fetchingIds || []; },
  fetchResultsExposed: ids => requests?.fetchResults(ids),
  showTotalSqlCount: () => options.showTotalSqlCount,
  shareUrl: id => `${options.path}results?id=${encodeURIComponent(id)}`,
  flamegraphUrl: id => `${options.path}flamegraph?id=${encodeURIComponent(id)}`,
  getClientTimingByName: (timings, name) => timings.timings.find(t => (t.Name ?? t.name) === name)
    || { Name: name, Duration: '', Start: '' },
  renderIndent: depth => '&nbsp;'.repeat(depth),
  formatParameters, getSqlTimings, getSqlTimingsCount, renderExecuteType,
  ...format,
};

// Re-evaluating a permanent script must not throw away the current badge.
if (!previous?.script || previous.script !== document.getElementById('mini-profiler')) {
  previous?.cleanUp?.();
  window.MiniProfiler = api;
  init();
}
