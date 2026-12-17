import { readFileSync } from 'node:fs';
import { JSDOM } from 'jsdom';

// Exercise exactly what the gem serves, including the classic-script entry
// point. No framework test renderer or Vite server is involved.
export const bundle = readFileSync('lib/html/includes.js', 'utf8');
const css = readFileSync('lib/html/includes.css', 'utf8');

// jsdom has no modal dialogs; enough to drive the more dialog.
export function dialogSupport(window) {
  window.HTMLDialogElement.prototype.showModal = function () {
    this.trigger = window.document.activeElement;
    this.open = true;
    this.querySelector('button').focus();
  };
  window.HTMLDialogElement.prototype.close = function () {
    this.open = false;
    this.trigger.focus();
  };
}

export async function loadProfiler(t, { page, snapshots, settings, setup, url = 'https://example.test/' } = {}) {
  const { window } = new JSDOM('<!doctype html><head><script id="mini-profiler"></script></head><body></body>', {
    url, runScripts: 'outside-only',
  });
  t.after(() => {
    window.MiniProfiler?.cleanUp();
    window.close();
  });
  const { document } = window;
  const style = document.createElement('style');
  style.textContent = css;
  document.head.appendChild(style);
  Object.assign(document.getElementById('mini-profiler').dataset, {
    authorized: 'true', path: '/mini-profiler-resources/', cssUrl: '/mini-profiler-resources/includes.css',
    ...settings,
  });
  if (page) {
    const data = document.head.appendChild(document.createElement('script'));
    data.type = 'application/json';
    data.id = 'profiler-data';
    data.textContent = JSON.stringify(page);
    document.body.appendChild(document.createElement('div')).className = 'profiler-result-full';
  }
  if (snapshots) {
    document.body.className = 'mp-snapshots';
    const data = document.body.appendChild(document.createElement('div'));
    data.id = 'snapshots-data';
    data.textContent = JSON.stringify(snapshots);
  }
  setup?.(window);
  await new Promise(resolve => window.addEventListener('load', resolve, { once: true }));
  window.eval(bundle);
  return window;
}
