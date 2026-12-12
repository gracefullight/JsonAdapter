import * as dbModule from '../../src/index';
import {
  createSimulatedBackend,
  type SimulatedBackend,
} from '../simulated-backend';

export interface ExampleOutput {
  /** JSON.stringify(result, null, 2) of the snippet's return value. */
  output: string;
  /** one recorded exchange per client request the snippet made */
  exchanges: SimulatedBackend['exchanges'];
}

const ENDPOINT = 'https://simulated.invalid/json_adapter.php';

/**
 * Runs one editable snippet against a fresh simulated backend through the
 * real client. `db` is the real library module from src/, configured with
 * the simulated backend as its fetch implementation — the same code path
 * a browser page uses, minus the network.
 *
 * Snippets are plain async function bodies: `db` and `show` (alias of
 * JSON.stringify with 2-space indent) are in scope, and the snippet's
 * return value becomes the documented output.
 */
export async function runSnippet(code: string): Promise<ExampleOutput> {
  const backend = createSimulatedBackend();
  const db = dbModule as unknown as Record<string, unknown>;
  db.configure({ endpoint: ENDPOINT, fetch: backend.fetch });
  const fn = new Function(
    'db',
    'show',
    '"use strict"; return (async () => {\n' + code + '\n})();',
  );
  const result = await fn(db, (value: unknown) =>
    JSON.stringify(value, null, 2),
  );
  return {
    output: JSON.stringify(result, null, 2),
    exchanges: backend.exchanges,
  };
}
