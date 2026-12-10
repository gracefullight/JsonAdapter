import { DEFAULT_ADAPTER_PATH } from './state';

/**
 * adapterPath finds the directory this script was served from.
 */
export function adapterPath(): string {
  let script = '';
  if (typeof document !== 'undefined' && document.currentScript) {
    const current = document.currentScript as HTMLScriptElement;
    script = current.src || '';
  } else if (typeof document !== 'undefined') {
    const scripts = document.getElementsByTagName('script');
    if (scripts.length > 0) {
      script = scripts[scripts.length - 1].src || '';
    }
  }
  return script.substring(0, script.lastIndexOf('/')) || DEFAULT_ADAPTER_PATH;
}

export const path = adapterPath() + '/json_adapter.php';
export const uploadPath = adapterPath() + '/upload.php';
