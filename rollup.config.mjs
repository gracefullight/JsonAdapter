import commonjs from '@rollup/plugin-commonjs';

export default {
  input: 'json_adapter.js',
  external: ['jquery'],
  plugins: [commonjs()],
  output: [
    {
      file: 'dist/json-adapter.cjs.js',
      format: 'cjs',
      exports: 'named',
    },
    {
      file: 'dist/json-adapter.esm.js',
      format: 'es',
    },
    {
      file: 'dist/json-adapter.umd.js',
      format: 'umd',
      name: 'db',
      globals: {
        jquery: 'jQuery',
      },
    },
  ],
};
