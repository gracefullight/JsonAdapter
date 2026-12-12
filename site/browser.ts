import { type ExampleOutput, runSnippet } from './examples/runner';
import type { SimulatedExchange } from './simulated-backend';

function prettyBody(text: string): string {
  try {
    return JSON.stringify(JSON.parse(text), null, 2);
  } catch {
    return text;
  }
}

function renderExchange(
  exchange: SimulatedExchange,
  text: { request: string; response: string },
): string {
  const req = exchange.request;
  const lines: string[] = [];
  lines.push(req.method + ' ' + req.url);
  for (const key of Object.keys(req.headers)) {
    lines.push(key + ': ' + req.headers[key]);
  }
  if (req.bodyText) {
    lines.push('');
    lines.push(prettyBody(req.bodyText));
  }
  const res = exchange.response;
  const responseLines: string[] = ['HTTP ' + res.status];
  for (const key of Object.keys(res.headers)) {
    responseLines.push(key + ': ' + res.headers[key]);
  }
  responseLines.push('');
  responseLines.push(prettyBody(res.bodyText));
  return (
    '<div class="exchange-part"><h4>' +
    escapeHtml(text.request) +
    '</h4><pre>' +
    escapeHtml(lines.join('\n')) +
    '</pre></div>' +
    '<div class="exchange-part"><h4>' +
    escapeHtml(text.response) +
    '</h4><pre>' +
    escapeHtml(responseLines.join('\n')) +
    '</pre></div>'
  );
}

function escapeHtml(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

function labels() {
  const script = document.querySelector('script[data-locale]');
  const locale = script?.getAttribute('data-locale') || 'en';
  return {
    run: locale === 'ko' ? '실행' : 'Run',
    running: locale === 'ko' ? '실행 중…' : 'Running…',
    request: locale === 'ko' ? '요청' : 'Request',
    response: locale === 'ko' ? '응답' : 'Response',
    output: locale === 'ko' ? '출력' : 'Output',
    errorPrefix: locale === 'ko' ? '오류' : 'Error',
  };
}

async function runExample(section: HTMLElement): Promise<void> {
  const textarea = section.querySelector<HTMLTextAreaElement>('textarea.code');
  const exchangeBox = section.querySelector('.exchange');
  const runButton = section.querySelector<HTMLButtonElement>('.run');
  if (!textarea || !exchangeBox || !runButton) {
    return;
  }
  const text = labels();
  runButton.disabled = true;
  const original = runButton.textContent;
  runButton.textContent = text.running;
  try {
    const result: ExampleOutput = await runSnippet(textarea.value);
    let html = '';
    for (const exchange of result.exchanges) {
      html += renderExchange(exchange, text);
    }
    html +=
      '<div class="exchange-part"><h4>' +
      escapeHtml(text.output) +
      '</h4><pre>' +
      escapeHtml(result.output) +
      '</pre></div>';
    exchangeBox.innerHTML = html;
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    exchangeBox.innerHTML =
      '<div class="exchange-part"><h4>' +
      escapeHtml(text.errorPrefix) +
      '</h4><pre>' +
      escapeHtml(message) +
      '</pre></div>';
  } finally {
    runButton.disabled = false;
    runButton.textContent = original;
  }
}

function init(): void {
  const sections = document.querySelectorAll<HTMLElement>('section.example');
  sections.forEach((section) => {
    const textarea =
      section.querySelector<HTMLTextAreaElement>('textarea.code');
    const runButton = section.querySelector<HTMLButtonElement>('.run');
    const resetButton = section.querySelector<HTMLButtonElement>('.reset-code');
    if (!textarea || !runButton) {
      return;
    }
    const initial = textarea.value;
    runButton.addEventListener('click', () => {
      void runExample(section);
    });
    resetButton?.addEventListener('click', () => {
      textarea.value = initial;
      const exchangeBox = section.querySelector('.exchange');
      if (exchangeBox) {
        exchangeBox.innerHTML = '';
      }
    });
  });
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', init);
} else {
  init();
}
