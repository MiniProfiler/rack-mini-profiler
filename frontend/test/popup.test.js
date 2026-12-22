import assert from 'node:assert/strict';
import test from 'node:test';
import { bundle, dialogSupport, loadProfiler } from './helpers.js';

const tick = () => new Promise(resolve => setTimeout(resolve, 0));
const page = id => ({
  id, name: `/${id}`, duration_milliseconds: 12.5, sql_count: 1, has_sql_timings: true,
  has_flamegraph: true, has_duplicate_sql_timings: true,
  root: {
    id: 'step', name: 'Step', duration_milliseconds: 12.5, has_sql_timings: true,
    sql_timings: [{ start_milliseconds: 2, duration_milliseconds: 3, formatted_command_string: 'SELECT 1' }],
  },
});

// Allow results to complete out of order, just as they can in a real app.
async function popup(t, settings, setup) {
  const posts = [];
  const window = await loadProfiler(t, { settings, setup(window) {
    window.XMLHttpRequest = class extends window.EventTarget {
      headers = {};
      open(method, url) { this.method = method; this.url = url; }
      setRequestHeader(key, value) { this.headers[key] = value; }
      getResponseHeader(key) { return this.headers[key]; }
      send(body) {
        this.params = new URLSearchParams(body);
        if (this.method === 'POST') posts.push(this);
      }
      finish(data = page(this.params.get('id')), status = 200) {
        this.status = status;
        this.responseText = JSON.stringify(data);
        this.onloadend?.();
        this.dispatchEvent(new window.Event('loadend'));
      }
      abort() { this.finish(null, 0); }
    };
    setup?.(window);
  } });
  const find = selector => window.document.querySelector(selector);
  const key = (key, modifiers) => {
    for (const type of ['keydown', 'keyup']) {
      window.document.dispatchEvent(new window.KeyboardEvent(type, { key, ...modifiers }));
    }
  };
  const click = async selector => {
    const button = find(selector);
    button.focus();
    button.click();
    await tick();
    return button;
  };
  return { window, api: window.MiniProfiler, posts, find, key, click };
}

test('applies known css variables to the badge container and ignores anything else', async t => {
  const { find } = await popup(t, {
    ids: 'a', currentId: 'a',
    cssVariables: JSON.stringify({
      'top-offset': 'var(--header-offset)', 'z-index': '999', 'badge-color': 7, color: 'red',
    }),
  });
  const { style } = find('.profiler-results');
  assert.equal(style.getPropertyValue('--mini-profiler-top-offset'), 'var(--header-offset)');
  assert.equal(style.getPropertyValue('--mini-profiler-z-index'), '999');
  assert.equal(style.getPropertyValue('--mini-profiler-badge-color'), '');
  assert.equal(style.getPropertyValue('--mini-profiler-color'), '');
});

test('ignores malformed css variables', async t => {
  const { find } = await popup(t, { ids: 'a', currentId: 'a', cssVariables: '{oops' });
  assert.ok(find('.profiler-results'));
});

test('sends Rack form data, deduplicates ids, and aggregates completed traces beyond the display limit', async t => {
  const { posts, api, find, window } = await popup(t, {
    ids: 'a,b,a,c', currentId: 'a', maxTraces: '2', collapseResults: 'true', totalSqlCount: 'true',
    path: '/app/profiles/', cssUrl: '/cdn/profiler.css',
  }, w => {
    w.performance.timing = { toJSON: () => ({ navigationStart: 123 }) };
    w.performance.navigation = { redirectCount: 2 };
    w.mPt = { t: [{ n: 'setup', d: new Date(127) }] };
  });
  assert.equal(find('link[rel=stylesheet]').getAttribute('href'), 'https://example.test/cdn/profiler.css');
  assert.equal(posts.length, 3);
  assert.equal(posts[0].url, 'https://example.test/app/profiles/results');
  assert.equal(posts[0].headers['X-Requested-With'], 'XMLHttpRequest');
  assert.deepEqual(Object.fromEntries(posts[0].params), {
    id: 'a', popup: '1', 'clientPerformance[navigation][redirect_count]': '2',
    'clientPerformance[timing][navigationStart]': '123', 'clientProbes[0][n]': 'setup', 'clientProbes[0][d]': '127',
  });
  assert.deepEqual(Object.fromEntries(posts[1].params), { id: 'b', popup: '1' });
  const withRedis = id => ({
    ...page(id), custom_timing_names: ['redis'], custom_timing_stats: { redis: { count: 3, duration: 1.5 } },
  });
  posts[1].finish(withRedis('b'));
  posts[0].finish(withRedis('a'));
  assert.deepEqual([...api.fetchingIds], ['c']);
  api.fetchResultsExposed(['b', 'c']);
  assert.equal(posts.length, 3);
  posts[2].finish();
  await tick();
  assert.equal(find('.profiler-totals .profiler-duration-milliseconds').textContent, '37.5 ms');
  assert.equal(find('.profiler-reqs').textContent, '×3');
  assert.equal(find('.profiler-totals .profiler-nuclear').title, 'Duplicate queries');
  assert.equal(find('.profiler-totals').title, '3 requests · 3 SQL · 6 Redis');
  assert.ok(find('.profiler-chevron'));
  assert.equal(find('.profiler-sql-count'), null);
  assert.equal(find('.profiler-redis-count'), null);
  assert.equal(find('.profiler-request'), null);
  find('.profiler-totals').click();
  await tick();
  assert.equal(find('.profiler-totals .profiler-sql-count').textContent, '3 SQL');
  assert.equal(find('.profiler-totals .profiler-redis-count').textContent, '6 Redis');
  assert.deepEqual([...window.document.querySelectorAll('.profiler-button .profiler-name')].map(el => el.textContent), ['/a', '/c']);
  assert.equal(find('.profiler-request .profiler-redis-count').textContent, '3 Redis');
  find('.profiler-request').click();
  await tick();
  assert.match(find('.profiler-timings-summary').textContent, /3 Redis · 1\.5 ms · 12%/);
  assert.equal(find('.profiler-share-profiler-results'), null);
  assert.equal(find('.profiler-show-flamegraph').getAttribute('href'), 'https://example.test/app/profiles/flamegraph?id=a');
  assert.equal(find('.profiler-more-actions').getAttribute('aria-haspopup'), 'dialog');
  find('.profiler-queries-show').click();
  await tick();
  assert.ok(find('.profiler-queries'));
  api.pageTransition();
  await tick();
  assert.equal(find('.profiler-result'), null);
  api.fetchResultsExposed(['d']);
  posts[3].finish();
  await tick();
  assert.equal(find('.profiler-totals .profiler-duration-milliseconds').textContent, '12.5 ms');
  assert.equal(find('.profiler-sql-count'), null);
  assert.equal(find('.profiler-redis-count'), null);
});

test('keeps the page load listed when later requests reach the display limit', async t => {
  const { posts, api, window } = await popup(t, { ids: 'b,a', currentId: 'a', maxTraces: '3', controls: 'true' });
  const names = () => [...window.document.querySelectorAll('.profiler-button .profiler-name')].map(el => el.textContent);
  posts[0].finish();
  posts[1].finish();
  for (const id of ['c', 'd', 'e']) {
    api.fetchResultsExposed([id]);
    posts.at(-1).finish();
  }
  await tick();
  assert.deepEqual(names(), ['/a', '/d', '/e']);
});

test('a display limit of one keeps only the page load', async t => {
  const { posts, api, window } = await popup(t, { ids: 'a', currentId: 'a', maxTraces: '1', controls: 'true' });
  posts[0].finish();
  api.fetchResultsExposed(['b']);
  posts[1].finish();
  await tick();
  assert.deepEqual([...window.document.querySelectorAll('.profiler-button .profiler-name')].map(el => el.textContent), ['/a']);
});

test('one compact timing opens directly, then expands into a reversible stack as more requests arrive', async t => {
  const { window, posts, find, key } = await popup(t, { ids: 'a,b', collapseResults: 'true' });
  posts[0].finish();
  await tick();
  assert.equal(find('.profiler-chevron'), null);
  assert.equal(find('.profiler-reqs'), null);
  assert.equal(find('.profiler-name'), null);
  find('.profiler-totals').click();
  await tick();
  assert.equal(find('.profiler-popup .profiler-name').title, '/a');
  posts[1].finish();
  await tick();
  assert.equal(find('.profiler-popup .profiler-name').title, '/a');
  assert.equal(find('.profiler-totals').getAttribute('aria-expanded'), 'true');
  assert.equal(find('.profiler-reqs').textContent, '×2');
  assert.equal(find('.profiler-sql-count'), null);
  key('Escape');
  await tick();
  assert.equal(find('.profiler-popup'), null);
  assert.ok(find('.profiler-request'));
  key('Escape');
  await tick();
  assert.equal(find('.profiler-request'), null);
  assert.equal(find('.profiler-totals').getAttribute('aria-expanded'), 'false');
  find('.profiler-totals').click();
  await tick();
  find('.profiler-totals').click();
  await tick();
  assert.equal(find('.profiler-request'), null);
  find('.profiler-totals').click();
  await tick();
  assert.equal(window.document.querySelectorAll('.profiler-request').length, 2);
  window.document.body.click();
  await tick();
  assert.equal(find('.profiler-request'), null);
});

