#!/usr/bin/env node

const fs = require('fs');
const path = require('path');

const appRoot = path.resolve(__dirname, '..', '..', '..');
const consoleRoot = path.resolve(
  process.env.IVISIT_CONSOLE_ROOT || path.join(appRoot, '..', 'ivisit-console')
);

const appSupabase = path.join(appRoot, 'supabase');
const consoleSupabase = path.join(consoleRoot, 'frontend', 'supabase');

function normalize(content) {
  return String(content || '')
    .replace(/^\uFEFF/, '')
    .replace(/\r\n/g, '\n')
    .trimEnd();
}

function readNormalized(filePath) {
  return normalize(fs.readFileSync(filePath, 'utf8'));
}

function listFiles(root, predicate, recursive = true) {
  if (!fs.existsSync(root)) return [];
  const files = [];
  const stack = [root];
  while (stack.length > 0) {
    const current = stack.pop();
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      const absolute = path.join(current, entry.name);
      if (entry.isDirectory()) {
        if (recursive) stack.push(absolute);
        continue;
      }
      if (predicate(entry.name, absolute)) {
        files.push(path.relative(root, absolute).replace(/\\/g, '/'));
      }
    }
  }
  return files.sort();
}

const failures = [];
let compared = 0;

function compareFile(source, target, label) {
  compared += 1;
  if (!fs.existsSync(target)) {
    failures.push(`${label}: missing Console mirror ${target}`);
    return;
  }
  if (readNormalized(source) !== readNormalized(target)) {
    failures.push(`${label}: Console mirror differs from App source`);
  }
}

function compareSourceTree({ label, sourceRoot, targetRoot, predicate, recursive = true, exactSet = false }) {
  const sourceFiles = listFiles(sourceRoot, predicate, recursive);
  const targetFiles = listFiles(targetRoot, predicate, recursive);
  for (const relativePath of sourceFiles) {
    compareFile(
      path.join(sourceRoot, relativePath),
      path.join(targetRoot, relativePath),
      `${label}/${relativePath}`
    );
  }
  if (exactSet) {
    const sourceSet = new Set(sourceFiles);
    for (const relativePath of targetFiles) {
      if (!sourceSet.has(relativePath)) {
        failures.push(`${label}/${relativePath}: unexpected Console mirror file`);
      }
    }
  }
}

if (!fs.existsSync(path.join(consoleRoot, 'frontend'))) {
  if (process.argv.includes('--require')) {
    console.error(`[console-supabase-mirror] Invalid Console root: ${consoleRoot}`);
    process.exit(1);
  }
  console.log('[console-supabase-mirror] SKIP: Console sibling is not available in this checkout.');
  process.exit(0);
}

compareFile(
  path.join(appSupabase, 'README.md'),
  path.join(consoleSupabase, 'README.md'),
  'README.md'
);
compareFile(
  path.join(appSupabase, 'database.ts'),
  path.join(consoleRoot, 'frontend', 'src', 'types', 'database.ts'),
  'database.ts'
);
compareFile(
  path.join(appSupabase, 'functions', 'README.md'),
  path.join(consoleSupabase, 'functions', 'README.md'),
  'functions/README.md'
);

compareSourceTree({
  label: 'migrations',
  sourceRoot: path.join(appSupabase, 'migrations'),
  targetRoot: path.join(consoleSupabase, 'migrations'),
  predicate: (name) => name.endsWith('.sql'),
  exactSet: true,
});
compareSourceTree({
  label: 'docs',
  sourceRoot: path.join(appSupabase, 'docs'),
  targetRoot: path.join(consoleSupabase, 'docs'),
  predicate: (name) => name.endsWith('.md'),
});
compareSourceTree({
  label: 'scripts',
  sourceRoot: path.join(appSupabase, 'scripts'),
  targetRoot: path.join(consoleSupabase, 'scripts'),
  predicate: (name) => name.endsWith('.js') || name.endsWith('.sql') || name === 'README.md',
  recursive: false,
});
for (const functionName of ['check-user', 'invite-user']) {
  compareSourceTree({
    label: `functions/${functionName}`,
    sourceRoot: path.join(appSupabase, 'functions', functionName),
    targetRoot: path.join(consoleSupabase, 'functions', functionName),
    predicate: () => true,
  });
}

if (failures.length > 0) {
  console.error(`[console-supabase-mirror] FAIL: ${failures.length} mirror difference(s).`);
  for (const failure of failures) console.error(`- ${failure}`);
  console.error('Run node supabase/scripts/sync_to_console.js from ivisit-app, then review both repositories.');
  process.exit(1);
}

console.log(`[console-supabase-mirror] PASS: ${compared} canonical files match Console.`);
