export function request(url, signal, action, body) {
  const headers = {};
  if (body) headers['X-Requested-With'] = 'XMLHttpRequest';
  if (action) headers['X-Rack-Mini-Profiler'] = action;
  if (action === 'flamegraph') headers.Accept = 'application/vnd.rack-mini-profiler+json';
  return fetch(url, {
    method: body ? 'POST' : 'GET', body, headers, signal,
    mode: 'same-origin', redirect: 'error', cache: 'no-store',
  });
}

// Read the session settings, or save one when `change` is given.
export async function fetchSettings(path, signal, change) {
  const response = await request(`${path}settings`, signal, null, change && new URLSearchParams(change));
  if (!response.ok) throw new Error();
  const data = await response.json();
  if (typeof data.enabled !== 'boolean' || !data.parameter) throw new Error();
  return data;
}
