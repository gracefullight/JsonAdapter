import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';

// Contract B.9 portability: every tracking statement uses only the integer
// literals 0 and 1 for `claimed` (never TRUE/FALSE, which fail against an
// integer or BIT column on PostgreSQL and SQL Server), and no tracking
// statement carries a SQL LIMIT (a syntax error on SQL Server and Oracle —
// the sweep's 100-file bound is applied in client code instead). Paging
// LIMITs elsewhere in the engines are dialect-gated and out of scope.
const TRACKING_SOURCES = [
  'src/adapters/php/src/upload_handler.php',
  'src/adapters/php/src/query_v3.php',
  'src/adapters/cs/JsonAdapter/UploadHandler.cs',
  'src/adapters/cs/JsonAdapter/QueryEngineV3.cs',
  'src/adapters/jsp/src/main/java/com/jsonadapter/UploadHandler.java',
  'src/adapters/jsp/src/main/java/com/jsonadapter/UploadTracking.java',
  'src/adapters/asp/inc/ja_upload_v3.asp',
  'src/adapters/asp/inc/ja_v3_db.asp',
];

function readSource(relPath: string): string {
  // process.cwd(), not import.meta.url: under the jsdom test environment
  // import.meta.url is not a file URL, so URL-based reads fail in CI.
  return readFileSync(`${process.cwd()}/${relPath}`, 'utf8');
}

describe('upload tracking portability (contract B.9)', () => {
  it('never compares or writes claimed with TRUE/FALSE', () => {
    const offenders = TRACKING_SOURCES.filter((relPath) =>
      /claimed\s*=\s*(?:TRUE|FALSE)/i.test(readSource(relPath)),
    );
    expect(offenders).toEqual([]);
  });

  it('carries no SQL LIMIT in a tracking statement', () => {
    const offenders: string[] = [];
    for (const relPath of TRACKING_SOURCES) {
      for (const line of readSource(relPath).split('\n')) {
        if (/claimed|ja_uploads/.test(line) && /\bLIMIT\b/i.test(line)) {
          offenders.push(`${relPath}: ${line.trim()}`);
        }
      }
    }
    expect(offenders).toEqual([]);
  });

  it('uses the integer literal 0 for unclaimed rows in every adapter', () => {
    for (const relPath of TRACKING_SOURCES) {
      expect(readSource(relPath), relPath).toContain('claimed = 0');
    }
  });

  it('caps the sweep at 100 files in client code, not SQL', () => {
    expect(readSource('src/adapters/php/src/upload_handler.php')).toMatch(
      /while \(count\(\$paths\) < 100\)/,
    );
    expect(
      readSource('src/adapters/cs/JsonAdapter/UploadHandler.cs'),
    ).toMatch(
      /paths\.Count < 100/,
    );
    expect(
      readSource(
        'src/adapters/jsp/src/main/java/com/jsonadapter/UploadHandler.java',
      ),
    ).toMatch(/setMaxRows\(100\)/);
    expect(readSource('src/adapters/asp/inc/ja_upload_v3.asp')).toMatch(
      /pathCount >= 100/,
    );
  });
});
