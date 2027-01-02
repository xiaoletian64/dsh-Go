// JSONL migration needs the same publication service as the packaged host
// when the strict simulator refuses hard links.
import { before, after } from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { installPublication, publicationSymbol } from '../../ohos/publication/index.mjs';

let privateHome;
before(async () => {
  privateHome = await fs.mkdtemp(join(tmpdir(), 'lifecycle-engine-home-'));
  process.env.DSH_HOME = privateHome;
  await installPublication();
});
after(async () => {
  // The actual publication owner intentionally lives until process exit.
  assert.equal(globalThis[publicationSymbol]?.pendingCount, 0);
  await fs.rm(privateHome, { recursive: true, force: true });
});
