import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));

// Read lazily: build.mjs generates content.json before rendering, but
// this module is imported (statically) before that step runs.
let cachedContent = null;
function loadContent() {
  if (!cachedContent) {
    cachedContent = JSON.parse(
      readFileSync(join(here, 'content.json'), 'utf8'),
    );
  }
  return cachedContent;
}

const NAV_ORDER = [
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

const PAGE_EXAMPLES = {
  index: [],
  setup: [],
  read: ['read-get', 'read-body'],
  filters: ['filters'],
  paging: ['paging', 'paging-total-false', 'keyset', 'keyset-walk'],
  write: ['write'],
  batch: ['batch', 'batch-rollback', 'batch-read'],
  idempotency: ['idempotency'],
  uploads: ['uploads'],
  errors: ['errors', 'request-ids'],
  server: [],
};

function esc(value) {
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function pageUrl(basePath, locale, slug) {
  const prefix = locale === 'ko' ? basePath + 'ko/' : basePath;
  return slug === 'index' ? prefix : prefix + slug + '/';
}

function alternates(basePath, slug) {
  return (
    '<link rel="alternate" hreflang="en" href="' +
    esc(pageUrl(basePath, 'en', slug)) +
    '" />\n' +
    '<link rel="alternate" hreflang="ko" href="' +
    esc(pageUrl(basePath, 'ko', slug)) +
    '" />\n'
  );
}

function nav(localeContent, locale, slug, basePath) {
  const items = NAV_ORDER.map((name) => {
    const text = localeContent.pages[name];
    const current = name === slug ? ' aria-current="page"' : '';
    return (
      '<li><a href="' +
      esc(pageUrl(basePath, locale, name)) +
      '"' +
      current +
      '>' +
      esc(text.title) +
      '</a></li>'
    );
  });
  return '<nav aria-label="Pages"><ul>\n' + items.join('\n') + '\n</ul></nav>';
}

function exampleBlock(localeContent, key) {
  const code = localeContent.examples[key] || '';
  return (
    '<section class="example" data-example="' +
    esc(key) +
    '">\n' +
    '<label class="code-label" for="code-' +
    esc(key) +
    '">' +
    esc(key) +
    '</label>\n' +
    '<textarea id="code-' +
    esc(key) +
    '" class="code" rows="9" spellcheck="false">' +
    esc(code) +
    '</textarea>\n' +
    '<div class="example-actions">\n' +
    '<button type="button" class="run">' +
    esc(localeContent.run) +
    '</button>\n' +
    '<button type="button" class="reset-code">' +
    esc(localeContent.reset) +
    '</button>\n' +
    '</div>\n' +
    '<div class="exchange" aria-live="polite"></div>\n' +
    '</section>'
  );
}

function serverSideBlocks(localeContent) {
  const side = localeContent.serverSide;
  const block = (title, code) =>
    '<h3>' +
    esc(title) +
    '</h3>\n<pre><code>' +
    esc(code) +
    '</code></pre>';
  return (
    block('PHP — src/adapters/php', side.php) +
    '\n' +
    block('.NET — src/adapters/cs', side.csharp) +
    '\n' +
    block('JSP — src/adapters/jsp', side.jsp) +
    '\n' +
    block('Classic ASP — src/adapters/asp', side.asp) +
    '\n<p>' +
    esc(side.footer) +
    '</p>'
  );
}

export function renderPage({ locale, slug, basePath, header }) {
  const localeContent = loadContent()[locale];
  const page = localeContent.pages[slug];
  const langAttr = locale === 'ko' ? 'ko' : 'en';
  const paragraphs = page.paragraphs
    .map((text) => '<p>' + esc(text) + '</p>')
    .join('\n');
  const examples = (PAGE_EXAMPLES[slug] || [])
    .map((key) => exampleBlock(localeContent, key))
    .join('\n');
  const server = slug === 'server' ? serverSideBlocks(localeContent) : '';
  const repoBase = 'https://github.com/gracefullight/json-adapter';
  return (
    '<!doctype html>\n' +
    '<html lang="' +
    langAttr +
    '">\n<head>\n' +
    '<meta charset="utf-8" />\n' +
    '<meta name="viewport" content="width=device-width, initial-scale=1" />\n' +
    '<title>' +
    esc(page.title) +
    ' — JsonAdapter</title>\n' +
    alternates(basePath, slug) +
    '<link rel="stylesheet" href="' +
    esc(basePath) +
    'assets/site.css" />\n' +
    '</head>\n<body data-locale="' +
    locale +
    '" data-base-path="' +
    esc(basePath) +
    '">\n' +
    '<header>\n' +
    header +
    '\n<p class="simulated-note" role="note">' +
    esc(localeContent.simulatedNote) +
    ' <a href="' +
    repoBase +
    '/blob/main/docs/backend-contract.md">docs/backend-contract.md</a>' +
    ' · <a href="' +
    repoBase +
    '/tree/main/src/adapters">src/adapters</a>' +
    ' · <a href="' +
    repoBase +
    '/tree/main/examples/quickstart-php">examples/quickstart-php</a></p>\n' +
    '</header>\n' +
    nav(localeContent, locale, slug, basePath) +
    '\n<main>\n' +
    '<h1>' +
    esc(page.title) +
    '</h1>\n' +
    '<p class="intro">' +
    esc(page.intro) +
    '</p>\n' +
    paragraphs +
    (examples ? '\n' + examples : '') +
    (server ? '\n' + server : '') +
    '\n<p><a href="' +
    esc(pageUrl(basePath, locale, 'index')) +
    '">' +
    esc(localeContent.backToIndex) +
    '</a></p>\n' +
    '</main>\n' +
    '<footer><p>JsonAdapter — Apache-2.0. <a href="' +
    repoBase +
    '">github.com/gracefullight/json-adapter</a></p></footer>\n' +
    '<script src="' +
    esc(basePath) +
    'assets/site.js" data-locale="' +
    locale +
    '"></script>\n' +
    '</body>\n</html>\n'
  );
}
