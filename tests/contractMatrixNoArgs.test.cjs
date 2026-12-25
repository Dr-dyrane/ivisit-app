const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const source = fs.readFileSync(path.join(__dirname, '../supabase/tests/scripts/run_cross_repo_contract_matrix.js'), 'utf8');
const start = source.indexOf('function extractArgKeysFromBlock(');
const end = source.indexOf('function parseMissingColumnFromError(', start);
const resolve = new Function(source.slice(start, end) + '; return resolveRpcArgKeysFromTypes;')();
const content = [
  '      first_no_args: { Args: Record<PropertyKey, never>; Returns: Json }',
  '      second_no_args: {',
  '        Args: never',
  '        Returns: boolean',
  '      }',
  '      next_with_args: { Args: { p_id: string; p_count?: number }; Returns: Json }'
].join('\n');

test('RPC matrix does not borrow arguments from the next no-argument definition', () => {
  assert.deepEqual(resolve('first_no_args', [{ content }]), []);
  assert.deepEqual(resolve('second_no_args', [{ content }]), []);
  assert.deepEqual(resolve('next_with_args', [{ content }]), ['p_count', 'p_id']);
  assert.deepEqual(resolve('absent', [{ content }]), []);
});