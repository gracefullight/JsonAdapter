/**
 * buildQueryParam serializes an object the way jQuery $.param does, so
 * legacy backends keep reading their query strings.
 */
export function buildQueryParam(params: unknown): string {
  const parts: string[] = [];
  if (params && typeof params === 'object') {
    Object.keys(params as Record<string, unknown>).forEach((key) => {
      addQueryPart(key, (params as Record<string, unknown>)[key], parts);
    });
  }
  return parts.join('&');
}

function addQueryPart(key: string, value: unknown, parts: string[]): void {
  if (value === undefined) {
    return;
  }
  if (Array.isArray(value)) {
    value.forEach((item, index) => {
      const nested = item !== null && typeof item === 'object';
      addQueryPart(nested ? key + '[' + index + ']' : key + '[]', item, parts);
    });
    return;
  }
  if (value !== null && typeof value === 'object') {
    Object.keys(value as Record<string, unknown>).forEach((name) => {
      addQueryPart(
        key + '[' + name + ']',
        (value as Record<string, unknown>)[name],
        parts,
      );
    });
    return;
  }
  parts.push(
    encodeURIComponent(key) +
      '=' +
      (value === null ? '' : encodeURIComponent(String(value))),
  );
}
