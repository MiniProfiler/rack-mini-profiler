import { formatDuration, timestampToRelative } from './format.js';

function SnapshotGroups({ list }) {
  if (!list.length) return <h2>No snapshots exist</h2>;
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
            <td class="request-group"><a href={group.url}>{group.name}</a></td>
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
  const list = data.list || [];
  if (data.page === 'overview') return <SnapshotGroups list={list} />;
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
              <td><a href={row.url}>{row.id}</a></td>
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
