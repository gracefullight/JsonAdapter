import { describe, expect, it } from 'vitest';
import { en, ko } from '../site/content';
import { runSnippet } from '../site/examples/runner';

const keysetSnippet = en.examples.keyset as string;
const keysetWalkSnippet = en.examples['keyset-walk'] as string;
const readSnippet = en.examples['read-get'] as string;
const errorsSnippet = en.examples.errors as string;
const requestIdsSnippet = en.examples['request-ids'] as string;

describe('site localization', () => {
  const uiFields = [
    'simulatedNote',
    'backToIndex',
    'run',
    'reset',
    'running',
    'request',
    'response',
    'output',
    'errorPrefix',
  ] as const;

  it('translates every Korean UI string', () => {
    for (const field of uiFields) {
      expect(ko[field], field).not.toBe(en[field]);
    }
    // Short labels must be fully Korean (no leftover English word);
    // longer strings may legitimately name code, paths and adapters.
    for (const field of uiFields) {
      if (field === 'simulatedNote') {
        continue;
      }
      expect(ko[field], field).not.toMatch(/[A-Za-z]/);
    }
    expect(ko.label).toBe('한국어');
  });

  it('keeps Korean page text translated', () => {
    for (const slug of Object.keys(en.pages)) {
      const enPage = en.pages[slug] as (typeof en.pages)[string];
      const koPage = ko.pages[slug] as (typeof ko.pages)[string];
      expect(koPage, slug).toBeDefined();
      expect(koPage?.title, slug).not.toBe(enPage.title);
      expect(koPage?.intro, slug).not.toBe(enPage.intro);
      expect(koPage?.paragraphs, slug).toHaveLength(enPage.paragraphs.length);
      koPage?.paragraphs.forEach((text, index) => {
        expect(text, `${slug}.paragraphs[${index}]`).not.toBe(
          enPage.paragraphs[index],
        );
      });
    }
  });
});

describe('site examples', () => {
  for (const locale of [
    { name: 'en', content: en },
    { name: 'ko', content: ko },
  ]) {
    it(`runs every ${locale.name} snippet without throwing`, async () => {
      for (const [key, code] of Object.entries(locale.content.examples)) {
        const result = await runSnippet(code);
        expect(
          result.exchanges.length,
          `${locale.name}:${key}`,
        ).toBeGreaterThan(0);
        expect(typeof result.output, `${locale.name}:${key}`).toBe('string');
      }
    });
  }

  it('matches the documented read output', async () => {
    const result = await runSnippet(readSnippet);
    expect(JSON.parse(result.output)).toEqual([
      {
        id: 7,
        name: 'Barbara',
        age: 28,
        status: 'active',
        created_at: '2024-01-07',
      },
    ]);
  });

  it('matches the documented error output', async () => {
    const result = await runSnippet(errorsSnippet);
    expect(JSON.parse(result.output)).toEqual({
      status: 404,
      code: 'unknown_query',
      title: 'Unknown query',
      requestId: '00000000000000000000000000000001',
    });
  });

  it('echoes a caller-supplied request id', async () => {
    const result = await runSnippet(requestIdsSnippet);
    const output = JSON.parse(result.output) as { requestId?: string };
    expect(output.requestId).toBe('demo-1');
    expect(result.exchanges[0]?.response.headers['x-request-id']).toBe(
      'demo-1',
    );
  });

  it('walks keyset pages in order', async () => {
    const result = await runSnippet(keysetWalkSnippet);
    expect(JSON.parse(result.output)).toEqual([
      [12, 11, 10, 9, 8],
      [7, 6, 5, 4, 3],
      [2, 1],
    ]);
  });

  it('continues from the first keyset cursor', async () => {
    const result = await runSnippet(keysetSnippet);
    const output = JSON.parse(result.output) as {
      data: Array<{ id: number }>;
      page: { hasMore: boolean; next: string | null };
    };
    expect(output.data.map((row) => row.id)).toEqual([8, 7, 6, 5]);
    expect(output.page.hasMore).toBe(true);
    expect(typeof output.page.next).toBe('string');
  });
});