test('opens one popup at a time, dismisses SQL before its popup, and supports controls and shortcuts', async t => {
  const { posts, window, find, key } = await popup(t, {
    ids: 'a,b', controls: 'true', collapseResults: 'true', htmlContainer: 'main', startHidden: 'true',
    horizontalPosition: 'right', verticalPosition: 'bottom', toggleShortcut: 'ctrl+k',
  }, w => w.document.body.appendChild(w.document.createElement('main')));
  posts.forEach(request => request.finish());
  await tick();
  const container = find('main .profiler-results.profiler-bottom.profiler-right');
  assert.equal(container.style.display, 'none');
  key('k', { ctrlKey: true });
  assert.equal(container.style.display, '');
  assert.equal(window.sessionStorage.getItem('rack-mini-profiler-start-hidden'), 'false');
  assert.equal(find('.profiler-totals'), null);
  assert.equal(find('.profiler-sql-count'), null);
  const [a, b] = container.querySelectorAll('.profiler-button');
  a.click();
  await tick();
  b.click();
  await tick();
  assert.equal(container.querySelectorAll('.profiler-popup').length, 1);
  assert.equal(find('.profiler-popup .profiler-name').title, '/b');
  find('.profiler-queries-show').click();
  await tick();
  assert.equal(find('.profiler-queries .kwd').textContent, 'SELECT');
  const closeQueries = find('.profiler-close[aria-label="Close SQL queries"]');
  assert.equal(closeQueries.textContent, '×');
  closeQueries.click();
  await tick();
  assert.ok(find('.profiler-popup'));
  assert.equal(find('.profiler-queries-bg'), null);
  find('.profiler-queries-show').click();
  await tick();
  find('.profiler-queries-bg').click();
  await tick();
  assert.ok(find('.profiler-popup'));
  assert.equal(find('.profiler-queries-bg'), null);
  find('.profiler-queries-show').click();
  await tick();
  key('Escape');
  await tick();
  assert.equal(find('.profiler-queries-bg'), null);
  assert.ok(find('.profiler-popup'));
  window.document.body.click();
  await tick();
  assert.equal(find('.profiler-popup'), null);
  a.click();
  await tick();
  find('.profiler-min-max').click();
  await tick();
  assert.ok(container.classList.contains('profiler-min'));
  assert.equal(find('.profiler-popup'), null);
  find('.profiler-min-max').click();
  find('.profiler-clear').click();
  await tick();
  assert.equal(find('.profiler-result'), null);
});

// jsdom does not implement native modal dialogs or their focus restoration.

const settings = {
  enabled: true, backtrace: 'normal', advanced: false, parameter: 'profile', scriptName: '/app',
  commands: { skip: 'Skip profiling for this request.' },
};

test('more loads session settings without replay, updates backtraces and runs only the selected GET', async t => {
  const calls = [];
  const { window, posts, find, key, click } = await popup(t, {
    ids: 'a', collapseResults: 'true', path: '/app/profiles/',
  }, w => {
    dialogSupport(w);
    w.fetch = async (url, init) => {
      calls.push({ url: String(url), ...init });
      if (init.headers['X-Rack-Mini-Profiler']) return new Response('<b>Report</b>', { headers: { 'X-MiniProfiler-Report': '1' } });
      return Response.json({ ...settings, ...Object.fromEntries(init.body || []) });
    };
  });
  posts[0].finish({ ...page('a'), request_method: 'GET', request_path: '/a', name: '/a?q=one&profile=skip' });
  await tick();
  await click('.profiler-totals');
  const trigger = await click('.profiler-more-actions');
  assert.ok(find('dialog[open]'));
  assert.equal(find('dialog .profiler-close[aria-label="Close dialog"]').textContent, '×');
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, 'https://example.test/app/profiles/settings');
  assert.equal(calls[0].method, 'GET');
  assert.equal(find('[aria-label="Trace detail"] [aria-pressed=true]').textContent, 'normal');
  assert.equal(find('dialog option[value=env]'), null);
  await click('.profiler-commands');
  assert.equal(find('.profiler-command-list code').textContent, '?profile=skip');
  assert.equal(find('dialog a'), null);
  await click('.profiler-more-header button');
  assert.equal(calls.length, 1);
  await click('[aria-label="Trace detail"] button:last-child');
  assert.equal(calls[1].url, calls[0].url);
  assert.equal(calls[1].method, 'POST');
  assert.equal(calls[1].headers['X-Requested-With'], 'XMLHttpRequest');
  assert.equal(calls[1].body.toString(), 'backtrace=full');
  assert.equal(find('[aria-label="Trace detail"] [aria-pressed=true]').textContent, 'full');
  await click('.profiler-run');
  assert.equal(calls[2].url, 'https://example.test/app/a?q=one');
  assert.equal(calls[2].headers['X-Rack-Mini-Profiler'], 'trace-exceptions');
  assert.equal(calls[2].headers['X-Requested-With'], undefined);
  assert.equal(calls[2].mode, 'same-origin');
  assert.equal(calls[2].redirect, 'error');
  assert.equal(find('dialog pre').textContent, '<b>Report</b>');
  assert.equal(find('dialog b'), null);
  find('dialog pre').dispatchEvent(new window.Event('pointerdown', { bubbles: true }));
  find('dialog').click();
  await tick();
  assert.ok(find('dialog pre'));
  await click('.profiler-more-header button');
  assert.ok(find('dialog select'));
  key('Escape');
  await tick();
  assert.equal(find('dialog'), null);
  assert.ok(find('.profiler-popup'));
  assert.equal(window.document.activeElement, trigger);
  assert.equal(window.location.href, 'https://example.test/');
});

test('backtrace hints preview without saving and Off skips capture without disabling profiling', async t => {
  const writes = [];
  const { posts, find, click, window } = await popup(t, { ids: 'a' }, w => {
    dialogSupport(w);
    w.fetch = async (url, { body }) => {
      if (body) writes.push(body.toString());
      return Response.json({ ...settings, ...Object.fromEntries(body || []) });
    };
  });
  posts[0].finish();
  await tick();
  await click('.profiler-request');
  await click('.profiler-more-actions');
  const capture = '[aria-label="SQL backtraces"]';
  const detail = '[aria-label="Trace detail"]';
  const full = find(`${detail} button:last-child`);
  const hint = find('.profiler-trace-hint');
  assert.match(hint.textContent, /applies.*filters/);
  full.dispatchEvent(new window.MouseEvent('mouseenter'));
  await tick();
  assert.match(hint.textContent, /entire stack/);
  full.dispatchEvent(new window.MouseEvent('mouseleave'));
  await tick();
  assert.match(hint.textContent, /applies.*filters/);
  full.focus();
  await tick();
  assert.equal(hint.textContent, full.getAttribute('aria-description'));
  assert.deepEqual(writes, []);
  await click(`${detail} button:last-child`);
  await click(`${capture} button:first-child`);
  assert.equal(find(`${capture} [aria-pressed=true]`).textContent, 'off');
  assert.match(hint.textContent, /keeps SQL timings/);
  assert.equal(find(detail), null);
  await click(`${capture} button:last-child`);
  assert.equal(find(`${detail} [aria-pressed=true]`).textContent, 'full');
  assert.deepEqual(writes, ['backtrace=full', 'backtrace=none', 'backtrace=full']);
});

test('agent preview copies Markdown from a saved POST without replaying it or rendering markup', async t => {
  const calls = [];
  const markdown = 'POST /books 201 8ms\n\n- <img src=x>\n';
  let copied;
  const { window, posts, find, click } = await popup(t, { ids: 'a', path: '/app/profiles/' }, w => {
    dialogSupport(w);
    w.navigator.clipboard = { writeText: text => { copied = text; } };
    w.fetch = async (url, init) => {
      calls.push([url, init.method]);
      if (url.endsWith('settings')) return Response.json(settings);
      return new Response(markdown, { headers: { 'X-MiniProfiler-Report': '1', 'Content-Type': 'text/markdown; charset=utf-8' } });
    };
  });
  posts[0].finish({ ...page('a'), request_path: '/books', request_method: 'POST' });
  await tick();
  await click('.profiler-request');
  await click('.profiler-more-actions');
  assert.equal(find('.profiler-run'), null);
  const select = find('.profiler-agent select');
  assert.equal(select.value, 'default');
  select.value = 'summary';
  select.dispatchEvent(new window.Event('change'));
  await tick();
  await click('.profiler-agent button');
  assert.equal(find('dialog pre').textContent, markdown);
  assert.equal(find('dialog img'), null);
  await click('dialog .profiler-copy');
  assert.equal(copied, markdown);
  assert.deepEqual(calls, [
    ['https://example.test/app/profiles/settings', 'GET'],
    ['https://example.test/app/profiles/results?id=a&format=md&detail=summary', 'GET'],
  ]);
});

