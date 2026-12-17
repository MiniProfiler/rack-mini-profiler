import { useLayoutEffect, useRef } from 'preact/hooks';
import { formatDuration, formatOffset } from './format.js';

const percent = fraction => `${fraction * 100}%`;

function align(at) {
  if (at < 0.12) return 'start';
  return at > 0.88 ? 'end' : 'center';
}

// Labels sit under their marks when they fit and wrap as a plain list when
// they would collide or spill out of a narrow popup.
function Milestones({ marks }) {
  const list = useRef(null);
  useLayoutEffect(() => {
    const element = list.current;
    let width = -1;
    function fit() {
      const box = element.getBoundingClientRect();
      if (box.width === width) return;
      width = box.width;
      element.classList.remove('profiler-client-flow');
      const rects = [...element.children].map(child => child.getBoundingClientRect());
      const clash = rects.some((rect, index) =>
        rect.left < box.left - 1 || rect.right > box.right + 1 || (index > 0 && rect.left < rects[index - 1].right + 8));
      element.classList.toggle('profiler-client-flow', clash);
    }
    fit();
    const observer = typeof ResizeObserver === 'function' ? new ResizeObserver(fit) : null;
    observer?.observe(element);
    return () => observer?.disconnect();
  }, [marks]);

  return (
    <div class="profiler-client-milestones" ref={list}>
      {marks.map(mark => (
        <span key={mark.labels.join()} class="profiler-client-milestone" data-align={align(mark.at)}
          style={{ '--at': percent(mark.at) }}>
          <span class="profiler-label">{mark.labels.join(' · ')}</span>{' '}
          <span class="profiler-number">{[...new Set(mark.values.map(formatOffset))].join(' · ')}</span>
        </span>
      ))}
    </div>
  );
}

function Events({ groups }) {
  return (
    <div class="profiler-client-events">
      {groups.map(({ title, events }) => (
        <div key={title} class="profiler-client-group">
          <div class="profiler-unit">{title}</div>
          <dl>
            {events.map(event => (
              <div key={`${event.label}-${event.start}`} class="profiler-client-event">
                <dt>
                  <i class={`profiler-client-dot profiler-phase-${event.phase ?? 'probe'}`} aria-hidden="true" />
                  {event.label}
                </dt>
                <dd>
                  <span class="profiler-number">{formatOffset(event.start)}</span>
                  {event.duration >= 1 && <span class="profiler-unit"> {formatDuration(event.duration)} ms</span>}
                </dd>
              </div>
            ))}
          </dl>
        </div>
      ))}
    </div>
  );
}

// A to-scale bar of the page load, its key milestones and, on request, every
// browser event. Probes alone have no phases, so they're always listed.
export function ClientTimings({ timeline: { total, segments, milestones, groups }, expanded }) {
  const summary = segments.map(segment => `${segment.label} ${formatOffset(segment.end - segment.start)} ms`).join(', ');
  return (
    <div class="profiler-client-timings">
      <div class="profiler-client-head">
        <span class="profiler-unit">Client</span>
        {segments.length > 0 && (
          <span class="profiler-client-total">
            loaded in <span class="profiler-number">{formatOffset(total)}</span> ms
          </span>
        )}
      </div>
      {segments.length > 0 && (
        <>
          <div class="profiler-client-track" role="img" aria-label={summary}>
            {segments.map(segment => (
              <span key={segment.key} class={`profiler-client-segment profiler-phase-${segment.key}`}
                style={{ width: percent((segment.end - segment.start) / total) }}
                title={`${segment.label}: ${formatOffset(segment.start)}–${formatOffset(segment.end)} ms`} />
            ))}
            {milestones.map(mark => (
              <i key={mark.labels.join()} class="profiler-client-mark" style={{ left: percent(mark.at) }} />
            ))}
          </div>
          <Milestones marks={milestones} />
          <div class="profiler-client-legend" aria-hidden="true">
            {segments.map((segment, index) => (
              <span key={segment.key}>
                <i class={`profiler-client-dot profiler-phase-${segment.key}`} />
                {segment.label} <span class="profiler-number">{formatOffset(segment.end - segment.start)}</span>
                {index === segments.length - 1 && ' ms'}
              </span>
            ))}
          </div>
        </>
      )}
      {(expanded || !segments.length) && <Events groups={groups} />}
    </div>
  );
}
