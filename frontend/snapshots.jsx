import { formatDuration, timestampToRelative } from './format.js';
import { safeLocalUrl } from './options.js';

function SnapshotLink({ url, children }) {
  const href = safeLocalUrl(url);
  return href ? <a href={href}>{children}</a> : children;
}

function SnapshotGroups({ data }) {
  const list = data.list || [];
  if (!list.length) {
    let hint = 'Requests profiled for the speed badge are not sampled. Try a request without a profiling cookie in :allow_authorized mode. Only 2xx responses are saved.';
    if (data.snapshot_every_n_requests <= 0) {
      hint = 'Sampling is disabled. Set snapshot_every_n_requests to a positive number to enable it.';
    } else if (data.transporting) {
      hint = 'Snapshots are sent to the configured destination instead of being stored here.';
    }
    return <><h2>No snapshots exist</h2><p>{hint}</p></>;
  }
  return (
    <table class="snapshots-table">
      <thead>
        <tr>
          <th>Requests Group</th>
          <th>Worst Time (ms)</th>
          <th>Best Time (ms)</th>
          <th>No. of Snapshots</th>
        </tr>
      </thead>
      <tbody>
        {list.map(group => (
          <tr key={group.name}>
            <td class="request-group"><SnapshotLink url={group.url}>{group.name}</SnapshotLink></td>
            <td>{formatDuration(group.worst_score)}</td>
            <td>{formatDuration(group.best_score)}</td>
            <td>{group.snapshots_count}</td>
          </tr>
        ))}
      </tbody>
    </table>
  );
}

export function Snapshots({ data, hiddenCustomFields }) {
  if (data.page === 'overview') return <SnapshotGroups data={data} />;
  const list = data.list || [];
  if (!list.length) return <h2>No snapshots for {data.group_name}</h2>;

  const names = new Set(list.flatMap(row => Object.keys(row.custom_fields || {})));
  const fields = [...names].filter(name => !hiddenCustomFields.includes(name.toLowerCase())).sort();
  return (
    <>
      <h2>Snapshots for {data.group_name}</h2>
      <table class="snapshots-table">
        <thead>
          <tr>
            <th>ID</th>
            <th>Duration (ms)</th>
            <th>SQL Count</th>
            {fields.map(field => <th key={field}>{field}</th>)}
            <th>Age</th>
          </tr>
        </thead>
        <tbody>
          {list.map(row => (
            <tr key={row.id}>
              <td><SnapshotLink url={row.url}>{row.id}</SnapshotLink></td>
              <td>{formatDuration(row.duration)}</td>
              <td>{row.sql_count}</td>
              {fields.map(field => (
                <td key={field}>{String(row.custom_fields?.[field] ?? '')}</td>
              ))}
              <td>{row.timestamp ? timestampToRelative(row.timestamp) : ''}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </>
  );
}
