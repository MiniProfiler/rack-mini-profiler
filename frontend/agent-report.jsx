import { useEffect, useLayoutEffect, useRef, useState } from 'preact/hooks';
import { copyIcon, doneIcon } from './icons.jsx';
import { request } from './settings.js';

// Read a saved profile as Markdown, without replaying its request. Rejects
// with a message for the user.
export async function fetchReport({ path, snapshotGroup }, id, detail, signal) {
  const params = new URLSearchParams({ id, format: 'md', detail });
  if (snapshotGroup) params.set('group', snapshotGroup);
  let message = 'Could not load the saved profile. It may have expired or access may have changed.';
  try {
    const response = await request(`${path}results?${params}`, signal);
    const marker = response.headers.get('X-MiniProfiler-Report');
    if (marker === 'error' && response.status === 422) {
      message = 'Full SQL exceeds the download limit. Try Default or Summary.';
    }
    if (!response.ok || marker !== '1' || !/^text\/markdown(?:;|$)/i.test(response.headers.get('Content-Type'))) {
      throw new Error();
    }
    return await (detail === 'high' ? response.blob() : response.text());
  } catch {
    throw new Error(message);
  }
}

// Don't put a potentially multi-megabyte SQL capture in the DOM.
export function saveReport(id, blob) {
  const link = document.createElement('a');
  link.href = URL.createObjectURL(blob);
  link.download = `profile-${id}.md`;
  link.click();
  setTimeout(() => URL.revokeObjectURL(link.href), 1000);
}

// Fill the clipboard from the copy event, so nothing has to be shown,
// selected or focused. The event only fires when copying is allowed. Don't
// use the command's result: WebKit returns false even after a successful copy.
function copyWithCommand(text) {
  let copied = false;
  function fill(event) {
    event.clipboardData.setData('text/plain', text);
    event.preventDefault();
    event.stopImmediatePropagation();
    copied = true;
  }
  window.addEventListener('copy', fill, true);
  try {
    document.execCommand?.('copy');
  } finally {
    window.removeEventListener('copy', fill, true);
  }
  return copied;
}

// Safari only allows clipboard writes that start during the click, so hand it
// the pending report instead of waiting for the response.
async function copyReport(report) {
  try {
    if (typeof ClipboardItem === 'function') {
      const blob = report.then(text => new Blob([text], { type: 'text/plain' }));
      await navigator.clipboard.write([new ClipboardItem({ 'text/plain': blob })]);
    } else {
      await navigator.clipboard.writeText(await report);
    }
  } catch {
    // Plain HTTP pages have no clipboard API. A failed report rejects again here.
    if (!copyWithCommand(await report)) {
      throw new Error('Your browser blocked the clipboard. Open ••• to show the report instead.');
    }
  }
}

const choices = [
  ['summary', 'Copy summary', 'up to 3 KiB', 'Totals, N+1s, top timers and queries'],
  ['default', 'Copy default', 'up to 24 KiB', 'Longer caller chains and more queries'],
  ['high', 'Download full SQL', '.md file', 'Every query. May contain sensitive values'],
];

export function AgentReport({ id, options }) {
  const split = useRef(null);
  const main = useRef(null);
  const toggle = useRef(null);
  const [open, setOpen] = useState(false);
  const [status, setStatus] = useState(null);
  const [error, setError] = useState('');

  useEffect(() => {
    if (!status || status.busy) return;
    const timer = setTimeout(() => setStatus(null), 2000);
    return () => clearTimeout(timer);
  }, [status]);

  function leave(target) {
    if (target && !split.current.contains(target)) setOpen(false);
  }

  useLayoutEffect(() => {
    if (!open) return;
    const outside = event => leave(event.target);
    // The badge dismisses one level on keyup. Close just the menu first.
    function escape(event) {
      if (event.key !== 'Escape') return;
      event.stopPropagation();
      setOpen(false);
      toggle.current.focus({ preventScroll: true });
    }
    document.addEventListener('click', outside, true);
    document.addEventListener('keyup', escape, true);
    return () => {
      document.removeEventListener('click', outside, true);
      document.removeEventListener('keyup', escape, true);
    };
  }, [open]);

  // Closing the queries doesn't cancel a copy the user asked for.
  async function run(detail) {
    setOpen(false);
    if (status?.busy) return;
    const save = detail === 'high';
    setError('');
    setStatus({ label: save ? 'Downloading…' : 'Copying…', busy: true });
    try {
      const report = fetchReport(options, id, detail);
      if (save) saveReport(id, await report);
      else await copyReport(report);
      setStatus({ label: save ? 'Downloaded' : 'Copied' });
    } catch (failure) {
      setStatus(null);
      setError(failure.message);
    }
  }

  function choose(detail) {
    // The main button shows the outcome, and the chosen item is about to go.
    main.current.focus({ preventScroll: true });
    run(detail);
  }

  return (
    <div class="profiler-agent-report">
      {error && <span role="alert">{error}</span>}
      <div class="profiler-split" ref={split} onFocusOut={event => leave(event.relatedTarget)}>
        <button type="button" class="profiler-action profiler-copy-report" ref={main} aria-live="polite"
          aria-disabled={!!status?.busy} data-status={status?.label} title="Default report, up to 24 KiB"
          onClick={() => run('default')}>
          <span>{copyIcon}<span>Copy <span class="profiler-wide">agent </span>report</span></span>
          {status && <span>{!status.busy && doneIcon}{status.label}</span>}
        </button>
        <button type="button" class="profiler-action profiler-report-sizes" ref={toggle} aria-expanded={open}
          aria-label="Choose agent report size" title="Summary, Default or Full SQL" onClick={() => setOpen(!open)}>
          <span class="profiler-chevron" aria-hidden="true" />
        </button>
        {open && (
          <div class="profiler-report-menu">
            {choices.map(([detail, label, size, description]) => (
              <button type="button" class="profiler-action" onClick={() => choose(detail)}>
                <span>{label}</span> <span class="profiler-unit">{size}</span>{' '}
                <span class="profiler-unit">{description}</span>
              </button>
            ))}
          </div>
        )}
      </div>
    </div>
  );
}
