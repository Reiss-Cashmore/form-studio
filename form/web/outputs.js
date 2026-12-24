// Head-revision outputs for the browser client (docs/plans/ipad/04-web-client.md §2.4, AGENTS.md rule 9).
// Pure helpers so tests can check them without a DOM; panels.js draws the list.

const FORMATS = {
  step: 'STEP', stp: 'STEP', stl: 'STL', '3mf': '3MF',
  gcode: 'GCODE', gco: 'GCODE', glb: 'GLB', obj: 'OBJ',
};

// Format badge from the file extension; unknown formats keep their own short label.
export function outputFormat(name) {
  const base = String(name || '').split('/').pop() || '';
  const i = base.lastIndexOf('.');
  const ext = i > 0 ? base.slice(i + 1).toLowerCase() : '';
  return FORMATS[ext] || (ext ? ext.toUpperCase() : 'FILE');
}

// Only the head's delivered files: never outputs/history/ and never the keyed cache or hidden index files.
export function isHeadOutput(file) {
  const rel = String(file || '').replace(/\\/g, '/').replace(/^\.\/+/, '').replace(/^\/+/, '');
  if (!rel) return false;
  const parts = rel.split('/');
  if (parts.some(p => !p || p === '.' || p === '..')) return false;
  if (parts[0] === 'outputs') parts.shift();
  if (!parts.length) return false;
  const banned = new Set(['history', 'cache', 'caches', 'artifacts', 'tmp', 'temp']);
  if (parts.some(p => banned.has(p.toLowerCase()) || p.startsWith('.') || p.startsWith('~'))) return false;
  return true;
}

// The files the panel may show, from GET /api/projects/<id>/outputs or a state's output_files.
export function headOutputFiles(payload) {
  const raw = Array.isArray(payload) ? payload
    : (payload && (payload.output_files || payload.files)) || [];
  const list = Array.isArray(raw) ? raw : (raw.files || []);
  return list.filter(f => f && typeof f === 'object' && isHeadOutput(f.file || f.name));
}

export function outputName(f) {
  return String((f && (f.file || f.name)) || '');
}

export function outputHref(pid, f) {
  const rel = outputName(f).replace(/^outputs\//, '').split('/').map(encodeURIComponent).join('/');
  return `/api/projects/${encodeURIComponent(pid)}/file/outputs/${rel}`;
}

export function fmtBytes(n) {
  const x = Number(n);
  if (!Number.isFinite(x) || x < 0) return '';
  if (x < 1024) return `${Math.round(x)} B`;
  if (x < 1024 * 1024) return `${Math.round(x / 1024)} kB`;
  if (x < 1024 * 1024 * 1024) return `${(x / (1024 * 1024)).toFixed(1)} MB`;
  return `${(x / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}
