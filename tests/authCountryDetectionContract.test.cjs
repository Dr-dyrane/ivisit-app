const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const assert = require('node:assert/strict');

const read = (file) => fs.readFileSync(path.resolve(__dirname, '..', file), 'utf8');

test('sign-in country detection never blocks or requests location permission', () => {
  const hook = read('hooks/validators/useCountryDetection.js');
  const input = read('components/auth/SmartContactInput.jsx');

  assert.match(hook, /useState\(fallbackCountry\)/);
  assert.doesNotMatch(hook, /requestForegroundPermissionsAsync/);
  assert.doesNotMatch(hook, /getCurrentPositionAsync/);
  assert.match(hook, /if \(!location \|\| !hasPermission\) return/);
  assert.doesNotMatch(input, /if \(countryLoading \|\| !country\)/);
  assert.match(input, /if \(!country\)/);
});
