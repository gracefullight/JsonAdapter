import { readFileSync } from 'node:fs';

const pkg = JSON.parse(
  readFileSync(new URL('./package.json', import.meta.url), 'utf8'),
);
const banner = `/*! JsonAdapter ${pkg.version} | (c) Eunkwang Shin (GracefulLight) | Apache-2.0 */`;

export default {
  input: 'src/index.js',
  output: [
    {
      file: 'dist/json-adapter.esm.mjs',
      format: 'es',
      banner,
    },
    {
      file: 'dist/json-adapter.umd.js',
      format: 'umd',
      name: 'db',
      exports: 'named',
      banner,
    },
  ],
};
