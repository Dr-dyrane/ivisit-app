const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const resolveConfig = require("../app.config.js");

const keys = [
  "NODE_ENV", "VERCEL_ENV", "EAS_BUILD_PROFILE",
  "EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN", "MAPBOX_ACCESS_TOKEN"
];
const publicTestToken = "pk.synthetic-payload.synthetic-signature";
function withEnv(overrides, fn) {
  const saved = Object.fromEntries(keys.map(key => [key, process.env[key]]));
  try {
    for (const key of keys) delete process.env[key];
    Object.assign(process.env, overrides);
    return fn();
  } finally {
    for (const key of keys) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
  }
}

test("refuses a production export with missing, blank, or secret Mapbox token", () => {
  for (const vars of [
    {}, {EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN:"  "}, {EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN:"sk.synthetic.secret"}
  ]) {
    withEnv({NODE_ENV:"production",...vars}, () => {
      assert.throws(() => resolveConfig({config:{}}), /release blocked: a valid public Mapbox routing token/);
    });
  }
});
test("embeds the same public routing token in both fields in a release", () => {
  for (const key of ["EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN","MAPBOX_ACCESS_TOKEN"]) {
    withEnv({NODE_ENV:"production",[key]:publicTestToken}, () => {
      const config=resolveConfig({config:{}});
      assert.equal(config.extra.EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN, publicTestToken);
      assert.equal(config.extra.MAPBOX_ACCESS_TOKEN, publicTestToken);
    });
  }
});
test("Vercel and EAS production builds also fail closed, normal development remains possible", () => {
  for (const flag of ["VERCEL_ENV","EAS_BUILD_PROFILE"]) {
    withEnv({[flag]:"production"}, () => assert.throws(() => resolveConfig({config:{}}), /release blocked/));
  }
  withEnv({NODE_ENV:"development"}, () => assert.equal(resolveConfig({config:{}}).extra.EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN,null));
});
test("production EAS builds and the maintained OTA command explicitly select a release environment", () => {
  const eas=JSON.parse(fs.readFileSync(path.resolve(__dirname,"../eas.json"),"utf8"));
  assert.equal(eas.build.production.environment,"production");
  const publisher=fs.readFileSync(path.resolve(__dirname,"../scripts/ota-publish-dual.js"),"utf8");
  assert.match(publisher,/--environment \${releaseEnvironment}/);
  assert.match(publisher,/IVISIT_EAS_ENVIRONMENT/);
});
