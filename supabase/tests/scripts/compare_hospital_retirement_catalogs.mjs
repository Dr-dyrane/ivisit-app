import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import assert from 'node:assert/strict';
const [beforePath, afterPath] = process.argv.slice(2);
if (!beforePath || !afterPath) throw new Error('Usage: node compare_hospital_retirement_catalogs.mjs BEFORE.json AFTER.json');
const before = JSON.parse(readFileSync(beforePath, 'utf8'));
const after = JSON.parse(readFileSync(afterPath, 'utf8'));
for (const key of ['functions', 'triggers', 'policies', 'relations', 'attributes', 'constraints', 'indexes']) {
  assert(Array.isArray(before[key]) && before[key].length > 0, `Missing baseline ${key}`);
}
assert.deepEqual(after, before);
console.log('Exact catalog equality:', Object.fromEntries(Object.entries(before).map(([key, rows]) => [key, rows.length])));
console.log('SHA256:', createHash('sha256').update(JSON.stringify(before)).digest('hex'));
