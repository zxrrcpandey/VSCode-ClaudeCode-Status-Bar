#!/usr/bin/env node
/* Regression tests for the waiting-state semantics: drives the real
 * hooks/hook.js and mirrors extension.js effectiveState() exactly.
 *   node scripts/test-waiting.js
 *
 * Always in a throwaway HOME of its own. It used to trust the caller to set
 * one, and run plainly it emptied the real state directory and left nine fake
 * sessions sitting in the menu as "agent needs you".
 */
'use strict';
const fs = require('fs');
const path = require('path');
const os = require('os');
const cp = require('child_process');

const REPO = path.join(__dirname, '..');
const HOME = fs.mkdtempSync(path.join(os.tmpdir(), 'pulse-waiting-'));
const DIR = path.join(HOME, '.claude', 'claude-pulse', 'state');
const ENV = Object.assign({}, process.env, { HOME });
const TIMEOUT_MS = 45000;          // package.json default
const PROVISIONAL_MS = Infinity;   // provisionalWaitSeconds: 0 (default)

// --- mirror of extension.js effectiveState (waiting branch) ---
function effectiveState(s, now) {
  if (s.state === 'done' && now - (s.ended_at || s.updated_at || 0) > 15000) return 'idle';
  if (s.state === 'idle' && s.interrupted && now - (s.ended_at || 0) <= 15000) return 'stopped';
  if (s.state === 'waiting') {
    const confirmed = ('waiting_confirmed' in s) ? !!s.waiting_confirmed : true;
    const age = now - (s.waiting_since || s.updated_at || 0);
    if (!confirmed && age < PROVISIONAL_MS) return 'working';
    if (s.reason !== 'question' && s.reason !== 'agent') {
      const confAge = now - (s.confirmed_at || s.waiting_since || s.updated_at || 0);
      if (confAge > TIMEOUT_MS) return 'working';
    }
    return 'waiting';
  }
  return s.state;
}

// PULSE_HOOK_BIN=<path to pulse-hook> runs the same scenarios through the macOS
// app's JavaScriptCore runner instead of Node, to prove the two agree.
const HOOK_BIN = process.env.PULSE_HOOK_BIN;
const fire = (sid, o) => cp.execFileSync(HOOK_BIN || 'node',
  HOOK_BIN ? ['run', path.join(REPO, 'hooks/hook.js')] : [path.join(REPO, 'hooks/hook.js')],
  { input: JSON.stringify(Object.assign({ session_id: sid, cwd: '/tmp/p' }, o)), env: ENV });
const read = (sid) => JSON.parse(fs.readFileSync(path.join(DIR, sid + '.json'), 'utf8'));
const write = (sid, s) => { fs.mkdirSync(DIR, { recursive: true }); fs.writeFileSync(path.join(DIR, sid + '.json'), JSON.stringify(s)); };
const age = (sid, ms) => { const s = read(sid); for (const k of ['waiting_since', 'confirmed_at', 'started_at', 'updated_at']) if (s[k]) s[k] -= ms; write(sid, s); };

let pass = 0, fail = 0;
function check(name, got, want) {
  const ok = got === want;
  console.log((ok ? '  PASS  ' : '  FAIL  ') + name + '  → ' + got + (ok ? '' : '  (expected ' + want + ')'));
  ok ? pass++ : fail++;
}

// 1. The reported bug: subagent permission flood must never show yellow.
{
  const sid = 't1';
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  for (let i = 0; i < 20; i++) {
    fire(sid, { hook_event_name: 'PreToolUse', tool_name: 'Bash', agent_id: 'ag' + (i % 4), agent_type: 'workflow-subagent' });
    fire(sid, { hook_event_name: 'PermissionRequest', tool_name: 'Bash', agent_id: 'ag' + (i % 4), agent_type: 'workflow-subagent' });
  }
  check('subagent permission flood stays quiet', effectiveState(read(sid), Date.now()), 'working');
}

// 2. Auto-approved main request during a long command: quiet, even after minutes.
{
  const sid = 't2';
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  fire(sid, { hook_event_name: 'PreToolUse', tool_name: 'Bash' });
  fire(sid, { hook_event_name: 'PermissionRequest', tool_name: 'Bash' });
  check('auto-approved request is quiet immediately', effectiveState(read(sid), Date.now()), 'working');
  age(sid, 300000);
  check('auto-approved request still quiet after 5 min', effectiveState(read(sid), Date.now()), 'working');
}

// 3. CRITICAL: a real dialog confirmed while a stale provisional wait stands.
{
  const sid = 't3';
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  fire(sid, { hook_event_name: 'PermissionRequest', tool_name: 'Bash' });
  age(sid, 300000);                                   // long command has been running 5 min
  fire(sid, { hook_event_name: 'Notification', notification_type: 'permission_prompt' });
  check('dialog confirmed after stale provisional shows', effectiveState(read(sid), Date.now()), 'waiting');
  const s = read(sid);
  check('  …and its start time is preserved (real age)', s.waiting_since < s.confirmed_at - 200000, true);
}

