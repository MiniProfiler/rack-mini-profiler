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

const maxConcurrent = 4;

export function createRequests(options, fetchedIds, signal, onResult, onPrefetch) {
  const pending = new Map();
  // Observe immediately, but give the initial navigation first claim on the
  // performance data and probes once loadEventEnd is available.
  const queue = new Map(
    options.ids.filter(id => id && !fetchedIds.includes(id)).map(id => [id, { receive: onResult }]),
  );
  let started = false;
  let generation = 0;

  function buildBody(id, startedAt, receive) {
    return receive === onResult
      ? resultParams(id, options.currentId, startedAt)
      : new URLSearchParams({ id, popup: '1' }).toString();
  }

  function sendResult(id, { startedAt, receive, body }) {
    let request;
    try {
      const payload = body !== undefined ? body : buildBody(id, startedAt, receive);
      request = new XMLHttpRequest();
      request.__miniProfilerSkipResultsFetch = true;
      request.open('POST', `${options.path}results`, true);
      request.setRequestHeader('Accept', 'application/json');
      request.setRequestHeader('X-Requested-With', 'XMLHttpRequest');
      request.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded');
      request.onloadend = () => {
        pending.delete(id);
        try {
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
        } finally {
          drain();
        }
      };
      pending.set(id, request);
      request.send(payload);
    } catch {
      if (request) request.onloadend = null;
      pending.delete(id);
    }
  }

  function drain() {
    if (!started || signal.aborted) return;
    while (pending.size < maxConcurrent && queue.size > 0 && !signal.aborted) {
      const [id, entry] = queue.entries().next().value;
      queue.delete(id);
      if (fetchedIds.includes(id) || pending.has(id)) continue;
      sendResult(id, entry);
    }
  }

  function start() {
    if (started || signal.aborted) return;
    started = true;
    // Capture params in queue order once loadEventEnd is available so initial
    // navigation claims probes first and queued IDs cannot steal later ones.
    for (const [id, entry] of [...queue]) {
      if (fetchedIds.includes(id)) {
        queue.delete(id);
        continue;
      }
      if (entry.body !== undefined) continue;
      try {
        entry.body = buildBody(id, entry.startedAt, entry.receive);
      } catch {
        queue.delete(id);
      }
    }
    drain();
  }

  // Only the first ID belongs to this request. A response that outlives a
  // cancelling transition still needs to mark it viewed, or Rack will send it
  // again. Don't consume the new route's probes or display the old timing in
  // its badge.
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
    if (signal.aborted) return;
    for (const id of ids) {
      if (!id || fetchedIds.includes(id) || pending.has(id) || queue.has(id)) continue;
      let body;
      if (started) {
        try {
          body = buildBody(id, startedAt, receive);
        } catch {
          continue;
        }
      }
      queue.set(id, { startedAt, receive, body });
    }
    drain();
  }

  function transition(cancelPending, except = []) {
    if (!started || cancelPending) {
      for (const id of queue.keys()) {
        if (!except.includes(id)) queue.delete(id);
      }
    }
    // A host SPA may signal a transition after its new route's requests have
    // started or even finished. Keep showing them unless explicitly resetting.
    if (!cancelPending) return;
    generation++;
    // Clear queued work before aborting so synchronous loadend handlers do not
    // start discarded IDs from the old route.
    for (const [id, request] of [...pending]) {
      if (!except.includes(id)) request.abort();
    }
    drain();
  }

  return {
    start,
    fetchResults,
    transition,
    get fetchingIds() { return started ? [...pending.keys(), ...queue.keys()] : [...pending.keys()]; },
  };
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