test('full SQL downloads only a verified Markdown response, preserving the snapshot group', async t => {
  const urls = [];
  let file, blob;
  const window = await loadProfiler(t, {
    page: page('a'), url: 'https://example.test/profiles/results?id=a&group=GET+%2Fbooks%26x',
    setup(w) {
      dialogSupport(w);
      w.URL.createObjectURL = data => { blob = data; return 'blob:profile'; };
      w.HTMLAnchorElement.prototype.click = function () { file = this.download; };
      w.fetch = async url => {
        if (url.endsWith('settings')) return Response.json(settings);
        urls.push(url);
        if (urls.length === 1) return new Response('Login');
        if (urls.length === 2) return new Response('Overflow', { status: 422, headers: { 'X-MiniProfiler-Report': 'error' } });
        return new Response('SELECT 123', { headers: { 'X-MiniProfiler-Report': '1', 'Content-Type': 'text/markdown' } });
      };
    },
  });
  const find = selector => window.document.querySelector(selector);
  find('.profiler-more-actions').click();
  await tick();
  const select = find('.profiler-agent select');
  select.value = 'high';
  select.dispatchEvent(new window.Event('change'));
  await tick();
  assert.match(find('.profiler-agent').textContent, /sensitive/);
  const download = find('.profiler-agent button');
  assert.equal(download.textContent, 'Download');
  download.click();
  await tick();
  assert.match(find('dialog [role=alert]').textContent, /expired/);
  download.click();
  await tick();
  assert.match(find('dialog [role=alert]').textContent, /limit/);
  assert.equal(file, undefined);
  download.click();
  await tick();
  assert.equal(file, 'profile-a.md');
  assert.equal(await blob.text(), 'SELECT 123');
  assert.equal(find('dialog pre'), null);
  assert.equal(urls[2], 'https://example.test/mini-profiler-resources/results?id=a&format=md&detail=high&group=GET+%2Fbooks%26x');
});

const reportHeaders = { 'X-MiniProfiler-Report': '1', 'Content-Type': 'text/markdown; charset=utf-8' };

// Opens the SQL list, whose header can hand over an agent report. `respond`
// answers report requests; the header may also read the session settings.
async function sqlList(t, respond, setup) {
  const urls = [];
  const list = await popup(t, { ids: 'a', path: '/app/profiles/' }, w => {
    w.fetch = async url => {
      if (url.endsWith('settings')) return Response.json(settings);
      urls.push(url);
      return respond(new URL(url).searchParams.get('detail'));
    };
    setup?.(w);
  });
  list.posts[0].finish();
  await tick();
  await list.click('.profiler-request');
  await list.click('.profiler-queries-show');
  return { ...list, urls };
}

test('the SQL list copies the default report in one click and offers every size without closing', async t => {
  const copied = [], files = [];
  let blob;
  const { window: { document }, find, click, urls } = await sqlList(t,
    detail => new Response(detail, { headers: reportHeaders }), w => {
      w.navigator.clipboard = { writeText: async text => copied.push(text) };
      w.URL.createObjectURL = data => { blob = data; return 'blob:profile'; };
      w.HTMLAnchorElement.prototype.click = function () { files.push(this.download); };
    });
  const main = await click('.profiler-copy-report');
  assert.deepEqual(copied, ['default']);
  assert.equal(main.dataset.status, 'Copied');
  await click('.profiler-report-sizes');
  await click('.profiler-copy-report');
  assert.equal(find('.profiler-report-menu'), null);

  const labels = ['Copy summary', 'Copy default', 'Download full SQL'];
  for (const [index, label] of labels.entries()) {
    const toggle = await click('.profiler-report-sizes');
    assert.equal(toggle.getAttribute('aria-expanded'), 'true');
    assert.deepEqual([...document.querySelectorAll('.profiler-report-menu span:first-child')].map(el => el.textContent), labels);
    await click(`.profiler-report-menu button:nth-child(${index + 1})`);
    assert.equal(find('.profiler-report-menu'), null, label);
    assert.equal(document.activeElement, main, label);
  }
  assert.deepEqual(copied, ['default', 'default', 'summary', 'default']);
  assert.deepEqual(files, ['profile-a.md']);
  assert.equal(await blob.text(), 'high');
  assert.equal(main.dataset.status, 'Downloaded');
  assert.deepEqual(urls, ['default', 'default', 'summary', 'default', 'high'].map(detail =>
    `https://example.test/app/profiles/results?id=a&format=md&detail=${detail}`));
  assert.ok(find('.profiler-queries'));
});

test('the report menu closes on Escape, a click elsewhere or tabbing away, leaving the SQL list open', async t => {
  const { window: { document }, find, key, click } = await sqlList(t);
  const close = '.profiler-close[aria-label="Close SQL queries"]';
  for (const dismiss of [
    () => key('Escape'),
    () => find('.profiler-queries code').click(),
    () => find('.profiler-report-sizes').click(),
    () => { find('.profiler-report-menu button:last-child').focus(); find(close).focus(); },
  ]) {
    await click('.profiler-report-sizes');
    assert.ok(find('.profiler-report-menu'));
    dismiss();
    await tick();
    assert.equal(find('.profiler-report-menu'), null, String(dismiss));
    assert.ok(find('.profiler-queries'));
  }
  await click('.profiler-report-sizes');
  key('Escape');
  assert.equal(document.activeElement, find('.profiler-report-sizes'));
  await tick();
  key('Escape');
  await tick();
  assert.equal(find('.profiler-queries'), null);
  assert.ok(find('.profiler-popup'));
});

test('the SQL list explains a missing or oversized report, then recovers, keeping the snapshot group', async t => {
  const responses = [
    new Response('Not a report', { headers: { 'Content-Type': 'text/markdown' } }),
    new Response('Overflow', { status: 422, headers: { 'X-MiniProfiler-Report': 'error' } }),
    new Response('report', { headers: reportHeaders }),
  ];
  const urls = [], copied = [];
  const { document } = await loadProfiler(t, {
    page: page('a'), url: 'https://example.test/profiles/results?id=a&group=GET+%2Fbooks',
    setup(w) {
      w.navigator.clipboard = { writeText: async text => copied.push(text) };
      w.fetch = async url => { urls.push(url); return responses.shift(); };
    },
  });
  const click = async selector => { document.querySelector(selector).click(); await tick(); };
  const alert = () => document.querySelector('.profiler-agent-report [role=alert]')?.textContent;
  await click('.profiler-copy-report');
  assert.match(alert(), /expired/);
  assert.equal(document.querySelector('.profiler-copy-report').dataset.status, undefined);
  await click('.profiler-report-sizes');
  await click('.profiler-report-menu button:last-child');
  assert.match(alert(), /limit/);
  assert.deepEqual(copied, []);
  await click('.profiler-copy-report');
  assert.equal(alert(), undefined);
  assert.deepEqual(copied, ['report']);
  assert.equal(urls[2], 'https://example.test/mini-profiler-resources/results?id=a&format=md&detail=default&group=GET+%2Fbooks');
});

test('a report copy starts during the click, and falls back to the copy command without the clipboard API', async t => {
  let respond, pending, copied;
  const { window, find, click } = await sqlList(t, () => new Promise(resolve => { respond = resolve; }), w => {
    w.ClipboardItem = class { constructor(data) { this.data = data; } };
    w.navigator.clipboard = { write: async ([item]) => { pending = item.data['text/plain']; await pending; } };
  });
  const main = find('.profiler-copy-report');
  const finish = async text => { respond(new Response(text, { headers: reportHeaders })); await tick(); };
  // Safari refuses a write that only starts once the response arrives.
  main.click();
  assert.ok(pending);
  await tick();
  assert.equal(main.dataset.status, 'Copying…');
  await finish('pending');
  assert.equal(await (await pending).text(), 'pending');
  assert.equal(main.dataset.status, 'Copied');

  // Plain HTTP pages have neither of these.
  delete window.ClipboardItem;
  delete window.navigator.clipboard;
  window.document.execCommand = name => {
    const event = new window.Event(name, { bubbles: true, cancelable: true });
    event.clipboardData = { setData: (type, text) => { copied = [type, text]; } };
    window.document.dispatchEvent(event);
    return false; // WebKit does this even after a successful copy.
  };
  await click('.profiler-copy-report');
  await finish('command');
  assert.deepEqual(copied, ['text/plain', 'command']);
  assert.equal(main.dataset.status, 'Copied');

  window.document.execCommand = () => false;
  await click('.profiler-copy-report');
  await finish('blocked');
  assert.match(find('.profiler-agent-report [role=alert]').textContent, /blocked the clipboard/);
  assert.equal(main.dataset.status, undefined);
});

