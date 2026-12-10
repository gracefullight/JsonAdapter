import type { JaDeferred, JaFilter } from './types';

export const state = {
  debugMode: false,
  promiseMode: false,
  promiseArray: [] as JaDeferred[],
  promiseCount: 0,
  filterArray: [] as JaFilter[],
};

export const DEFAULT_ADAPTER_PATH = '/common/adapter';
