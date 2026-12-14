const header = 'X-MiniProfiler-Ids';

function splitIds(value) {
  return value ? value.split(',').map(id => id.trim()).filter(Boolean) : [];
}

function localResponse(url) {
  return !url || new URL(url, location.href).origin === location.origin;
}

export function responseIds(response) {
  return localResponse(response.url) ? splitIds(response.headers.get(header)) : [];
}

// TimerStruct::Client expects Rack's nested form encoding, not a JSON body.
function resultParams(id, currentId, startedAt) {
  const params = new URLSearchParams({ id, popup: '1' });
  const probes = window.mPt;
  const entries = probes?.results?.() || probes?.t || [];
  const hasProbes = entries.length > 0;
  entries.forEach(({ n, d }, i) => {
    params.set(`clientProbes[${i}][n]`, n);
    params.set(`clientProbes[${i}][d]`, Number(d));
  });
  if (probes?.flush) probes.flush();
  else if (probes?.t) probes.t.length = 0;

  const performance = window.performance;
  let timing;
  if (id === currentId) timing = performance?.timing?.toJSON?.();
  else if (startedAt && hasProbes) timing = { navigationStart: startedAt };
  if (timing) {
    params.set('clientPerformance[navigation][redirect_count]', performance?.navigation?.redirectCount || 0);
    for (const [key, value] of Object.entries(timing)) {
      params.set(`clientPerformance[timing][${key}]`, value);
    }
  }
  return params.toString();
}

export function createRequests(options, fetchedIds, signal, onResult, onPrefetch) {
  const pending = new Map();
  let generation = 0;
  // Observe immediately, but give the initial navigation first claim on the
  // performance data and probes once loadEventEnd is available.
  let queued = new Map(options.ids.map(id => [id, {}]));

  function start() {
    const initial = queued;
    queued = null;
    for (const [id, { startedAt, receive }] of initial) fetchResults([id], startedAt, receive);
  }

  // Only the first ID belongs to this request. A late response from an old
  // route still needs to mark it viewed, or Rack will send it again. Don't
  // consume the new route's probes or display the old timing in its badge.
  function observeResponse() {
    const route = generation;
    const startedAt = Date.now();
    return ids => {
      if (route === generation) fetchResults(ids, startedAt);
      else if (ids.length) fetchResults([ids[0]], startedAt, null);
    };
  }
  observeRequests(observeResponse, signal, onPrefetch);

  function fetchResults(ids, startedAt, receive = onResult) {
    for (const id of ids) {
      if (!id || fetchedIds.includes(id) || pending.has(id)) continue;
      if (queued) {
        if (!queued.has(id)) queued.set(id, { startedAt, receive });
        continue;
      }
      const request = new XMLHttpRequest();
      pending.set(id, request);
      request.__miniProfilerSkipResultsFetch = true;
      request.open('POST', `${options.path}results`, true);
      request.setRequestHeader('Accept', 'application/json');
      request.setRequestHeader('X-Requested-With', 'XMLHttpRequest');
      request.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded');
      request.onloadend = () => {
        pending.delete(id);
        if (request.status < 200 || request.status >= 400) return;
        let page;
        try {
          page = JSON.parse(request.responseText);
        } catch {
          // An expired session can redirect the request to an HTML page.
          return;
        }
        fetchedIds.push(id);
        if (page && page !== 'hidden') receive?.(page, id);
      };
      request.send(receive === onResult ? resultParams(id, options.currentId, startedAt)
        : new URLSearchParams({ id, popup: '1' }).toString());
    }
  }

  function transition(cancelPending, except = []) {
    generation++;
    if (queued) {
      for (const id of queued.keys()) {
        if (!except.includes(id)) queued.delete(id);
      }
    }
    // A host SPA may signal a transition after its new route's data has
    // arrived. Keep those result downloads unless explicitly resetting.
    if (!cancelPending) return;
    for (const [id, request] of pending) {
      if (!except.includes(id)) request.abort();
    }
  }

  return { start, fetchResults, transition, get fetchingIds() { return [...pending.keys()]; } };
}

// Observe the host app's requests without consuming their bodies, replacing
// their promises or accumulating wrappers when navigation reloads the script.
function observeRequests(observeResponse, signal, onPrefetch) {
  const send = XMLHttpRequest.prototype.send;
  const originalFetch = window.fetch;

  function sendWithProfiler(...args) {
    if (!this.__miniProfilerSkipResultsFetch) {
      const receive = observeResponse();
      this.addEventListener('loadend', () => {
        if (this.__miniProfilerSkipResultsFetch || !localResponse(this.responseURL)) return;
        receive(splitIds(this.getResponseHeader(header)));
      }, { once: true, signal });
    }
    return send.apply(this, args);
  }

  function fetchWithProfiler(...args) {
    const receive = observeResponse();
    const promise = originalFetch.apply(this, args);
    let prefetch;
    if (onPrefetch && (args[1]?.headers || args[0]?.headers)) {
      const [input, init] = args;
      try {
        const headers = new Headers(init?.headers || input?.headers);
        if (headers.get('X-Sec-Purpose') === 'prefetch' || headers.get('Sec-Purpose') === 'prefetch') {
          prefetch = onPrefetch(new URL(input.url || input, location.href).href);
        }
      } catch {
        // Invalid request options must still return the original fetch promise.
      }
    }
    promise.then(response => {
      if (signal.aborted) return;
      if (prefetch) prefetch(response);
      else receive(responseIds(response));
    }).catch(() => {});
    return promise;
  }

  XMLHttpRequest.prototype.send = sendWithProfiler;
  if (originalFetch) window.fetch = fetchWithProfiler;
  signal.addEventListener('abort', () => {
    if (XMLHttpRequest.prototype.send === sendWithProfiler) XMLHttpRequest.prototype.send = send;
    if (window.fetch === fetchWithProfiler) window.fetch = originalFetch;
  });
}
