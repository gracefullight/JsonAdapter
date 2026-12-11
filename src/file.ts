import { uploadPath } from './adapter-path';
import { logAt } from './logger';
import type { JaUploadOptions } from './types';

const html5UploadPossible = typeof FormData !== 'undefined';

function dummyInput(name: string, value: unknown, t: number): HTMLInputElement {
  const input = document.createElement('input');
  input.type = 'hidden';
  input.name = name;
  input.value = String(value);
  input.className = 'JA_Dummy' + t;
  return input;
}

export const file = {
  /**
   * upload posts the first file of an input as multipart form data.
   * @deprecated Use {@link upload} (v3) instead.
   * @param option   target, folder and optional type/size/pixel
   * @param callback called with the parsed server response
   */
  upload(option: JaUploadOptions, callback: (result: unknown) => void): void {
    if (option.folder && option.target) {
      const input = document.getElementById(
        option.target,
      ) as HTMLInputElement | null;
      if (!input) {
        logAt('warn', 'upload parameter error');
        return;
      }

      if (html5UploadPossible) {
        input.addEventListener('change', function (e: Event) {
          e.preventDefault();
          const ev = e as unknown as {
            dataTransfer?: DataTransfer;
            target?: HTMLInputElement & { files?: FileList };
          };
          const source = ev.dataTransfer || ev.target;
          const selected =
            source && (source as { files?: FileList }).files
              ? (source as { files?: FileList }).files?.[0]
              : undefined;

          const formData = new FormData();
          if (selected) {
            formData.append('file', selected);
          }
          formData.append('folder', option.folder);

          if (option.type) {
            formData.append('type', option.type);
          }
          if (option.size) {
            formData.append('size', String(option.size));
          }
          if (option.pixel) {
            formData.append('width', String(option.pixel[0]));
            formData.append('height', String(option.pixel[1]));
          }

          fetch(uploadPath, {
            method: 'post',
            // Legacy (2.x) upload: speak protocol v2 explicitly, since the
            // server defaults to v3 when the header is absent.
            headers: { 'X-JA-Version': '2' },
            body: formData,
          })
            .then((response) => response.json())
            .then((result) => {
              callback(result);
            })
            .catch((error) => {
              logAt('error', 'file upload failed');
              logAt('error', error);
            });
        });
      } else {
        // iframe fallback, for browsers without FormData. A plain form post
        // cannot set headers, so this path cannot send X-JA-Version: 2 and the
        // server (v3 by default) will treat the upload as v3.
        input.addEventListener('change', function (this: HTMLInputElement) {
          const t = new Date().getTime();
          const jaTarget = 'JA_Form' + t;

          const form = document.createElement('form');
          form.id = jaTarget;
          form.action = uploadPath;
          form.method = 'post';
          form.enctype = 'multipart/form-data';
          (form as HTMLFormElement & { target: string }).target = jaTarget;

          const target = this;
          target.parentNode?.insertBefore(form, target);
          form.appendChild(target);

          form.appendChild(dummyInput('folder', option.folder, t));
          if (option.type) {
            form.appendChild(dummyInput('type', option.type, t));
          }
          if (option.size) {
            form.appendChild(dummyInput('size', option.size, t));
          }
          if (option.pixel) {
            form.appendChild(dummyInput('width', option.pixel[0], t));
            form.appendChild(dummyInput('height', option.pixel[1], t));
          }

          const iframe = document.createElement('iframe');
          iframe.name = jaTarget;
          iframe.style.display = 'none';
          document.body.appendChild(iframe);

          iframe.addEventListener('load', function () {
            const doc = iframe.contentWindow
              ? iframe.contentWindow.document
              : (
                    iframe as unknown as {
                      contentDocument?: Document;
                      document?: Document;
                    }
                  ).contentDocument
                ? (iframe as unknown as { contentDocument?: Document })
                    .contentDocument
                : (iframe as unknown as { document?: Document }).document;
            const root = (doc as Document).documentElement
              ? (doc as Document).documentElement
              : (doc as Document).body;
            const result = (root as HTMLElement).textContent
              ? (root as HTMLElement).textContent
              : (root as HTMLElement).innerText;
            try {
              callback(JSON.parse(result || ''));
            } catch (error) {
              logAt('error', 'file upload failed');
              logAt('error', error);
            }

            form.parentNode?.insertBefore(target, form);
            form.parentNode?.removeChild(form);
            iframe.parentNode?.removeChild(iframe);
          });

          form.submit();
        });
      }
    } else {
      logAt('warn', 'upload parameter error');
    }
  },

  delete(fileName: string, _callback?: (result: unknown) => void): void {
    if (fileName) {
      // upload.php가 delete 메소드로 파일을 삭제하도록 만들 예정
    }
  },
};