test('more rejects ordinary text responses instead of showing them as reports', async t => {
  const { posts, find, click } = await popup(t, { ids: 'a' }, w => {
    dialogSupport(w);
    w.fetch = async (url, init) => {
      if (!init.headers['X-Rack-Mini-Profiler']) return Response.json({ ...settings, scriptName: '/' });
      return new Response('App response', { status: 403 });
    };
  });
  posts[0].finish({ ...page('a'), request_path: '/a', request_method: 'GET' });
  await tick();
  await click('.profiler-request');
  await click('.profiler-more-actions');
  assert.equal(find('dialog code').textContent, 'GET /a');
  await click('.profiler-run');
  assert.match(find('dialog [role=alert]').textContent, /No report/);
  assert.equal(find('dialog pre'), null);
});

test('more does not offer to enable profiling when the app has disabled it globally', async t => {
  const { posts, find, click } = await popup(t, { ids: 'a' }, w => {
    dialogSupport(w);
    w.fetch = async () => Response.json({ ...settings, globallyEnabled: false, enabled: false });
  });
  posts[0].finish();
  await tick();
  await click('.profiler-request');
  await click('.profiler-more-actions');
  assert.match(find('dialog').textContent, /Disabled by the application/);
  assert.doesNotMatch(find('dialog').textContent, /Enable|profile=enable/);
});

test('more recovers from errors and never offers to replay a POST', async t => {
  let calls = 0;
  const { posts, find, click } = await popup(t, { ids: 'a' }, w => {
    dialogSupport(w);
    w.fetch = async () => ++calls === 2 ? Response.json(settings) : new Response('Unavailable', { status: 403 });
  });
  posts[0].finish({ ...page('a'), request_path: '/a', request_method: 'POST' });
  await tick();
  await click('.profiler-request');
  await click('.profiler-more-actions');
  assert.ok(find('dialog [role=alert]'));
  await click('dialog [role=alert] button');
  assert.equal(find('dialog [role=alert]'), null);
  assert.equal(find('.profiler-run'), null);
  await click('dialog .profiler-setting button');
  assert.match(find('dialog [role=alert]').textContent, /save/);
  assert.equal(find('dialog .profiler-setting button').textContent, 'Disable');
  await click('dialog .profiler-close');
  assert.equal(find('dialog'), null);
  assert.ok(find('.profiler-popup'));
});

test('evicting a request aborts pending dialog work and releases the modal', async t => {
  let signal;
  const { posts, find, click } = await popup(t, { ids: 'a,b', maxTraces: '1' }, w => {
    dialogSupport(w);
    w.fetch = (url, init) => {
      signal = init.signal;
      return new Promise((resolve, reject) => signal.addEventListener('abort', reject));
    };
  });
  posts[0].finish();
  await tick();
  await click('.profiler-request');
  await click('.profiler-more-actions');
  assert.ok(find('dialog [role=status]'));
  posts[1].finish();
  await tick();
  assert.equal(signal.aborted, true);
  assert.equal(find('dialog'), null);
});

test('observes local fetch and XHR once across reloads and restores the host methods on cleanup', async t => {
  let send;
  const response = new Response('body', { headers: { 'X-MiniProfiler-Ids': 'a, b' } });
  const promise = Promise.resolve(response);
  const fetch = () => promise;
  const { window, posts, find } = await popup(t, {}, w => {
    w.fetch = fetch;
    send = w.XMLHttpRequest.prototype.send;
  });
  const script = find('#mini-profiler');
  script.replaceWith(script.cloneNode());
  window.eval(bundle);
  const api = window.MiniProfiler;
  assert.equal(window.fetch('/'), promise);
  assert.equal(await (await promise).text(), 'body');
  const xhr = new window.XMLHttpRequest();
  xhr.open('GET', '/posts');
  xhr.headers['X-MiniProfiler-Ids'] = 'b,c';
  xhr.send();
  xhr.finish();
  xhr.responseURL = 'https://other.test/posts';
  xhr.headers['X-MiniProfiler-Ids'] = 'other';
  xhr.send();
  xhr.finish();
  assert.deepEqual(posts.map(request => request.params.get('id')), ['a', 'b', 'c']);
  posts[0].finish('hidden');
  posts[1].finish(null, 404);
  api.fetchResultsExposed(['a', 'b']);
  assert.deepEqual([...api.fetchingIds], ['c', 'b']);
  assert.equal(find('.profiler-result'), null);
  api.cleanUp();
  assert.equal(window.fetch, fetch);
  assert.equal(window.XMLHttpRequest.prototype.send, send);
  assert.equal(find('.profiler-results'), null);
  assert.equal(find('link[rel=stylesheet]'), null);
});

test('observes early AJAX and manual ids before load without losing navigation timings', async t => {
  const { window, posts, api, find } = await popup(t, { ids: 'start', currentId: 'start' }, w => {
    Object.defineProperty(w.document, 'readyState', { value: 'interactive' });
    w.document.getElementById('mini-profiler').nonce = 'nonce-value';
    w.fetch = async () => new Response('ok', { headers: { 'X-MiniProfiler-Ids': 'early,start' } });
  });
  assert.equal(find('link').nonce, 'nonce-value');
  await window.fetch('/early');
  api.fetchResultsExposed(['manual']);
  const xhr = new window.XMLHttpRequest();
  xhr.open('GET', '/early-xhr');
  xhr.headers['X-MiniProfiler-Ids'] = 'early-xhr';
  xhr.send();
  xhr.finish();
  assert.equal(posts.length, 0);
  window.performance.timing = { toJSON: () => ({ loadEventEnd: 123 }) };
  window.dispatchEvent(new window.Event('load'));
  await tick();
  assert.deepEqual(posts.map(post => post.params.get('id')), ['start', 'early', 'manual', 'early-xhr']);
  assert.equal(posts[0].params.get('clientPerformance[timing][loadEventEnd]'), '123');
});

test('route changes discard queued ids before load but preserve downloads started by an SPA', async t => {
  const { window, api, posts, find } = await popup(t, { ids: 'previous' }, w => {
    Object.defineProperty(w.document, 'readyState', { value: 'interactive' });
  });
  api.pageTransition();
  api.fetchResultsExposed(['next']);
  window.dispatchEvent(new window.Event('load'));
  await tick();
  assert.deepEqual(posts.map(post => post.params.get('id')), ['next']);
  api.pageTransition();
  assert.deepEqual([...api.fetchingIds], ['next']);
  posts[0].finish();
  await tick();
  assert.equal(find('.profiler-name').textContent, '/next');
  api.fetchResultsExposed(['pending']);
  api.pageTransition({ cancelPending: true });
  assert.deepEqual([...api.fetchingIds], []);
});

test('Option+P toggles once even when Option is released before P', async t => {
  const { window, find, key } = await popup(t, {});
  const container = find('.profiler-results');
  const optionP = { key: 'π', code: 'KeyP', altKey: true };
  const dispatch = (type, init) => window.document.dispatchEvent(new window.KeyboardEvent(type, init));

  dispatch('keydown', optionP);
  assert.equal(container.style.display, 'none');
  dispatch('keydown', { ...optionP, repeat: true });
  dispatch('keyup', { key: 'Alt', code: 'AltLeft' });
  dispatch('keyup', { key: 'p', code: 'KeyP' });
  assert.equal(container.style.display, 'none');

  key('π', { code: 'KeyP', altKey: true });
  assert.equal(container.style.display, '');
});

test('shortcut honors stored visibility, modifier order and typing in host forms', async t => {
  const { window, find, key } = await popup(t, { toggleShortcut: 'Ctrl + Alt + P', startHidden: 'true' }, w => {
    w.sessionStorage.setItem('rack-mini-profiler-start-hidden', 'false');
  });
  const modifiers = { ctrlKey: true, altKey: true };
  const input = window.document.body.appendChild(window.document.createElement('input'));
  input.dispatchEvent(new window.KeyboardEvent('keydown', { key: 'p', bubbles: true, ...modifiers }));
  assert.equal(find('.profiler-results').style.display, '');
  key('p', modifiers);
  assert.equal(find('.profiler-results').style.display, 'none');
});

test('Fetch and XHR responses in flight during an SPA transition appear in the new badge', async t => {
  let resolve;
  const { window, posts, api } = await popup(t, {}, w => {
    w.fetch = () => new Promise(done => { resolve = done; });
  });
  // Routers often load the next route's data before reporting the transition.
  const fetch = window.fetch('/next-fetch');
  const xhr = new window.XMLHttpRequest();
  xhr.open('GET', '/next-xhr');
  xhr.headers['X-MiniProfiler-Ids'] = 'next-xhr';
  xhr.send();
  api.pageTransition();
  resolve(new Response('ok', { headers: { 'X-MiniProfiler-Ids': 'next-fetch' } }));
  xhr.finish();
  await fetch;
  for (const post of posts) post.finish();
  await tick();
  assert.deepEqual(
    [...window.document.querySelectorAll('.profiler-request .profiler-name')].map(el => el.textContent).sort(),
    ['/next-fetch', '/next-xhr'],
  );
});

