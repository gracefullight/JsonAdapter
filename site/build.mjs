import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';
import { renderPage } from './render.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, '..');
const outDir = join(root, 'site-dist');
const basePath = process.env.SITE_BASE_PATH || '/json-adapter/';

// The library build emits the IIFE bundle as dist/json-adapter.js (the
// name package.json declares). Ship it in the site under the same name.
const clientBundle = join(root, 'dist', 'json-adapter.js');
if (!existsSync(clientBundle)) {
  throw new Error('Missing dist/json-adapter.js — run `npm run build` first.');
}

// content.ts -> content.json for the renderer (both locales, one file).
await build({
  entryPoints: [join(here, 'content.ts')],
  bundle: true,
  format: 'esm',
  outfile: join(here, 'content.mjs'),
  logLevel: 'warning',
});
const contentModule = await import('./content.mjs');
writeFileSync(
  join(here, 'content.json'),
  JSON.stringify({ en: contentModule.en, ko: contentModule.ko }, null, 2),
);

rmSync(outDir, { recursive: true, force: true });
mkdirSync(join(outDir, 'assets'), { recursive: true });

const css = readFileSync(join(here, 'assets', 'site.css'), 'utf8');
writeFileSync(join(outDir, 'assets', 'site.css'), css);
copyFileSync(clientBundle, join(outDir, 'assets', 'json-adapter.js'));

const result = await build({
  entryPoints: [join(here, 'browser.ts')],
  bundle: true,
  format: 'iife',
  target: 'es2017',
  outfile: join(outDir, 'assets', 'site.js'),
  logLevel: 'warning',
});
if (result.errors.length > 0) {
  throw new Error('site bundle failed: ' + JSON.stringify(result.errors));
}

const pages = [
  'index',
  'setup',
  'read',
  'filters',
  'paging',
  'write',
  'batch',
  'idempotency',
  'uploads',
  'errors',
  'server',
];

const header = [
  '<a class="brand" href="' + basePath + '">JsonAdapter</a>',
  '<nav aria-label="Language">',
  '<a href="' + basePath + '">English</a>',
  '<a href="' + basePath + 'ko/">한국어</a>',
  '</nav>',
].join('\n');

for (const locale of ['en', 'ko']) {
  for (const slug of pages) {
    const html = renderPage({ locale, slug, basePath, header });
    const dir = locale === 'en' ? outDir : join(outDir, 'ko');
    mkdirSync(dir, { recursive: true });
    const file = slug === 'index' ? 'index.html' : slug + '/index.html';
    if (slug !== 'index') {
      mkdirSync(join(dir, slug), { recursive: true });
    }
    writeFileSync(join(dir, file), html);
  }
}

console.log('Built ' + pages.length + ' pages x2 locales into ' + outDir);
