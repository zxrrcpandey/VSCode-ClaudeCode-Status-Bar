#!/usr/bin/env node
/*
 * Installs Claude Pulse hooks into ~/.claude/settings.json.
 * - Backs up settings.json first (settings.json.claude-pulse-backup-<timestamp>)
 * - Copies hooks/hook.js to ~/.claude/claude-pulse/hook.js (stable path)
 * - Idempotent: removes previous claude-pulse commands (only those) before adding
 * - Atomic writes: never leaves settings.json half-written
 *
 * With --update it brings an existing install up to date and does nothing else:
 * no hooks of ours there, or nothing missing, and no file is touched.
 *
 * Runs under Node from the repo, or under the macOS app's JavaScriptCore runner
 * (pulse-hook), which sets:
 *   PULSE_HOOK_COMMAND  the command to register (the native runner, no Node)
 *   PULSE_HOOK_SRC      where hook.js lives inside the app bundle
 */
'use strict';

const fs = require('fs');
const path = require('path');
const os = require('os');

const HOME = os.homedir();
const SETTINGS = path.join(HOME, '.claude', 'settings.json');
const PULSE_DIR = path.join(HOME, '.claude', 'claude-pulse');
const HOOK_DEST = path.join(PULSE_DIR, 'hook.js');
const HOOK_SRC = process.env.PULSE_HOOK_SRC || path.join(__dirname, '..', 'hooks', 'hook.js');
// Matches only this project's installed hook commands — the Node flavour and
// the native runner — not arbitrary mentions. Either replaces the other.
const MARKERS = [path.join('claude-pulse', 'hook.js'), path.join('claude-pulse', 'pulse-hook')];

const EVENTS = [
  'SessionStart',
  'UserPromptSubmit',
  'PreToolUse',
  'PostToolUse',
  'PostToolUseFailure',
  'PermissionRequest',
  'PermissionDenied',
  'Notification',
  'Stop',
  'StopFailure',
  'SubagentStart',
  'SubagentStop',
  'TaskCreated',
  'TaskCompleted',
  'SessionEnd',
];

// Newer events, registered only where every Claude Code on this Mac accepts
// them. Up to 2.1.331, one event name it does not know makes Claude Code stop
// at start with "Settings Error" and skip the whole of settings.json — seen
// with 2.1.69 — so registering one too early costs far more than it gives.
const NEWER_EVENTS = ['Interrupt', 'PostModelSwitch'];
const NEWER_FROM = [2, 1, 332];

function versionIn(name) {
  const m = /(\d+)\.(\d+)\.(\d+)/.exec(name);
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
}
// As numbers: as text, 2.1.69 sorts above 2.1.296.
function older(a, b) {
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] < b[i];
  return false;
}

/* The newest Claude Code in each place one is kept: every editor's extension
 * folder, and the native installer's. */
function installedVersions() {
  const places = ['.vscode', '.vscode-insiders', '.cursor', '.windsurf']
    .map((d) => [path.join(HOME, d, 'extensions'), 'anthropic.claude-code-'])
    .concat([[path.join(HOME, '.local', 'share', 'claude', 'versions'), '']]);
  const out = [];
  for (const [dir, prefix] of places) {
    let names = [];
    try { names = fs.readdirSync(dir); } catch { continue; }
    let best = null;
    for (const n of names) {
      const v = n.indexOf(prefix) === 0 ? versionIn(n) : null;
      if (v && (!best || older(best, v))) best = v;
    }
    if (best) out.push(best);
  }
  return out;
}

/* Versions that already refuse one of the events in the list above have
 * nothing more to lose, so they do not hold the newer ones back. */
const ALL_EVENTS_FROM = [2, 1, 89];
function newerEventsFit(versions) {
  const matter = versions.filter((v) => !older(v, ALL_EVENTS_FROM));
  return matter.length > 0 && !matter.some((v) => older(v, NEWER_FROM));
}

function isPulseCommand(h) {
  return h && typeof h.command === 'string' && MARKERS.some((m) => h.command.includes(m));
}

