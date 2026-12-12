import { readFileSync } from 'node:fs';
import { defineConfig } from 'tsup';

const pkg = JSON.parse(readFileSync('./package.json', 'utf8')) as {
  version: string;
};

const banner = `/*! JsonAdapter ${pkg.version} | (c) Eunkwang Shin (GracefulLight) | Apache-2.0 */`;

export default defineConfig({
  // Named entry so output files are dist/json-adapter.* — the names
  // package.json declares in main/module/browser/exports. An unnamed
  // entry would emit dist/index.* instead.
  entry: { 'json-adapter': 'src/index.ts' },
  format: ['esm', 'cjs', 'iife'],
  globalName: 'db',
  outDir: 'dist',
  target: 'es2017',
  platform: 'browser',
  sourcemap: false,
  clean: true,
  dts: false,
  minify: false,
  splitting: false,
  banner: {
    js: banner,
  },
  outExtension({ format }) {
    if (format === 'esm') {
      return { js: '.mjs' };
    }
    if (format === 'cjs') {
      return { js: '.cjs' };
    }
    return { js: '.js' };
  },
});