test('late Fetch and XHR responses cannot repopulate the badge after cancelPending', async t => {
  let resolve;
  const { window, posts, api, find } = await popup(t, {}, w => {
    w.fetch = () => new Promise(done => { resolve = done; });
  });
  const fetch = window.fetch('/old');
  const xhr = new window.XMLHttpRequest();
  xhr.open('GET', '/old-xhr');
  xhr.headers['X-MiniProfiler-Ids'] = 'old-xhr';
  xhr.send();
  api.pageTransition({ cancelPending: true });
  resolve(new Response('ok', { headers: { 'X-MiniProfiler-Ids': 'old-fetch' } }));
  xhr.finish();
  assert.equal(await (await fetch).text(), 'ok');
  for (const post of posts) post.finish();
  await tick();
  assert.equal(find('.profiler-button'), null);

  // Rack can include unviewed ids again in the next response.
  xhr.open('GET', '/new');
  xhr.headers['X-MiniProfiler-Ids'] = 'new,old-fetch,old-xhr';
  xhr.send();
  xhr.finish();
  posts.at(-1).finish();
  await tick();
  assert.equal(find('.profiler-request .profiler-name').textContent, '/new');
  assert.deepEqual([...api.fetchingIds], []);
});

test('Turbo hover prefetch stays hidden until a visit, including redirects and pending downloads', async t => {
  let response;
  const { window, posts, find } = await popup(t, { ids: 'old', turboPermanent: 'true' }, w => {
    w.fetch = async () => response;
  });
  const dispatch = (name, detail) => window.document.dispatchEvent(new window.CustomEvent(`turbo:${name}`, { detail }));
  posts[0].finish();
  for (const id of ['redirect', 'pending']) {
    const url = `https://example.test/${id}`;
    response = { url: `${url}/final`, headers: new Headers({ 'X-MiniProfiler-Ids': id }) };
    await window.fetch(url, { headers: { 'X-Sec-Purpose': 'prefetch' } });
    const post = posts.at(-1);
    assert.equal(post.params.get('id'), id);
    if (id === 'redirect') post.finish();
    dispatch('before-fetch-response', { fetchResponse: { response } });
    await tick();
    assert.equal(window.document.querySelectorAll('.profiler-request').length, 1);
    assert.notEqual(find('.profiler-name').textContent, `/${id}`);
    dispatch('before-visit', { url: id === 'redirect' ? url : response.url });
    if (id === 'pending') post.finish();
    await tick();
    assert.equal(find('.profiler-name').textContent, `/${id}`);
  }
  assert.equal(posts.length, 3);
});

test('Turbolinks reattaches the badge and keeps observing with a persistent head script', async t => {
  const { window, posts, find } = await popup(t, {}, w => {
    w.Turbolinks = { supported: true };
    w.fetch = async () => new Response('ok', { headers: { 'X-MiniProfiler-Ids': 'after' } });
  });
  const { document } = window;
  document.dispatchEvent(new window.Event('turbolinks:before-cache'));
  assert.equal(find('.profiler-results'), null);
  document.body.replaceWith(document.createElement('body'));
  document.dispatchEvent(new window.Event('turbolinks:load'));
  await window.fetch('/after');
  posts[0].finish();
  await tick();
  assert.equal(find('.profiler-name').textContent, '/after');
});

test('Turbo keeps a prefetched result while replacing the body', async t => {
  const { window, posts, find } = await popup(t, { ids: 'old', turboPermanent: 'true' });
  const { document } = window;
  const dispatch = (name, detail) => document.dispatchEvent(new window.CustomEvent(`turbo:${name}`, { detail }));
  const url = 'https://example.test/next';
  const response = { url, headers: new Headers({ 'X-MiniProfiler-Ids': 'next' }) };
  posts[0].finish();
  await tick();
  window.eval(bundle);
  assert.equal(find('.profiler-button .profiler-name').textContent, '/old');
  dispatch('before-fetch-response', { fetchResponse: { response } });
  posts[1].finish();
  dispatch('before-visit', { url });
  dispatch('before-cache');
  assert.equal(find('.profiler-results'), null);
  find('link[rel=stylesheet]').remove();
  document.body.replaceWith(document.createElement('body'));
  dispatch('load');
  await tick();
  assert.ok(find('link[rel=stylesheet]'));
  assert.equal(find('.profiler-button .profiler-name').textContent, '/next');
  assert.equal(document.querySelectorAll('.profiler-result').length, 1);
});

test('closing details returns to the stack, while an outside click collapses both', async t => {
  const { posts, find, click, window: { document } } = await popup(t, { ids: 'a,b', collapseResults: 'true' });
  posts[0].finish();
  await tick();
  await click('.profiler-totals');
  await click('.profiler-popup > .profiler-info .profiler-close');
  assert.equal(find('.profiler-popup'), null);
  await click('.profiler-button');
  await click('.profiler-button-active');
  posts[1].finish();
  await tick();
  assert.equal(find('.profiler-request'), null);

  const total = await click('.profiler-totals');
  const first = await click('.profiler-request');
  await click('.profiler-button-active');
  assert.equal(find('.profiler-popup'), null);
  assert.equal(document.activeElement, first);
  assert.equal(total.getAttribute('aria-expanded'), 'true');
  await click('.profiler-request');
  document.body.click();
  await tick();
  assert.equal(find('.profiler-popup'), null);
  assert.equal(find('.profiler-request'), null);
  assert.equal(total.getAttribute('aria-expanded'), 'false');
});

test('the Books popup accounts for hidden SQL and expands all 50 invocations without losing focus', async t => {
  const { posts, find, click, key, window: { document } } = await popup(t, { ids: 'a' });
  const step = (id, name, i) => ({
    id, name, depth: 1, start_milliseconds: i, is_trivial: true, duration_milliseconds: 0.02,
    duration_without_children_milliseconds: 0.02, sql_timings_duration_milliseconds: 0.01,
    sql_timings: [{ formatted_command_string: 'SELECT 1', start_milliseconds: i, duration_milliseconds: 0.01 }],
  });
  const books = Array.from({ length: 50 }, (_, i) => step(`book${i}`, 'books/_book', i + 1));
  posts[0].finish({
    ...page('a'), sql_count: 51, db_round_trips: 0, has_duplicate_sql_timings: false,
    root: { id: 'root', name: 'GET /books', duration_milliseconds: 51, children: [step('load', 'Load books', 0), ...books] },
    n_plus_one: [{ queries: books.map(book => [book.id, 0]) }],
  });
  await tick();
  assert.equal(find('.profiler-button .profiler-alert').title, 'Possible N+1');
  await click('.profiler-button');
  assert.equal(find('.profiler-n-plus-one').textContent, 'Possible N+1 · 50 similar queries in books/_book');
  assert.equal(find('.profiler-all-sql').textContent, '51 SQL');
  assert.equal(find('.profiler-hidden-sql').textContent, '1 SQL hidden in trivial steps');
  const group = find('.profiler-group');
  assert.match(group.textContent, /books\/_book ×50/);
  const row = group.closest('tr');
  assert.equal(row.cells[1].textContent, '1.0');
  assert.equal(row.cells[3].textContent, '+1');
  assert.equal(row.cells[4].textContent, '!50 0.5');
  assert.equal(row.cells.length, 5);
  assert.ok(row.querySelector('.profiler-alert'));
  assert.equal(find('.profiler-member'), null);
  await click('.profiler-group');
  assert.equal(group.getAttribute('aria-expanded'), 'true');
  assert.equal(document.activeElement, group);
  assert.equal(document.querySelectorAll('.profiler-member').length, 50);
  assert.equal(find('.profiler-member').classList.contains('profiler-trivial'), false);
  await click('.profiler-group');
  assert.equal(find('.profiler-member'), null);
  const groupSql = row.querySelector('.profiler-queries-show');
  groupSql.click();
  await tick();
  assert.equal(document.querySelectorAll('.profiler-query-highlight').length, 50);
  assert.equal(find('.profiler-query-highlight[data-timing-id=load]'), null);
  key('Escape');
  await tick();
  assert.equal(document.activeElement, groupSql);
  await click('.profiler-hidden-sql');
  assert.equal(find('.profiler-hidden-sql'), null);
  assert.equal(find('.profiler-output').dataset.showTrivial, 'true');
  assert.equal(document.activeElement, find('.profiler-toggle-details'));
  await click('.profiler-all-sql');
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-timing-id]').length, 51);
  assert.equal(find('.profiler-query-highlight'), null);
});

test('N+1 warnings in the stack and popup select only matching SQL even after time sorting', async t => {
  const { posts, find, click, key, window: { document } } = await popup(t, { ids: 'a,b', collapseResults: 'true' });
  const queries = Array.from({ length: 6 }, (_, index) => ({
    start_milliseconds: 6 - index, duration_milliseconds: 0.1, formatted_command_string: `SELECT ${index}`,
  }));
  posts[0].finish({
    ...page('a'), has_duplicate_sql_timings: false, sql_count: 6,
    root: { ...page('a').root, sql_timings: queries },
    n_plus_one: [{ queries: [0, 1, 3, 4, 5].map(index => ['step', index]) }],
  });
  posts[1].finish({ ...page('b'), has_duplicate_sql_timings: false });
  await tick();
  assert.match(find('.profiler-stack-toggle').title, /Possible N\+1/);
  await click('.profiler-stack-toggle');
  await click('.profiler-request');
  const warning = await click('.profiler-n-plus-one');
  assert.deepEqual([...document.querySelectorAll('.profiler-query-highlight')].map(row => row.dataset.queryKey),
    ['step:5', 'step:4', 'step:3', 'step:1', 'step:0']);
  key('Escape');
  await tick();
  assert.equal(document.activeElement, warning);
});