// 4. Repeat notification re-arms an expired confirmed wait.
{
  const sid = 't4';
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  fire(sid, { hook_event_name: 'Notification', notification_type: 'permission_prompt' });
  age(sid, 60000);
  check('confirmed permission ages out (approval fires no event)', effectiveState(read(sid), Date.now()), 'working');
  fire(sid, { hook_event_name: 'Notification', notification_type: 'permission_prompt' });
  check('  …repeat notification re-arms it', effectiveState(read(sid), Date.now()), 'waiting');
}

// 5. Questions and agent prompts are never aged out.
{
  const sid = 't5';
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  fire(sid, { hook_event_name: 'PreToolUse', tool_name: 'AskUserQuestion' });
  age(sid, 600000);
  check('question wait survives 10 min', effectiveState(read(sid), Date.now()), 'waiting');
  fire(sid, { hook_event_name: 'PostToolUse', tool_name: 'AskUserQuestion' });
  check('  …and clears when answered', effectiveState(read(sid), Date.now()), 'working');

  const sid2 = 't5b';
  fire(sid2, { hook_event_name: 'UserPromptSubmit' });
  fire(sid2, { hook_event_name: 'Notification', notification_type: 'agent_needs_input' });
  age(sid2, 600000);
  check('agent prompt survives 10 min', effectiveState(read(sid2), Date.now()), 'waiting');
  check('  …and is labelled as an agent wait', read(sid2).reason, 'agent');
}

// 6. Legacy state file from a pre-0.10.1 hook: degrade, do not hide.
{
  const now = Date.now();
  const legacy = { session_id: 't6', cwd: '/tmp/p', cwds: ['/tmp/p'], state: 'waiting', reason: 'permission',
    tool: 'Bash', waiting_since: now - 5000, updated_at: now - 5000, started_at: now - 9000 };
  write('t6', legacy);
  check('legacy file (no waiting_confirmed) still shows', effectiveState(read('t6'), Date.now()), 'waiting');
}

// 7. A real dialog survives a concurrent subagent flood.
{
  const sid = 't7';
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  fire(sid, { hook_event_name: 'Notification', notification_type: 'permission_prompt' });
  for (let i = 0; i < 15; i++) fire(sid, { hook_event_name: 'PermissionRequest', tool_name: 'Bash', agent_id: 'agZ', agent_type: 'workflow-subagent' });
  check('real dialog survives subagent flood', effectiveState(read(sid), Date.now()), 'waiting');
  fire(sid, { hook_event_name: 'PostToolUse', tool_name: 'Bash' });
  check('  …and clears once the tool actually runs', effectiveState(read(sid), Date.now()), 'working');
}

// 8. Denial clears the wait.
{
  const sid = 't8';
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  fire(sid, { hook_event_name: 'Notification', notification_type: 'permission_prompt' });
  fire(sid, { hook_event_name: 'PermissionDenied', tool_name: 'Bash' });
  check('denial clears the wait', effectiveState(read(sid), Date.now()), 'working');
}

// 9. A turn stopped by hand: Stop never fires for it.
{
  const sid = 't9';
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  fire(sid, { hook_event_name: 'PreToolUse', tool_name: 'Bash' });
  fire(sid, { hook_event_name: 'Interrupt', source: 'user', reason: 'stop' });
  check('a stopped turn says so at once', effectiveState(read(sid), Date.now()), 'stopped');
  fire(sid, { hook_event_name: 'PostToolUseFailure', tool_name: 'Bash' });
  check('  …the cut-off tool reporting in late does not revive it', effectiveState(read(sid), Date.now()), 'stopped');
  fire(sid, { hook_event_name: 'PostToolUse', tool_name: 'Bash', agent_id: 'ag9', agent_type: 'x' });
  check('  …nor does a subagent doing the same', effectiveState(read(sid), Date.now()), 'stopped');
  const s = read(sid); s.ended_at -= 20000; write(sid, s);
  check('  …then it fades to idle', effectiveState(read(sid), Date.now()), 'idle');
  fire(sid, { hook_event_name: 'PreToolUse', tool_name: 'Bash' });
  check('  …and real new work shows as working', effectiveState(read(sid), Date.now()), 'working');
  fire(sid, { hook_event_name: 'Interrupt', source: 'user', reason: 'stop' });
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  check('  …as does the next message', [effectiveState(read(sid), Date.now()), read(sid).interrupted].join(), 'working,false');
  fire(sid, { hook_event_name: 'Notification', notification_type: 'permission_prompt' });
  fire(sid, { hook_event_name: 'Interrupt', source: 'user', reason: 'permission_denied' });
  check('  …and stopping at a permission prompt clears the bell', effectiveState(read(sid), Date.now()), 'stopped');
}

