/**
 * fill writes a data object into the matching named form controls.
 * Values are written as text, never as HTML.
 * @param obj  data keyed by element name
 * @param opt  optional per-field callback hooks
 * @param bool when true only calls the hooks
 */
export function fill(
  obj: Record<string, unknown>,
  opt?: Record<string, (value: unknown) => unknown>,
  bool?: boolean,
): void {
  Object.keys(obj || {}).forEach((key) => {
    const elements = document.querySelectorAll<HTMLElement>(
      '[name="' + escapeSelectorValue(key) + '"]',
    );
    if (elements.length === 0) {
      return;
    }

    const first = elements[0] as HTMLElement;
    switch (first.tagName) {
      case 'INPUT': {
        const input = first as HTMLInputElement;
        const type = (input.getAttribute('type') || '').toLowerCase();
        if (type === 'radio' || type === 'checkbox') {
          Array.prototype.forEach.call(elements, (element: Element) => {
            const el = element as HTMLInputElement;
            if (el.getAttribute('value') === String(obj[key])) {
              el.checked = true;
            }
          });
        } else {
          setAllValues(elements, obj[key]);
        }
        break;
      }
      case 'SELECT':
        setAllValues(elements, obj[key]);
        break;
      case 'TEXTAREA':
        if (opt && opt[key]) {
          if (bool) {
            opt[key](obj[key]);
          } else {
            setAllValues(elements, opt[key](obj[key]));
          }
        } else {
          setAllValues(elements, obj[key]);
        }
        break;
      default:
        if (opt && opt[key]) {
          if (bool) {
            opt[key](obj[key]);
          } else {
            setAllText(elements, opt[key](obj[key]));
          }
        } else {
          setAllText(elements, obj[key]);
        }
        break;
    }
  });
}

function setAllValues(
  elements: NodeListOf<HTMLElement> | ArrayLike<Element>,
  value: unknown,
): void {
  Array.prototype.forEach.call(elements, (element: Element) => {
    (element as HTMLInputElement).value = value as string;
  });
}

function setAllText(
  elements: NodeListOf<HTMLElement> | ArrayLike<Element>,
  value: unknown,
): void {
  Array.prototype.forEach.call(elements, (element: Element) => {
    (element as HTMLElement).textContent = value as string;
  });
}

/**
 * escapeSelectorValue makes a string safe inside a double quoted CSS
 * attribute selector.
 */
function escapeSelectorValue(value: unknown): string {
  return String(value).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}
