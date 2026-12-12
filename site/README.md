# Demo site source

The GitHub Pages demo for JsonAdapter. The site is plain static files:

- `content.ts` — page wording (English and Korean) and the runnable
  example snippets shown on each page. Wording follows `README.md` /
  `README.ko.md`.
- `render.mjs` — renders `content.json` (built from `content.ts`) into
  static HTML pages under the configured base path.
- `simulated-backend.ts` — the in-browser simulation of protocol v3 that
  the real client talks to on this site. It is part of the site only: it
  never ships in the npm package or the library bundle.
- `examples/runner.ts` — runs a snippet through the real client
  (`src/`) with the simulated backend as its fetch implementation.
- `browser.ts` — the page-side wiring for the Run buttons.
- `assets/site.css` — all styling; system fonts and both colour schemes,
  no external requests.

Build it (needs `dist/json-adapter.js` from `npm run build` first — the
IIFE bundle the library build emits; the site copies it into the output
under the published name `assets/json-adapter.js`):

```bash
npm run build
npm run build:site
```

The static output lands in `site-dist/` and is deployed by
`.github/workflows/pages.yml` to <https://gracefullight.dev/json-adapter/>
(the account's custom domain; `gracefullight.github.io/json-adapter`
redirects there). `SITE_BASE_PATH` overrides the base path
(default `/json-adapter/`); relative asset URLs are not used, so the
base path works as-is.

Every snippet on the site is also executed by
`test/site-examples.test.ts` against the simulated backend: a snippet
that throws, or whose documented output no longer matches, fails the
test suite.