// 10. Changing model with a warm cache, before the next message pays for it.
{
  const sid = 't10';
  const sw = (from, to, o) => fire(sid, Object.assign({ hook_event_name: 'PostModelSwitch', from_model: from, to_model: to,
    source: 'picker', context_tokens: 320000, prompt_cache_warm: true, estimated_cache_write_usd: 2.56 }, o));
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  fire(sid, { hook_event_name: 'Stop' });
  sw('a', 'b');
  check('a model change is noted with its size', [read(sid).switched.ctx, read(sid).switched.usd].join(), '320000,2.56');
  check('  …without disturbing the state', read(sid).state, 'done');
  sw('b', 'c');
  check('  …a second change still remembers the model with the cache', read(sid).switched.from + read(sid).switched.to, 'ac');
  sw('c', 'a');
  check('  …changing back clears it', read(sid).switched, null);
  sw('a', 'b', { prompt_cache_warm: false });
  check('  …a cold chat has nothing to lose', read(sid).switched, null);
  sw('a', 'b', { source: 'auto' });
  check('  …a switch Claude Code made itself is not yours to undo', read(sid).switched, null);
  sw('a', 'b');
  fire(sid, { hook_event_name: 'UserPromptSubmit' });
  check('  …and the next message makes it history', read(sid).switched, null);
}

// 11. The newer hook events are registered only where every install takes them.
{
  const install = (versions, cli) => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), 'pulse-install-'));
    for (const v of versions) fs.mkdirSync(path.join(home, '.vscode/extensions/anthropic.claude-code-' + v + '-darwin-arm64'), { recursive: true });
    if (cli) fs.mkdirSync(path.join(home, '.local/share/claude/versions', cli), { recursive: true });
    fs.mkdirSync(path.join(home, '.claude'), { recursive: true });
    const mine = { hooks: [{ type: 'command', command: 'echo mine' }] };
    fs.writeFileSync(path.join(home, '.claude/settings.json'), JSON.stringify({ hooks: { Interrupt: [mine] } }));
    const script = path.join(REPO, 'scripts/install-hooks.js');
    const run = () => cp.execFileSync(HOOK_BIN || 'node', HOOK_BIN ? ['run', script] : [script],
      { env: Object.assign({}, process.env, { HOME: home, PULSE_HOOK_SRC: path.join(REPO, 'hooks/hook.js') }) });
    run(); run();
    const h = JSON.parse(fs.readFileSync(path.join(home, '.claude/settings.json'), 'utf8')).hooks;
    fs.rmSync(home, { recursive: true, force: true });
    return [h.Interrupt.length, !!h.PostModelSwitch, h.Stop.length].join();
  };
  check('new enough → newer events added once, the user’s own kept', install(['2.1.69', '2.1.351']), '2,true,1');
  check('  …an older CLI that would choke on them holds them back', install(['2.1.351'], '2.1.300'), '1,false,1');
  check('  …one that already refuses the rest does not', install(['2.1.351'], '2.1.69'), '2,true,1');
  check('  …and nothing found means nothing risked', install([]), '1,false,1');
}

// 12. An update adds what is missing and leaves everything else as it was.
{
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'pulse-update-'));
  const file = path.join(home, '.claude/settings.json');
  fs.mkdirSync(path.join(home, '.vscode/extensions/anthropic.claude-code-2.1.351-darwin-arm64'), { recursive: true });
  fs.mkdirSync(path.join(home, '.claude'), { recursive: true });
  const script = path.join(REPO, 'scripts/install-hooks.js');
  const run = (...args) => cp.execFileSync(HOOK_BIN || 'node', (HOOK_BIN ? ['run', script] : [script]).concat(args),
    { env: Object.assign({}, process.env, { HOME: home, PULSE_HOOK_SRC: path.join(REPO, 'hooks/hook.js'), PULSE_HOOK_COMMAND: '"/x/claude-pulse/pulse-hook"' }) });
  const backups = () => fs.readdirSync(path.join(home, '.claude')).filter((f) => f.includes('backup')).length;
  fs.writeFileSync(file, '{"model":"x"}');
  run('--update');
  check('an update does not install hooks nobody asked for', fs.readFileSync(file, 'utf8') + backups(), '{"model":"x"}0');
  const node = 'node "/h/.claude/claude-pulse/hook.js"';
  fs.writeFileSync(file, JSON.stringify({ model: 'x', hooks: { Stop: [{ hooks: [{ type: 'command', command: node }] }, { hooks: [{ type: 'command', command: 'mine' }] }] } }));
  run('--update');
  const h = JSON.parse(fs.readFileSync(file, 'utf8')).hooks;
  check('  …it adds the missing events with the command already in use', h.Interrupt[0].hooks[0].command, node);
  check('  …in front of nothing that was there', h.Stop.map((e) => e.hooks[0].command).join(), node + ',mine');
  const was = fs.readFileSync(file, 'utf8'), n = backups();
  run('--update');
  check('  …and a second one writes nothing', fs.readFileSync(file, 'utf8') === was && backups() === n, true);
  fs.rmSync(home, { recursive: true, force: true });
}

fs.rmSync(HOME, { recursive: true, force: true });
console.log('\n' + pass + ' passed, ' + fail + ' failed');
process.exit(fail ? 1 : 0);
