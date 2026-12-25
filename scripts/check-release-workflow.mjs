#!/usr/bin/env node
// Holds release.yml and release-build.yml to the rules that keep a release safe:
//   - every action is pinned by commit SHA: a tag can be moved under us. This one holds for ci.yml
//     and engramx-canary.yml too;
//   - nothing restores a cache (setup-mops does, inside), so no earlier CI job can change what a
//     release compiles or publishes;
//   - release.yml runs for a tag only, gives no permission by default, and has one credential per
//     job (contents: write, npm's id-token, or a secret);
//   - a job with a credential runs only the scripts listed for it: no install, build or import of a
//     dependency next to a credential. The one exception is the mops job (see release.yml's header);
//   - every job with a credential comes after both the guard and the build;
//   - ci.yml calls release-build.yml, or all of this would first run on a tag.
//
// It reads the text, line by line, in the layout these files have (two-space indents, block style):
// anything it does not recognise in a job with a credential is a failure.
//
//   node scripts/check-release-workflow.mjs             # the check (ci.yml, release-checks)
//   node scripts/check-release-workflow.mjs --self-test # one planted violation per rule
import { readFileSync } from 'node:fs';

const read = (name) =>
  readFileSync(new URL(`../.github/workflows/${name}`, import.meta.url), 'utf8');

// What a job may run, by the credential it holds.
const ALLOWED = {
  'contents: write': ['bash scripts/github-release.sh'],
  'id-token: write': [
    'bash scripts/setup-release-npm.sh',
    'bash scripts/publish-npm.sh "$RUNNER_TEMP/npm-pkgs"',
  ],
  secret: ['bash scripts/install-mops.sh', 'mops install --locked', 'bash scripts/publish-mops.sh'],
};

