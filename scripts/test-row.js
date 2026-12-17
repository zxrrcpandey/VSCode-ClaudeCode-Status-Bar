#!/usr/bin/env node
/* What install-row.js writes and what it leaves alone. Builds its own HOME.
 * PULSE_LIMITS_BIN=<path to pulse-hook> runs it on the app's runner instead.
 * The row itself is tested by Claude Code: `claude plugin test chat-row`. */
'use strict';
const fs = require('fs'), os = require('os'), path = require('path'), cp = require('child_process');
const REPO = path.join(__dirname, '..'), BIN = process.env.PULSE_LIMITS_BIN || '';
const HOME = fs.mkdtempSync(path.join(os.tmpdir(), 'pulse-row-'));
const DEST = path.join(HOME, '.claude/skills/pulse-chat-row');
const SCRIPTS = path.join(REPO, 'scripts');
function run(script, ...args) {
  const file = path.join(SCRIPTS, script);
  const r = cp.spawnSync(BIN || 'node', (BIN ? ['run', file] : [file]).concat(args), { env: Object.assign({}, process.env, { HOME }), encoding: 'utf8' });
  return r.status;
}
let pass = 0, fail = 0;
function check(name, got, want) {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  ok ? pass++ : fail++;
  console.log((ok ? '  PASS  ' : '  FAIL  ') + name + (ok ? '' : '  → ' + JSON.stringify(got)));
}
const read = (f) => { try { return fs.readFileSync(path.join(DEST, f), 'utf8'); } catch { return null; } };
const src = (f) => fs.readFileSync(path.join(REPO, 'chat-row', f), 'utf8');
const FILES = ['.claude-plugin/plugin.json', 'hooks/hooks.json', 'hooks/register.tsx', 'types/index.d.ts'];

check('the row carries Pulse\'s own version', JSON.parse(src(FILES[0])).version, require('../package.json').version);
check('an update installs nothing that was not there', [run('install-row.js', '--update'), fs.existsSync(DEST)], [0, false]);
check('removing what is not there says so', run('install-row.js', '--remove'), 3);
check('installing copies every file', [run('install-row.js'), FILES.every((f) => read(f) === src(f))], [0, true]);
check('  …and leaves nothing half made behind', fs.readdirSync(path.join(HOME, '.claude/claude-pulse')), []);
check('  …and does not create settings.json', fs.existsSync(path.join(HOME, '.claude/settings.json')), false);
fs.writeFileSync(path.join(DEST, 'hooks/register.tsx'), 'old');
fs.writeFileSync(path.join(DEST, 'tsconfig.json'), '{}');
check('an update refreshes an old copy', [run('install-row.js', '--update'), read('hooks/register.tsx') === src('hooks/register.tsx')], [0, true]);
check('  …and leaves Claude Code\'s own files', read('tsconfig.json'), '{}');
check('removing takes the whole folder', [run('install-row.js', '--remove'), fs.existsSync(DEST)], [0, false]);
run('install-row.js');
check('uninstalling Pulse takes the row too', [run('uninstall-hooks.js'), fs.existsSync(DEST)], [0, false]);
fs.mkdirSync(DEST, { recursive: true });
fs.writeFileSync(path.join(DEST, 'SKILL.md'), 'mine');
check('a skill of that name from someone else is left alone',
  [run('install-row.js'), run('install-row.js', '--remove'), run('install-row.js', '--update'), run('uninstall-hooks.js'), read('SKILL.md')], [2, 2, 0, 0, 'mine']);

fs.rmSync(HOME, { recursive: true, force: true });
console.log(pass + ' passed, ' + fail + ' failed');
process.exit(fail ? 1 : 0);