test('Escape returns keyboard focus from SQL to details, then to the row and total', async t => {
  const { posts, find, click, key, window: { document } } = await popup(t, { ids: 'a,b', collapseResults: 'true' });
  posts.forEach(request => request.finish());
  await tick();
  const total = await click('.profiler-totals');
  const first = await click('.profiler-request');
  const sql = await click('.profiler-queries-show');
  assert.equal(document.activeElement, find('.profiler-close[aria-label="Close SQL queries"]'));
  find('.profiler-queries-bg').click();
  await tick();
  assert.equal(document.activeElement, sql);
  await click('.profiler-queries-show');
  for (const target of [sql, first, total]) {
    key('Escape');
    await tick();
    assert.equal(document.activeElement, target);
  }
  assert.equal(find('.profiler-request'), null);
  assert.equal(total.getAttribute('aria-expanded'), 'false');
});

test('long request names keep both ends in the list, with the full name in the tooltip', async t => {
  const { posts, window } = await popup(t, { ids: 'a,b', collapseResults: 'false' });
  const name = '/t/417307/58.json?track_visit=true&forceLoad=true&nested_view=true';
  posts[0].finish({ ...page('a'), name });
  posts[1].finish({ ...page('b'), name: '/exactly-thirty-characters-xyz' });
  await tick();
  const [long, short] = window.document.querySelectorAll('.profiler-request');
  assert.equal(long.querySelector('.profiler-name').textContent, '/t/417307/58.js\u2026ested_view=true');
  assert.equal(long.title, name);
  assert.equal(short.querySelector('.profiler-name').textContent, '/exactly-thirty-characters-xyz');
});

test('arrow keys move between open requests unless the host page is typing', async t => {
  const { posts, find, click, key, window } = await popup(t, { ids: 'a,b,c', collapseResults: 'false' });
  posts.forEach(request => request.finish());
  await tick();
  const name = () => find('.profiler-popup .profiler-name').title;
  const first = await click('.profiler-request');
  assert.ok(find('.profiler-popup-arrow'));
  key('ArrowDown');
  await tick();
  assert.equal(name(), '/b');
  assert.equal(window.document.activeElement, find('.profiler-button-active'));
  assert.notEqual(window.document.activeElement, first);
  key('ArrowDown');
  key('ArrowDown');
  await tick();
  assert.equal(name(), '/c');
  key('ArrowUp', { shiftKey: true });
  await tick();
  assert.equal(name(), '/c');

  const input = window.document.body.appendChild(window.document.createElement('input'));
  input.focus();
  input.dispatchEvent(new window.KeyboardEvent('keydown', { key: 'ArrowUp', bubbles: true }));
  await tick();
  assert.equal(name(), '/c');
  key('ArrowUp');
  await tick();
  assert.equal(name(), '/b');
  assert.equal(window.document.activeElement, input);
  await click('.profiler-popup .profiler-close');
  assert.equal(find('.profiler-popup'), null);
});

test('a second response preserves open details and keeps the total on the configured edge', async t => {
  for (const verticalPosition of ['top', 'bottom']) {
    const { posts, find, click, window: { document } } = await popup(t, {
      ids: 'a,b', collapseResults: 'true', verticalPosition,
    });
    posts[0].finish();
    await tick();
    await click('.profiler-totals');
    posts[1].finish();
    await tick();
    const buttons = [...document.querySelectorAll('.profiler-button')];
    assert.equal(buttons.at(verticalPosition === 'top' ? 0 : -1), find('.profiler-totals'));
    assert.equal(find('.profiler-popup .profiler-name').title, '/a');
    document.body.click();
    await tick();
    assert.equal(find('.profiler-popup'), null);
    assert.equal(find('.profiler-request'), null);
  }
});

test('evicting an active trace closes SQL and restores focus without disturbing surviving details', async t => {
  const { posts, find, click, window: { document } } = await popup(t, {
    ids: 'a,b,c,d', maxTraces: '2', collapseResults: 'true',
  });
  posts[0].finish();
  posts[1].finish();
  await tick();
  const total = await click('.profiler-totals');
  await click('.profiler-request');
  await click('.profiler-queries-show');
  assert.ok(find('.profiler-queries'));
  posts[2].finish();
  await tick();
  assert.equal(find('.profiler-popup'), null);
  assert.equal(find('.profiler-queries'), null);
  assert.equal(total.getAttribute('aria-label'), '37.5 ms total, 3 requests');
  assert.equal(document.activeElement, total);
  const [, c] = document.querySelectorAll('.profiler-request');
  c.click();
  await tick();
  posts[3].finish();
  await tick();
  assert.equal(find('.profiler-popup .profiler-name').title, '/c');
});

test('explicitly non-collapsed results show named rows and optional counts without a total', async t => {
  const { posts, find, click, window: { document } } = await popup(t, {
    ids: 'a,b', collapseResults: 'false', totalSqlCount: 'true',
  });
  posts.forEach(request => request.finish());
  await tick();
  assert.equal(find('.profiler-totals'), null);
  assert.equal(find('.profiler-request .profiler-name').textContent, '/a');
  assert.equal(find('.profiler-request .profiler-sql-count').textContent, '1 SQL');
  const first = await click('.profiler-request');
  await click('.profiler-button-active');
  assert.equal(find('.profiler-popup'), null);
  assert.equal(document.querySelectorAll('.profiler-request').length, 2);
  assert.equal(document.activeElement, first);
});

test('shows memory link next to flamegraph with mounted encoded URL only when has_memory_report is true', async t => {
  const encodedId = 'mem/1?a=b&c+d';
  const { posts, find, window: { document } } = await popup(t, {
    ids: `plain,off,${encodedId},both`, path: '/app/profiles/', collapseResults: 'false',
  });
  posts[0].finish(page('plain'));
  posts[1].finish({ ...page('off'), has_memory_report: false });
  posts[2].finish({ ...page(encodedId), has_flamegraph: false, has_memory_report: true });
  posts[3].finish({ ...page('both'), has_flamegraph: true, has_memory_report: true });
  await tick();

  const [plain, off, memoryOnly, both] = document.querySelectorAll('.profiler-request');
  plain.click();
  await tick();
  assert.equal(find('.profiler-show-memory'), null);
  assert.ok(find('.profiler-show-flamegraph'));

  off.click();
  await tick();
  assert.equal(find('.profiler-show-memory'), null);

  memoryOnly.click();
  await tick();
  assert.equal(find('.profiler-show-flamegraph'), null);
  const memory = find('.profiler-show-memory');
  assert.ok(memory);
  assert.equal(memory.textContent, 'memory');
  assert.equal(memory.getAttribute('href'), 'https://example.test/app/profiles/memory?id=mem%2F1%3Fa%3Db%26c%2Bd');
  assert.equal(memory.getAttribute('target'), '_blank');
  assert.equal(memory.nextElementSibling, find('.profiler-more-actions'));

  both.click();
  await tick();
  assert.equal(find('.profiler-show-flamegraph').nextElementSibling, find('.profiler-show-memory'));
  assert.equal(find('.profiler-show-memory').getAttribute('href'), 'https://example.test/app/profiles/memory?id=both');
  for (const selector of ['.profiler-show-flamegraph', '.profiler-show-memory']) {
    const link = find(selector);
    assert.equal(link.target, '_blank', selector);
    assert.equal(link.rel, 'noopener noreferrer', selector);
  }
});

test('legacy moreUrl rejects unsafe request names and preserves local query strings', async t => {
  const { MiniProfiler: { moreUrl } } = await loadProfiler(t);
  assert.equal(moreUrl('/'), '/?pp=help');
  assert.equal(moreUrl('/books'), '/books?pp=help');
  const withQuery = '/books?tag=a+b&tag=%2F&escaped=%5C%0A';
  assert.equal(moreUrl(withQuery), `${withQuery}&pp=help`);

  for (const name of [
    '', 'books', '?tag=a', 'https://example.test/books', '//other.test/books',
    '/\\other.test/books', '/books\\new', '/books?tag=a\\b',
    '/\t/other.test/books', '/\r/other.test/books', '/\n/other.test/books',
    '/books\x00', '/books?tag=a\x7f', '/books?tag=a\x85', null,
  ]) {
    assert.equal(moreUrl(name), '/?pp=help', JSON.stringify(name));
  }
});