/** Comments off (a `#` that starts the line or follows a space), blank lines dropped. */
const lines = (text) =>
  text
    .split('\n')
    .map((l) => l.replace(/(^|\s)#.*$/, '').trimEnd())
    .filter(Boolean);

function jobsOf(text) {
  const all = lines(text);
  const jobs = {};
  let name;
  for (const line of all.slice(all.indexOf('jobs:') + 1)) {
    const head = /^ {2}([\w-]+):$/.exec(line);
    if (head) jobs[(name = head[1])] = [];
    else jobs[name]?.push(line);
  }
  return jobs;
}

function violations({ release, build, ci, canary }) {
  const bad = [];
  for (const [file, text] of [
    ['release.yml', release],
    ['release-build.yml', build],
    ['ci.yml', ci],
    ['engramx-canary.yml', canary],
  ]) {
    for (const line of text.split('\n')) {
      const uses = /^\s*(?:- )?uses:\s*(\S+)(.*)$/.exec(line);
      if (!uses || uses[1].startsWith('./')) continue;
      if (!/^[^@]+@[0-9a-f]{40}$/.test(uses[1]) || !/^ # v\d/.test(uses[2]))
        bad.push(`${file}: ${uses[1]} is not pinned to a commit SHA with its version in a comment`);
    }
  }
  for (const [file, text] of [
    ['release.yml', release],
    ['release-build.yml', build],
  ])
    for (const line of lines(text))
      if (/^\s*cache:|actions\/cache|setup-mops/.test(line))
        bad.push(`${file}: restores a cache:${line}`);
  if (/secrets\.|: write|environment:/.test(lines(build).join('\n')))
    bad.push('release-build.yml: holds a credential');

  const top = lines(release);
  const on = top.slice(top.indexOf('on:') + 1, top.indexOf('permissions: {}'));
  if (on.length !== 2 || on[0] !== '  push:' || !on[1].startsWith("    tags: ['v"))
    bad.push('release.yml: must run on a v* tag push only, and set `permissions: {}`');

  const jobs = jobsOf(release);
  const needs = Object.fromEntries(
    Object.entries(jobs).map(([name, body]) => {
      const value = /^ {4}needs: (.*)$/m.exec(body.join('\n'))?.[1] ?? '';
      return [name, value.match(/[\w-]+/g) ?? []];
    }),
  );
  const before = (name) => (needs[name] ?? []).flatMap((n) => [n, ...before(n)]);

  const seen = [];
  for (const [name, body] of Object.entries(jobs)) {
    const text = body.join('\n');
    const held = Object.keys(ALLOWED).filter((c) =>
      c === 'secret' ? /secrets[.:[]/.test(text) : text.includes(`      ${c}`),
    );
    if (/write-all/.test(text) || (text.match(/: write/g) ?? []).length > held.length)
      bad.push(`${name}: has a write permission this check does not know`);
    if (held.length === 0) {
      if (/environment:/.test(text)) bad.push(`${name}: an environment without a known credential`);
      continue;
    }
    seen.push(...held);
    if (held.length > 1) bad.push(`${name}: more than one credential (${held.join(', ')})`);
    for (const line of body) {
      const run = /^\s*(?:- )?run:\s*(.*)$/.exec(line);
      if (run && !ALLOWED[held[0]].includes(run[1]))
        bad.push(`${name}: runs \`${run[1]}\` next to a credential`);
    }
    for (const first of ['guard', 'build'])
      if (!before(name).includes(first)) bad.push(`${name}: does not wait for ${first}`);
    if (/^ {4}if:/m.test(text)) bad.push(`${name}: a job-level \`if\` can skip that wait`);
  }
  // The three credentials must be found, or the parsing above has gone blind.
  if (seen.sort().join() !== Object.keys(ALLOWED).sort().join())
    bad.push(`release.yml: expected one job per credential, found: ${seen.join(', ') || 'none'}`);
  if (!jobs.guard?.some((l) => l.endsWith('run: bash scripts/release-guard.sh')))
    bad.push('release.yml: the guard job does not run scripts/release-guard.sh');
  if (!jobs.build?.includes('    uses: ./.github/workflows/release-build.yml'))
    bad.push('release.yml: the build job is not release-build.yml');
  if (!lines(ci).includes('    uses: ./.github/workflows/release-build.yml'))
    bad.push('ci.yml: does not call release-build.yml');
  return bad;
}

const files = {
  release: read('release.yml'),
  build: read('release-build.yml'),
  ci: read('ci.yml'),
  canary: read('engramx-canary.yml'),
};

if (process.argv[2] === '--self-test') {
  const pin = /actions\/setup-node@[0-9a-f]{40} # v[\d.]+/;
  const npmRun = '      - run: bash scripts/setup-release-npm.sh\n';
  const cases = [
    ['a tag for a pin', 'release', pin, 'actions/setup-node@v7'],
    ['a tag for a pin in the build', 'build', pin, 'actions/setup-node@v7'],
    ['a tag for a pin in CI', 'ci', pin, 'actions/setup-node@v7'],
    ['a tag for a pin in the canary', 'canary', pin, 'actions/setup-node@v7'],
    ['a pin without its version', 'release', pin, `actions/setup-node@${'a'.repeat(40)}`],
    ['setup-mops', 'release', pin, `caffeinelabs/setup-mops@${'a'.repeat(40)} # v1.4.1`],
    [
      'a package-manager cache',
      'build',
      'node-version: 22',
      'node-version: 22\n          cache: pnpm',
    ],
    ['a secret in the build', 'build', 'run: mops test', 'run: echo ${{ secrets.X }}'],
    ['a manual trigger', 'release', '\non:\n', '\non:\n  workflow_dispatch: {}\n'],
    ['a branch trigger', 'release', '    tags:', '    branches: [master]\n    tags:'],
    ['default permissions', 'release', 'permissions: {}', 'permissions: write-all'],
    [
      'a second credential',
      'release',
      '\n      id-token: write',
      '\n      id-token: write\n      contents: write',
    ],
    [
      'an unknown write',
      'release',
      '\n      id-token: write',
      '\n      id-token: write\n      packages: write',
    ],
    ['all secrets to the build', 'release', '    uses: ./', '    secrets: inherit\n    uses: ./'],
    ['an install by the npm job', 'release', npmRun, `${npmRun}      - run: pnpm install\n`],
    ['a multi-line run', 'release', npmRun, `${npmRun}      - run: |\n          npm ci\n`],
    ['a job that skips the guard', 'release', 'needs: [guard, build]', 'needs: build'],
    ['a job that skips the build', 'release', 'needs: [guard, build]', 'needs: guard'],
    [
      'a job that runs regardless',
      'release',
      '    needs: npm\n',
      '    needs: npm\n    if: always()\n',
    ],
    ['a guard that checks nothing', 'release', 'run: bash scripts/release-guard.sh', 'run: true'],
    [
      'a build of its own',
      'release',
      'uses: ./.github/workflows/release-build.yml',
      'uses: ./x.yml',
    ],
    ['CI without the build', 'ci', 'uses: ./.github/workflows/release-build.yml', 'uses: ./x.yml'],
    ['another layout', 'release', /^ {2}npm:$/m, '  "npm":'],
  ];
  let failed = violations(files).length > 0;
  if (failed) console.error('  FAIL the unchanged files already violate a rule');
  for (const [name, file, from, to] of cases) {
    const text = files[file].replace(from, () => to);
    const found = text === files[file] ? null : violations({ ...files, [file]: text });
    if (found?.length) console.log(`  ok   ${name}: ${found[0]}`);
    else {
      failed = true;
      console.error(`  FAIL ${name}: ${found ? 'not caught' : 'its anchor is gone from the file'}`);
    }
  }
  console.log(failed ? 'self-test FAILED' : 'self-test passed');
  process.exit(failed ? 1 : 0);
}

const bad = violations(files);
for (const b of bad) console.error(`::error::${b}`);
if (bad.length) process.exit(1);
console.log(
  'OK: every workflow is pinned; the release ones are uncached and keep each credential apart.',
);