// Remove only our commands from a list of entry groups; keep everything else,
// including user commands that share a group with ours. Drop groups that end
// up with an empty hooks array.
function withoutPulse(entries) {
  return entries
    .map((e) => {
      if (!e || !Array.isArray(e.hooks)) return e;
      return { ...e, hooks: e.hooks.filter((h) => !isPulseCommand(h)) };
    })
    .filter((e) => !(e && Array.isArray(e.hooks) && e.hooks.length === 0));
}

function writeFileAtomic(file, content) {
  const tmp = file + '.tmp-' + process.pid;
  fs.writeFileSync(tmp, content);
  fs.renameSync(tmp, file);
}

const UPDATE = process.argv.indexOf('--update') >= 0;

/* The command an install already uses, so that an update does not swap the
 * Node flavour for the native one, or the other way about. */
function currentCommand(hooks) {
  for (const event of Object.keys(hooks || {})) {
    for (const e of Array.isArray(hooks[event]) ? hooks[event] : []) {
      const own = e && Array.isArray(e.hooks) && e.hooks.find(isPulseCommand);
      if (own) return own.command;
    }
  }
  return null;
}

function main() {
  // 1. Read + parse existing settings. Abort on parse failure — never clobber.
  let settings = {};
  if (fs.existsSync(SETTINGS)) {
    const raw = fs.readFileSync(SETTINGS, 'utf8');
    try {
      settings = JSON.parse(raw);
    } catch (e) {
      console.error('ERROR: ' + SETTINGS + ' is not valid JSON — not touching it.');
      console.error(String(e.message || e));
      process.exit(1);
    }
  }
  const before = JSON.stringify(settings);
  const existingCommand = currentCommand(settings.hooks);
  if (UPDATE && !existingCommand) return;

  // 2. Merge hook entries. Nothing is written yet.
  const cmd = (UPDATE && existingCommand) || process.env.PULSE_HOOK_COMMAND || ('node "' + HOOK_DEST + '"');
  if (!settings.hooks || typeof settings.hooks !== 'object') settings.hooks = {};
  const fit = newerEventsFit(installedVersions());
  const events = fit ? EVENTS.concat(NEWER_EVENTS) : EVENTS;
  if (!fit) {
    // Left over from when they did fit, they would now be the unknown name.
    for (const event of NEWER_EVENTS) {
      if (!Array.isArray(settings.hooks[event])) continue;
      settings.hooks[event] = withoutPulse(settings.hooks[event]);
      if (!settings.hooks[event].length) delete settings.hooks[event];
    }
  }
  for (const event of events) {
    const existing = Array.isArray(settings.hooks[event]) ? settings.hooks[event] : [];
    if (UPDATE && existing.some((e) => e && Array.isArray(e.hooks) && e.hooks.some(isPulseCommand))) continue;
    const kept = withoutPulse(existing);
    kept.push({ hooks: [{ type: 'command', command: cmd, timeout: 10 }] });
    settings.hooks[event] = kept;
  }
  const changed = JSON.stringify(settings) !== before;
  if (UPDATE && !changed) return;

  // 3. Backup.
  if (fs.existsSync(SETTINGS)) {
    const backup = SETTINGS + '.claude-pulse-backup-' + new Date().toISOString().replace(/[:.]/g, '-');
    fs.copyFileSync(SETTINGS, backup);
    console.log('Backed up settings to ' + backup);
  }

  // 4. Install the hook script at a stable path (atomically — a live session's
  //    hook may execute it at any moment during a reinstall).
  fs.mkdirSync(path.join(PULSE_DIR, 'state'), { recursive: true });
  writeFileAtomic(HOOK_DEST, fs.readFileSync(HOOK_SRC, 'utf8'));
  console.log('Installed hook script at ' + HOOK_DEST);

  // 5. And only now the settings that point at it.
  writeFileAtomic(SETTINGS, JSON.stringify(settings, null, 2) + '\n');
  console.log('Hooks added to ' + SETTINGS + ' for: ' + events.join(', '));
  if (!fit) {
    console.log('Left out ' + NEWER_EVENTS.join(' and ') + ': they need every Claude Code here to be '
      + NEWER_FROM.join('.') + ' or newer. Run this again after updating.');
  }
  console.log('Done. New Claude Code sessions will report their state.');
}

main();
