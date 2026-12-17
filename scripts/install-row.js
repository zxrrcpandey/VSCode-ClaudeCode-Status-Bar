#!/usr/bin/env node
/*
 * Puts the chat row above Claude Code's message box: how big the chat is, how
 * long it stays cheap to continue, and how much of the plan is used.
 *
 * The row is a Claude Code mod, the folder chat-row/. Claude Code loads any
 * mod it finds in ~/.claude/skills/ in every session, so installing is copying
 * the folder there and removing is deleting it. settings.json is not touched.
 *
 *   node scripts/install-row.js            install, or bring up to date
 *   node scripts/install-row.js --update   bring up to date, only if installed
 *   node scripts/install-row.js --remove   take it away
 *
 * Runs under Node or the macOS app's JavaScriptCore runner, which sets:
 *   PULSE_ROW_SRC   where chat-row/ lives inside the app bundle
 */
'use strict';

const fs = require('fs');
const path = require('path');
const os = require('os');

const HOME = os.homedir();
const SKILLS = path.join(HOME, '.claude', 'skills');
const DEST = path.join(SKILLS, 'pulse-chat-row');
const PULSE_DIR = path.join(HOME, '.claude', 'claude-pulse');
const SRC = process.env.PULSE_ROW_SRC || path.join(__dirname, '..', 'chat-row');
const MANIFEST = path.join('.claude-plugin', 'plugin.json');
// What ships. Claude Code writes files of its own into the installed folder,
// so this list, not the folder, says what is ours to compare.
const FILES = [MANIFEST, path.join('hooks', 'hooks.json'), path.join('hooks', 'register.tsx'), path.join('types', 'index.d.ts')];

/* Somebody else's skill of the same name is theirs. */
function isOurs() {
  try {
    const m = JSON.parse(fs.readFileSync(path.join(DEST, MANIFEST), 'utf8'));
    return m.name === 'pulse-chat-row' && String(m.homepage).includes('VSCode-ClaudeCode-Status-Bar');
  } catch { return false; }
}

function main() {
  const there = fs.existsSync(DEST);
  const ours = there && isOurs();
  const has = (flag) => process.argv.indexOf(flag) >= 0;

  if (has('--update') && !ours) return;
  if (there && !ours) {
    console.error('ERROR: ' + DEST + ' is already there and is not Claude Pulse\'s. Left as it is.');
    process.exit(2);
  }
  if (has('--remove')) {
    if (!there) {
      console.error('ERROR: the chat row is not installed.');
      process.exit(3);
    }
    fs.rmSync(DEST, { recursive: true, force: true });
    console.log('Removed ' + DEST);
    return;
  }

  // Read everything first: a missing file should fail before anything is written.
  const want = FILES.map((f) => [f, fs.readFileSync(path.join(SRC, f), 'utf8')]);

  if (!there) {
    // Put together elsewhere and moved in whole, so that a running session
    // never sees, and a failure never leaves, half a mod.
    const tmp = path.join(PULSE_DIR, 'chat-row.tmp-' + process.pid);
    fs.rmSync(tmp, { recursive: true, force: true });
    for (const [f, text] of want) {
      fs.mkdirSync(path.dirname(path.join(tmp, f)), { recursive: true });
      fs.writeFileSync(path.join(tmp, f), text);
    }
    fs.mkdirSync(SKILLS, { recursive: true });
    fs.renameSync(tmp, DEST);
    console.log('Installed the chat row in ' + DEST);
    return;
  }
  for (const [f, text] of want) {
    const file = path.join(DEST, f);
    let have = null;
    try { have = fs.readFileSync(file, 'utf8'); } catch { /* missing: written below */ }
    if (have === text) continue;
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const tmp = file + '.tmp-' + process.pid;
    fs.writeFileSync(tmp, text);
    fs.renameSync(tmp, file);
    console.log('Updated ' + file);
  }
}

main();
