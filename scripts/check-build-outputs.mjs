import { existsSync, readFileSync } from 'node:fs';

const pkg = JSON.parse(readFileSync('package.json', 'utf8'));

const paths = new Set();
function add(value) {
  if (typeof value === 'string') {
    paths.add(value.replace(/^\.\//, ''));
  } else if (Array.isArray(value)) {
    value.forEach(add);
  } else if (value && typeof value === 'object') {
    Object.values(value).forEach(add);
  }
}

for (const field of [
  'main',
  'module',
  'browser',
  'unpkg',
  'jsdelivr',
  'types',
]) {
  add(pkg[field]);
}
add(pkg.exports);
add(pkg.bin);

const missing = [...paths].filter((path) => !existsSync(path));
if (missing.length > 0) {
  console.error(
    'package.json names files that do not exist after the build:\n' +
      missing.map((path) => '  - ' + path).join('\n'),
  );
  process.exit(1);
}
console.log('All ' + paths.size + ' paths named in package.json exist.');
