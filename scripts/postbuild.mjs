import { existsSync, readFileSync, writeFileSync } from 'node:fs';

const dtsPath = 'dist/types/index.d.ts';
if (!existsSync(dtsPath)) {
  console.error('Missing ' + dtsPath);
  process.exit(1);
}

let dts = readFileSync(dtsPath, 'utf8');
if (!dts.includes('export as namespace db;')) {
  // Place after imports/types block top-level is fine; keep near top.
  const lines = dts.split('\n');
  // Insert after the last import line if present, else at top.
  let insertAt = 0;
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].startsWith('import ')) {
      insertAt = i + 1;
    }
  }
  lines.splice(insertAt, 0, '', 'export as namespace db;');
  dts = lines.join('\n');
  writeFileSync(dtsPath, dts);
  console.log('Added export as namespace db to ' + dtsPath);
} else {
  console.log('export as namespace db already present');
}