test('ignores clobbered #mini-profiler elements and rejects unsafe data-path and data-css-url values', async t => {
  const { posts, find, window } = await popup(t, {
    ids: 'a', path: '/app/mp/', cssUrl: '/app/mp/includes.css', htmlContainer: 'div[data-role="app"]',
  }, w => {
    const decoy = w.document.createElement('div');
    decoy.id = 'mini-profiler';
    decoy.dataset.authorized = 'true';
    decoy.dataset.path = 'javascript:alert(1)//';
    decoy.dataset.cssUrl = 'https://evil.test/steal.css';
    w.document.body.prepend(decoy);

    const inertScript = w.document.createElement('script');
    inertScript.id = 'mini-profiler';
    inertScript.type = 'text/plain';
    inertScript.dataset.path = 'https://evil.test/mp/';
    w.document.head.prepend(inertScript);

    const target = w.document.createElement('div');
    target.dataset.role = 'app';
    w.document.body.appendChild(target);
  });
  assert.equal(posts.length, 1);
  assert.equal(posts[0].url, 'https://example.test/app/mp/results');
  assert.equal(find('link[rel=stylesheet]').getAttribute('href'), 'https://example.test/app/mp/includes.css');
  assert.equal(find('.profiler-results').parentElement.dataset.role, 'app');
  assert.equal(window.MiniProfiler.shareUrl('a'), 'https://example.test/app/mp/results?id=a');

  const badPaths = [
    'javascript:alert(1)//',
    'https://evil.test/mp/',
    '//evil.test/mp/',
    '/\\evil.test/mp/',
    '/mp/\n',
    'https://user@example.test/mp/',
    '/a/../b/',
    '/a/%2e%2e//evil.test/',
    '/%2e%2e//evil.test/',
    '/bad?x=1',
    'relative/',
  ];
  for (const badPath of badPaths) {
    const result = await popup(t, { ids: 'a', path: badPath });
    assert.equal(result.posts.length, 0, `expected ${badPath} to abort init`);
    assert.equal(result.find('.profiler-results'), null, `expected ${badPath} not to mount UI`);
    assert.equal(result.find('link[rel=stylesheet]'), null, `expected ${badPath} not to load stylesheet`);
    assert.equal(result.api.shareUrl('a'), '');
    assert.equal(result.api.showTotalSqlCount(), false);
  }

  const sameOrigin = await popup(t, {
    ids: 'a', path: 'https://example.test/mounted/mp/', cssUrl: 'javascript:alert(1)', htmlContainer: '[invalid',
  });
  assert.equal(sameOrigin.posts.length, 1);
  assert.equal(sameOrigin.posts[0].url, 'https://example.test/mounted/mp/results');
  assert.equal(sameOrigin.find('link[rel=stylesheet]'), null);
  assert.equal(sameOrigin.find('.profiler-results').parentElement, sameOrigin.window.document.body);
});

test('prefers document.currentScript over trailing spoof scripts, preserves connected permanent scripts, and resists DOM clobbering', async t => {
  const { posts, find, window } = await popup(t, { ids: 'a', path: '/real/mp/' }, w => {
    const real = w.document.getElementById('mini-profiler');
    real.src = '/real/mp/includes.js';
    // Append a trailing external spoof script so fallback alone would pick it.
    const spoof = w.document.createElement('script');
    spoof.id = 'mini-profiler';
    spoof.src = 'https://evil.test/includes.js';
    spoof.dataset.authorized = 'true';
    spoof.dataset.path = 'https://evil.test/mp/';
    w.document.body.appendChild(spoof);
    Object.defineProperty(w.document, 'currentScript', { configurable: true, get: () => real });

    const fakeSnapshots = w.document.createElement('div');
    fakeSnapshots.id = 'snapshots-data';
    fakeSnapshots.textContent = JSON.stringify({ page: 'overview', list: [{ name: 'x', url: 'javascript:alert(1)' }] });
    w.document.body.appendChild(fakeSnapshots);

    const fakeProfilerScript = w.document.createElement('script');
    fakeProfilerScript.id = 'profiler-data';
    fakeProfilerScript.type = 'application/json';
    fakeProfilerScript.textContent = '{}';
    w.document.body.appendChild(fakeProfilerScript);

    const img = w.document.createElement('img');
    img.setAttribute('name', 'profiler');
    w.document.body.appendChild(img);
    w.profiler = img;

    const clobberedApi = w.document.createElement('form');
    clobberedApi.setAttribute('name', 'MiniProfiler');
    const cleanUpInput = w.document.createElement('input');
    cleanUpInput.setAttribute('name', 'cleanUp');
    clobberedApi.appendChild(cleanUpInput);
    w.document.body.appendChild(clobberedApi);
    w.MiniProfiler = clobberedApi;

    const fullResultDiv = w.document.createElement('div');
    fullResultDiv.className = 'profiler-result-full';
    w.document.body.appendChild(fullResultDiv);
  });
  assert.equal(posts.length, 1);
  assert.equal(posts[0].url, 'https://example.test/real/mp/results');
  assert.equal(find('.snapshots-table'), null);
  assert.ok(find('.profiler-results'));

  // Re-evaluating a second script while the original permanent script stays connected preserves the badge.
  const firstApi = window.MiniProfiler;
  const second = window.document.createElement('script');
  second.id = 'mini-profiler';
  second.dataset.authorized = 'true';
  second.dataset.path = '/other/mp/';
  window.document.head.appendChild(second);
  Object.defineProperty(window.document, 'currentScript', { configurable: true, get: () => second });
  window.eval(bundle);
  assert.equal(window.MiniProfiler, firstApi);
  assert.equal(posts.length, 1);
});

test('allows an explicit CDN for CSS but resolves profiler paths locally', async t => {
  const cssUrl = 'https://cdn.test/profiler.css?v=1';
  const { api, find } = await popup(t, { path: '/mp', cssUrl });
  assert.equal(find('link[rel=stylesheet]').href, cssUrl);
  assert.equal(api.shareUrl('a'), 'https://example.test/mp/results?id=a');
});

test('keeps requests, stylesheet and links local despite a foreign base and disables replay for invalid mounts', async t => {
  const calls = [];
  const { posts, find, click } = await popup(t, {
    ids: 'a', path: '/app/mp/', cssUrl: '/app/mp/includes.css',
  }, w => {
    dialogSupport(w);
    const base = w.document.createElement('base');
    base.href = 'https://other.example/sub/';
    w.document.head.prepend(base);
    w.fetch = async url => {
      calls.push(String(url));
      return Response.json({ ...settings, scriptName: null });
    };
  });
  assert.equal(find('link[rel=stylesheet]').href, 'https://example.test/app/mp/includes.css');
  assert.equal(new URL(posts[0].url, 'https://other.example/sub/').href, 'https://example.test/app/mp/results');
  posts[0].finish({ ...page('a'), request_method: 'GET', request_path: '/a', name: '/a' });
  await tick();
  await click('.profiler-request');
  await click('.profiler-more-actions');
  assert.equal(find('dialog .profiler-share-profiler-results').href, 'https://example.test/app/mp/results?id=a');
  assert.equal(calls[0], 'https://example.test/app/mp/settings');
  // Invalid server mount (scriptName: null) disables GET replay rather than replaying at root.
  assert.equal(find('.profiler-run'), null);
});

test('caps concurrent result XHRs, drains FIFO across errors, deduplicates queued ids, and allows retries', async t => {
  const ids = Array.from({ length: 10 }, (_, i) => `r${i}`);
  const { posts, api, window } = await popup(t, {
    ids: ids.join(','), collapseResults: 'false', maxTraces: '20',
  });
  // Only 4 concurrent POST /results requests are started initially; the rest wait in the queue.
  assert.deepEqual(posts.map(p => p.params.get('id')), ['r0', 'r1', 'r2', 'r3']);
  assert.deepEqual([...api.fetchingIds], ids);

  // Deduplicates already-queued IDs and appends new ones at the end.
  api.fetchResultsExposed(['r5', 'r1', 'r10']);
  assert.equal(posts.length, 4);
  assert.deepEqual([...api.fetchingIds], [...ids, 'r10']);

  // Succeed, fail with 404, fail with invalid JSON, and fail with 500 — queue always drains without stalling.
  posts[0].finish(); // r0 ok -> starts r4
  assert.deepEqual(posts.map(p => p.params.get('id')), ['r0', 'r1', 'r2', 'r3', 'r4']);
  posts[1].finish(null, 404); // r1 404 -> starts r5
  posts[2].status = 200;
  posts[2].responseText = '<html>expired</html>';
  posts[2].onloadend(); // r2 invalid JSON -> starts r6
  posts[3].finish(null, 500); // r3 500 -> starts r7
  assert.deepEqual(posts.map(p => p.params.get('id')), ['r0', 'r1', 'r2', 'r3', 'r4', 'r5', 'r6', 'r7']);

  // Drain all remaining queued requests in FIFO order.
  for (let i = 4; i < posts.length; i++) posts[i].finish();
  assert.deepEqual(posts.map(p => p.params.get('id')), [...ids, 'r10']);
  assert.deepEqual([...api.fetchingIds], []);
  await tick();

  // Displayed results preserve FIFO order (excluding failed r1, r2, r3).
  assert.deepEqual(
    [...window.document.querySelectorAll('.profiler-request .profiler-name')].map(el => el.textContent),
    ['/r0', '/r4', '/r5', '/r6', '/r7', '/r8', '/r9', '/r10'],
  );

  // Failed IDs were not marked fetched and can be retried; already-fetched IDs are skipped.
  api.fetchResultsExposed(['r0', 'r1', 'r2', 'r3']);
  assert.deepEqual(posts.slice(11).map(p => p.params.get('id')), ['r1', 'r2', 'r3']);
});

