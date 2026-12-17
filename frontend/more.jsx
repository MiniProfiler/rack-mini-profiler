import { useLayoutEffect, useRef, useState } from 'preact/hooks';
import { safePath } from './options.js';
import { CopyButton } from './queries.jsx';

const reports = [
  ['trace-exceptions', 'Trace exceptions'],
  ['flamegraph', 'Flamegraph'],
];
const advancedReports = [
  ['profile-memory', 'Memory allocations'],
  ['profile-gc', 'Garbage collection'],
  ['analyze-memory', 'Heap analysis'],
  ['env', 'Rack environment'],
];

// Only an explicit report action should repeat a request. Never turn a POST
// or an arbitrary display name from a saved profile into a GET.
function reportUrl(page, settings) {
  const path = page.request_path;
  if (page.request_method !== 'GET' || !path?.startsWith('/') || /[\\\r\n\t]|^\/\//.test(path)) return;
  if (typeof settings.scriptName !== 'string') return;
  const mount = safePath(settings.scriptName || '/');
  if (!mount) return;
  const request = page.name?.startsWith(`${path}?`) ? page.name : path;
  const url = new URL(mount.replace(/\/+$/, '') + request);
  if (url.origin !== location.origin) return;
  url.searchParams.delete(settings.parameter);
  return url;
}

function request(url, signal, action, body) {
  const headers = {};
  if (body) headers['X-Requested-With'] = 'XMLHttpRequest';
  if (action) headers['X-Rack-Mini-Profiler'] = action;
  if (action === 'flamegraph') headers.Accept = 'application/vnd.rack-mini-profiler+json';
  return fetch(url, {
    method: body ? 'POST' : 'GET', body, headers, signal,
    mode: 'same-origin', redirect: 'error', cache: 'no-store',
  });
}

function Flamegraph({ graph, path }) {
  const viewer = useRef(null);
  useLayoutEffect(() => {
    const url = URL.createObjectURL(new Blob([JSON.stringify(graph)], { type: 'text/plain' }));
    viewer.current.src = `${path}speedscope/index.html#profileURL=${encodeURIComponent(url)}`;
    return () => URL.revokeObjectURL(url);
  }, [graph, path]);
  return <iframe title="Flamegraph" ref={viewer} />;
}

const traceHints = {
  off: 'Off skips stack capture on future requests but keeps SQL timings and counts.',
  on: 'On captures a stack per qualifying query. This can be costly with many queries.',
  normal: 'Normal captures the stack, then applies your app’s filters to keep relevant frames.',
  full: 'Full ignores frame filters and keeps the entire stack, including framework and gem code.',
};

function Backtraces({ level, busy, onChange }) {
  const [hover, setHover] = useState(null);
  const [focus, setFocus] = useState(null);
  const enabled = level !== 'none';
  const [detail, setDetail] = useState('normal');
  const hint = hover || focus;

  function choose(choice) {
    if (choice === 'off') {
      setDetail(level);
      onChange('none');
    } else {
      onChange(choice === 'on' ? detail : choice);
    }
  }

  function group(label, choices, selected) {
    return (
      <div class="profiler-setting">
        <strong>{label}</strong>
        <div role="group" aria-label={label}>
          {choices.map(choice => (
            <button type="button" class="profiler-action" aria-pressed={choice === selected}
              aria-disabled={busy} aria-description={traceHints[choice]}
              onMouseEnter={() => setHover(choice)} onMouseLeave={() => setHover(null)}
              onFocus={() => setFocus(choice)} onBlur={() => setFocus(null)}
              onClick={() => { if (!busy && choice !== selected) choose(choice); }}>
              {choice}
            </button>
          ))}
        </div>
      </div>
    );
  }

  return (
    <>
      {group('SQL backtraces', ['off', 'on'], enabled ? 'on' : 'off')}
      {enabled && group('Trace detail', ['normal', 'full'], level)}
      <div class="profiler-more-note profiler-trace-hint">
        {traceHints[hint || (enabled ? level : 'off')]}
      </div>
    </>
  );
}

function MoreDialog({ page, options, onClose }) {
  const { path, snapshotGroup: group, snapshotsSupported, flamegraphsSupported } = options;
  const [detail, setDetail] = useState('default');
  const preview = useRef(null);
  const dialog = useRef(null);
  const pending = useRef(null);
  const backdrop = useRef(false);
  const [settings, setSettings] = useState(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [report, setReport] = useState(null);
  const back = useRef(null);
  const [action, setAction] = useState('trace-exceptions');
  const target = settings && reportUrl(page, settings);
  const choices = settings?.advanced ? [...reports, ...advancedReports] : reports;

  async function run(task, message) {
    if (busy) return;
    const controller = new AbortController();
    pending.current = controller;
    setBusy(true);
    setError('');
    try {
      await task(controller.signal);
    } catch {
      if (!controller.signal.aborted) setError(message);
    } finally {
      setBusy(false);
    }
  }

  function loadSettings(change) {
    return run(async signal => {
      const response = await request(`${path}settings`, signal, null, change && new URLSearchParams(change));
      if (!response.ok) throw new Error();
      const data = await response.json();
      if (typeof data.enabled !== 'boolean' || !data.parameter) throw new Error();
      setSettings(previous => ({ ...previous, ...data }));
    }, change ? 'Could not save this setting. Try again.' : 'Could not load profiler settings.');
  }

  function agentReport() {
    const params = new URLSearchParams({ id: page.id, format: 'md', detail });
    if (group) params.set('group', group);
    run(async signal => {
      const response = await request(`${path}results?${params}`, signal);
      const marker = response.headers.get('X-MiniProfiler-Report');
      if (marker === 'error' && response.status === 422) {
        setError('Full SQL exceeds the download limit. Try Default or Summary.');
        return;
      }
      if (!response.ok || marker !== '1' || !/^text\/markdown(?:;|$)/i.test(response.headers.get('Content-Type'))) {
        throw new Error();
      }
      if (detail === 'high') {
        // Don't put a potentially multi-megabyte SQL capture in the DOM.
        const blob = await response.blob();
        if (signal.aborted) return;
        const link = document.createElement('a');
        link.href = URL.createObjectURL(blob);
        link.download = `profile-${page.id}.md`;
        link.click();
        setTimeout(() => URL.revokeObjectURL(link.href), 1000);
      } else {
        setReport({ title: detail === 'summary' ? 'Agent summary' : 'Agent report', markdown: true, text: await response.text() });
      }
    }, 'Could not load the saved profile. It may have expired or access may have changed.');
  }

  function runReport() {
    const title = choices.find(([value]) => value === action)[1];
    run(async signal => {
      const response = await request(target, signal, action);
      if (response.headers.get('X-MiniProfiler-Report') !== '1') throw new Error();
      const type = response.headers.get('Content-Type') || '';
      if (action === 'flamegraph' && response.ok && type.startsWith('application/json')) {
        const graph = await response.json();
        if (!graph.frames) throw new Error();
        if (graph.samples) setReport({ title, graph });
        else setReport({ title, text: 'No samples recorded. Try a slower request or a shorter sampling interval.' });
      } else if (type.startsWith('text/plain')) {
        // Missing optional gems also return a plain-text explanation.
        setReport({ title, text: await response.text() });
      } else {
        throw new Error();
      }
    }, 'No report was returned. Check the request and your profiling permissions.');
  }

  useLayoutEffect(() => {
    const element = dialog.current;
    element.showModal();
    // The badge dismisses one level on keyup. Keep Escape in this layer
    // even when disabling a control or switching reports moved focus to body.
    function escape(event) {
      if (event.key !== 'Escape') return;
      event.preventDefault();
      event.stopPropagation();
      if (event.type === 'keyup') {
        if (back.current) back.current.click();
        else onClose();
      }
    }
    document.addEventListener('keydown', escape, true);
    document.addEventListener('keyup', escape, true);
    loadSettings();
    return () => {
      document.removeEventListener('keydown', escape, true);
      document.removeEventListener('keyup', escape, true);
      pending.current?.abort();
      element.close();
    };
  }, []);

  useLayoutEffect(() => {
    (back.current || dialog.current.querySelector('.profiler-close')).focus({ preventScroll: true });
  }, [report]);

  return (
    <dialog ref={dialog} class="profiler-more" aria-label="Mini Profiler" data-report={!!report}
      onPointerDown={event => { backdrop.current = event.target === dialog.current; }}
      onClick={event => { if (backdrop.current && event.target === dialog.current) onClose(); }}
      onCancel={event => {
        event.preventDefault();
        if (report) setReport(null);
        else onClose();
      }}>
      <div>
        <div class="profiler-more-header">
          {report && <button type="button" class="profiler-action" ref={back} onClick={() => setReport(null)}>Back</button>}
          <strong>{report?.title || 'Mini Profiler'}</strong>
          {report?.markdown && <CopyButton label="Markdown" text={report.text} target={preview} />}
          {busy && <span role="status">{settings ? 'Working…' : 'Loading…'}</span>}
          <button type="button" class="profiler-action profiler-close" aria-label="Close dialog"
            title="Close" onClick={onClose}>×</button>
        </div>
        {report?.commands ? (
          <div class="profiler-command-list" tabIndex="0">
            Append a query parameter or use the X-Rack-Mini-Profiler header.
            {Object.entries(settings.commands).map(([command, description]) => (
              <div><code>?{settings.parameter}={command}</code>{description}</div>
            ))}
          </div>
        ) : report ? (
          report.graph ? <Flamegraph graph={report.graph} path={path} /> : <pre ref={preview} tabIndex="0">{report.text}</pre>
        ) : (
          <div class="profiler-more-body">
            {settings && (
              <>
                <div class="profiler-setting">
                  <strong>Session profiling</strong>
                  {settings.globallyEnabled === false ? <span>Disabled by the application</span> : (
                    <button type="button" class="profiler-action" aria-disabled={busy}
                      onClick={() => loadSettings({ enabled: !settings.enabled })}>
                      {settings.enabled ? 'Disable' : 'Enable'}
                    </button>
                  )}
                </div>
                <Backtraces level={settings.backtrace} busy={busy} onChange={backtrace => loadSettings({ backtrace })} />
                {settings.globallyEnabled !== false && !settings.enabled && (
                  <div class="profiler-more-note">
                    Profiling is off. After leaving this page, use ?{settings.parameter}=enable to turn it back on.
                  </div>
                )}
                {page.id && (
                  <div class="profiler-reports profiler-agent">
                    <strong>Agent report</strong>
                    <div class="profiler-more-note">
                      {detail === 'high' ? 'Downloads captured SQL, which may contain sensitive values.' : 'Markdown from this saved request. No replay.'}
                    </div>
                    <div class="profiler-setting">
                      <select aria-label="Agent report detail" value={detail} disabled={busy} onChange={event => setDetail(event.currentTarget.value)}>
                        <option value="summary">Summary (3 KiB)</option>
                        <option value="default">Default (24 KiB)</option>
                        <option value="high">Full SQL</option>
                      </select>
                      <button type="button" class="profiler-action" aria-disabled={busy} onClick={agentReport}>
                        {detail === 'high' ? 'Download' : 'Preview'}
                      </button>
                    </div>
                  </div>
                )}
                {settings.enabled && target && (
                  <div class="profiler-reports">
                    <strong>Run a new request</strong>
                    <code>GET {target.pathname}{target.search}</code>
                    <div class="profiler-setting">
                      <select aria-label="Report" value={action} disabled={busy} onChange={event => setAction(event.currentTarget.value)}>
                        {choices.map(([value, name]) => <option value={value}>{name}</option>)}
                      </select>
                      <button type="button" class="profiler-action profiler-run" aria-disabled={busy} onClick={runReport}>Run report</button>
                    </div>
                  </div>
                )}
              </>
            )}
            {error && (
              <div role="alert">
                {error} {!settings && <button type="button" class="profiler-action" onClick={() => loadSettings()}>Retry</button>}
              </div>
            )}
            {settings?.enabled && !target && <div class="profiler-more-note">Running a new request requires a recorded GET.</div>}
            <div class="profiler-more-links">
              <a href={`${path}results?id=${encodeURIComponent(page.id)}`} class="profiler-share-profiler-results"
                target="_blank" rel="noopener noreferrer">Share</a>
              {snapshotsSupported && <a class="profiler-snapshots-page-link" href={`${path}snapshots`}>Snapshots</a>}
              {flamegraphsSupported && (
                <a class="profiler-flamegraphs-page-link" href={`${path}flamegraphs`}>Flamegraph history</a>
              )}
              {settings?.commands && (
                <button type="button" class="profiler-action profiler-commands" disabled={busy}
                  onClick={() => setReport({ title: 'All commands', commands: true })}>
                  All commands
                </button>
              )}
            </div>
          </div>
        )}
      </div>
    </dialog>
  );
}

export function More({ page, options }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <button type="button" class="profiler-action profiler-more-actions" aria-haspopup="dialog" aria-label="More options"
        title="More options" onClick={() => setOpen(true)}>•••</button>
      {open && <MoreDialog page={page} options={options} onClose={() => setOpen(false)} />}
    </>
  );
}