test('pageTransition preserves queued downloads unless cancelPending is set, and Turbo keeps queued prefetches', async t => {
  let response;
  const { window, posts, api, find } = await popup(t, {
    ids: 'a0,a1,a2,a3,a4,a5', collapseResults: 'false', turboPermanent: 'true',
  }, w => {
    w.fetch = async () => response;
  });
  const dispatch = (name, detail) => window.document.dispatchEvent(new window.CustomEvent(`turbo:${name}`, { detail }));
  assert.deepEqual(posts.map(p => p.params.get('id')), ['a0', 'a1', 'a2', 'a3']);

  // SPA transition without cancelPending preserves both in-flight and queued requests.
  api.pageTransition();
  assert.deepEqual([...api.fetchingIds], ['a0', 'a1', 'a2', 'a3', 'a4', 'a5']);

  // Hover prefetch queues behind the 4 in-flight requests and old queued IDs.
  const url = 'https://example.test/next';
  response = { url, headers: new Headers({ 'X-MiniProfiler-Ids': 'pref' }) };
  await window.fetch(url, { headers: { 'X-Sec-Purpose': 'prefetch' } });
  assert.equal(posts.length, 4);
  assert.ok(api.fetchingIds.includes('pref'));

  // Visiting the prefetched URL cancels old in-flight + queued IDs without starting a4/a5, and starts pref immediately.
  dispatch('before-visit', { url });
  assert.deepEqual(posts.map(p => p.params.get('id')), ['a0', 'a1', 'a2', 'a3', 'pref']);
  assert.deepEqual([...api.fetchingIds], ['pref']);
  posts[4].finish();
  await tick();
  assert.equal(find('.profiler-request .profiler-name').textContent, '/pref');

  // Explicit cancelPending drops queued overflow IDs without firing XHRs for them.
  api.fetchResultsExposed(['b0', 'b1', 'b2', 'b3', 'b4', 'b5']);
  assert.equal(posts.length, 9);
  api.pageTransition({ cancelPending: true });
  assert.equal(posts.length, 9);
  assert.deepEqual([...api.fetchingIds], []);
});

test('captures client probes when IDs are accepted while preserving initial claim and keeping prefetch/discard probe-free', async t => {
  let nextResponse;
  let resolveOldRoute;
  const { window, posts, api } = await popup(t, {
    ids: 'init0,init1,init2,init3,init4', currentId: 'init0', turboPermanent: 'true',
  }, w => {
    Object.defineProperty(w.document, 'readyState', { value: 'interactive' });
    w.performance.timing = { toJSON: () => ({ loadEventEnd: 123 }) };
    w.mPt = { t: [{ n: 'boot', d: 10 }] };
    w.fetch = url => {
      if (url === '/old-route') return new Promise(resolve => { resolveOldRoute = resolve; });
      return Promise.resolve(nextResponse);
    };
  });

  // Early request before load queues without stealing initial navigation probes.
  nextResponse = { url: 'https://example.test/early', headers: new Headers({ 'X-MiniProfiler-Ids': 'early' }) };
  await window.fetch('/early');
  assert.equal(posts.length, 0);
  assert.equal(window.mPt.t.length, 1);

  // Load gives initial navigation first claim on probes and performance timing.
  window.dispatchEvent(new window.Event('load'));
  await tick();
  assert.deepEqual(posts.map(p => p.params.get('id')), ['init0', 'init1', 'init2', 'init3']);
  assert.equal(posts[0].params.get('clientProbes[0][n]'), 'boot');
  assert.equal(posts[0].params.get('clientPerformance[timing][loadEventEnd]'), '123');
  assert.equal(window.mPt.t.length, 0);

  // While init4 and early are queued behind 4 in-flight requests, record a new probe.
  window.mPt.t.push({ n: 'later', d: 42 });

  // Prefetch must remain probe-free and leave window.mPt untouched.
  nextResponse = { url: 'https://example.test/pref', headers: new Headers({ 'X-MiniProfiler-Ids': 'pref' }) };
  await window.fetch('https://example.test/pref', { headers: { 'X-Sec-Purpose': 'prefetch' } });
  assert.equal(window.mPt.t.length, 1);

  // Starting queued init4 must not steal the newer probe.
  posts[0].finish();
  assert.equal(posts[4].params.get('id'), 'init4');
  assert.equal(posts[4].params.get('clientProbes[0][n]'), null);
  assert.equal(window.mPt.t.length, 1);

  // Newer app request captures the probe when accepted into the queue, flushing mPt immediately.
  nextResponse = { url: 'https://example.test/app1', headers: new Headers({ 'X-MiniProfiler-Ids': 'app1' }) };
  await window.fetch('/app1');
  assert.equal(window.mPt.t.length, 0);

  // Record a subsequent probe and ensure older queued IDs and prefetch do not steal it.
  window.mPt.t.push({ n: 'afterApp1', d: 99 });
  posts[1].finish(); // starts early
  posts[2].finish(); // starts pref
  posts[3].finish(); // starts app1
  assert.deepEqual(posts.slice(5).map(p => p.params.get('id')), ['early', 'pref', 'app1']);
  assert.equal(posts[5].params.get('clientProbes[0][n]'), null);
  assert.equal(posts[6].params.get('clientProbes[0][n]'), null);
  assert.equal(posts[7].params.get('clientProbes[0][n]'), 'later');
  assert.equal(posts[7].params.get('clientProbes[0][d]'), '42');
  assert.ok(posts[7].params.get('clientPerformance[timing][navigationStart]'));
  assert.equal(window.mPt.t.length, 1);

  // Late response from a previous route is discarded (probe-free) and preserves newer probes.
  const oldFetch = window.fetch('/old-route');
  api.pageTransition({ cancelPending: true });
  resolveOldRoute(new Response('ok', { headers: { 'X-MiniProfiler-Ids': 'stale' } }));
  await oldFetch;
  assert.equal(posts.at(-1).params.get('id'), 'stale');
  assert.equal(posts.at(-1).params.get('clientProbes[0][n]'), null);
  assert.deepEqual(window.mPt.t, [{ n: 'afterApp1', d: 99 }]);
});

test('synchronous parameter or send throws free concurrency slots, stay retryable, and keep draining', async t => {
  let probeCalls = 0;
  let throwSendFor = new Set(['s1']);
  const { posts, api } = await popup(t, {
    ids: 'p0,p1,p2,p3,p4,p5', collapseResults: 'false', maxTraces: '20',
  }, w => {
    w.mPt = {
      results() {
        probeCalls++;
        if (probeCalls === 1) throw new Error('results failed');
        return [{ n: `probe${probeCalls}`, d: probeCalls }];
      },
      flush() {
        if (probeCalls === 2) throw new Error('flush failed');
      },
    };
    const origSend = w.XMLHttpRequest.prototype.send;
    w.XMLHttpRequest.prototype.send = function (body) {
      const id = new URLSearchParams(body).get('id');
      if (throwSendFor.has(id)) {
        throwSendFor.delete(id);
        throw new Error(`send failed for ${id}`);
      }
      return origSend.call(this, body);
    };
  });

  // p0 threw in mPt.results() and p1 threw in mPt.flush(); p2..p5 still fill all 4 slots.
  assert.deepEqual(posts.map(p => p.params.get('id')), ['p2', 'p3', 'p4', 'p5']);
  assert.deepEqual([...api.fetchingIds], ['p2', 'p3', 'p4', 'p5']);
  for (const post of [...posts]) post.finish();
  assert.deepEqual([...api.fetchingIds], []);

  // Failed probe IDs remained retryable.
  api.fetchResultsExposed(['p0', 'p1']);
  assert.deepEqual(posts.slice(4).map(p => p.params.get('id')), ['p0', 'p1']);
  posts[4].finish();
  posts[5].finish();

  // Synchronous throw inside XHR.send() must not leak a slot and must immediately drain s4, keeping s1 retryable.
  api.fetchResultsExposed(['s0', 's1', 's2', 's3', 's4', 's5']);
  assert.deepEqual(posts.slice(6).map(p => p.params.get('id')), ['s0', 's2', 's3', 's4']);
  assert.deepEqual([...api.fetchingIds], ['s0', 's2', 's3', 's4', 's5']);
  posts[6].finish(); // s0 finishes -> s5 starts
  assert.equal(posts.at(-1).params.get('id'), 's5');
  for (let i = 7; i < posts.length; i++) posts[i].finish();
  assert.deepEqual([...api.fetchingIds], []);

  // s1 remained retryable after its synchronous send failure.
  api.fetchResultsExposed(['s1']);
  assert.equal(posts.at(-1).params.get('id'), 's1');
  posts.at(-1).finish();
  assert.deepEqual([...api.fetchingIds], []);
});

