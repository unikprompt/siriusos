import { describe, it, expect, beforeEach, afterEach } from 'vitest';
import { execFileSync } from 'child_process';
import { mkdtempSync, writeFileSync, rmSync, existsSync, mkdirSync, utimesSync, chmodSync } from 'fs';
import { join } from 'path';
import { tmpdir } from 'os';

// The watchdog is a standalone bash script (it must survive the daemon and the
// agent being dead), so we test it as a black box: run it in dry-run with
// injected fixtures and a frozen "now", and assert its decision from stdout.
const SCRIPT = join(process.cwd(), 'scripts/self-healing/orq-silence-watchdog.sh');

const HB_ISO = '2026-01-01T00:00:00Z';
const HB_EPOCH = Math.floor(Date.parse(HB_ISO) / 1000);
const H = 3600;

let dir: string;
let hbFile: string;
let stateFile: string;
let logFile: string;
let userStopFile: string;
let sessionSeenFile: string;
let memDir: string;
let stdoutFile: string;
let loginStateFile: string;
let fakeClaude: string;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'orq-wd-'));
  hbFile = join(dir, 'heartbeat.json');
  stateFile = join(dir, 'state');
  logFile = join(dir, 'wd.log');
  userStopFile = join(dir, '.user-stop'); // created only in the legit-silence test
  sessionSeenFile = join(dir, 'session-seen'); // wedge history; pre-seeded per wedge test
  memDir = join(dir, 'memory'); // agent memory notes; empty by default (MEM_SEEN=0)
  mkdirSync(memDir);
  stdoutFile = join(dir, 'stdout.log'); // agent PTY output; created only in the login tests
  loginStateFile = join(dir, 'login-state'); // login-check throttle + previous verdict
  fakeClaude = join(dir, 'fake-claude'); // stand-in CLI; created only in the login-expiry tests
  writeFileSync(hbFile, JSON.stringify({ agent: 'orquestador', last_heartbeat: HB_ISO }));
});

// Install a stand-in `claude` whose `auth status --json` prints `body` verbatim.
// The real CLI is never called from tests: its answer depends on the machine.
function fakeAuthStatus(body: string, exitCode = 0): void {
  const out = join(dir, 'auth-status.out');
  writeFileSync(out, body);
  writeFileSync(fakeClaude, `#!/bin/bash\ncat "${out}"\nexit ${exitCode}\n`);
  chmodSync(fakeClaude, 0o755);
}

// What `claude auth status --json` looks like for a subscription login.
function authJson(loggedIn: boolean, loginExpiresAt: string | number | null): string {
  return JSON.stringify({ loggedIn, authMethod: loggedIn ? 'claude.ai' : 'none', loginExpiresAt }, null, 2);
}

// Write heartbeat.json with an explicit status (daemon-written = "[watchdog] …",
// or a session-written string) and last_heartbeat.
function writeHb(status: string, iso = HB_ISO): void {
  writeFileSync(hbFile, JSON.stringify({ agent: 'orquestador', status, last_heartbeat: iso }));
}

// Drop a memory note whose mtime is the durable "session did real work" signal.
function writeMem(mtimeEpoch: number, name = '2026-01-01.md'): void {
  const p = join(memDir, name);
  writeFileSync(p, '## cycle\n');
  utimesSync(p, mtimeEpoch, mtimeEpoch); // atime, mtime in epoch seconds
}

afterEach(() => {
  rmSync(dir, { recursive: true, force: true });
});

function run(nowEpoch: number, extra: Record<string, string> = {}): string {
  return execFileSync('bash', [SCRIPT], {
    encoding: 'utf-8',
    env: {
      ...process.env,
      ORQ_WATCHDOG_DRY_RUN: '1',
      ORQ_WATCHDOG_STALE_HOURS: '9',
      ORQ_WATCHDOG_REALERT_HOURS: '4',
      ORQ_WATCHDOG_USERSTOP_CEILING_HOURS: '24',
      ORQ_WATCHDOG_WEDGE_HOURS: '9',
      ORQ_WATCHDOG_HEARTBEAT_FILE: hbFile,
      ORQ_WATCHDOG_STATE_FILE: stateFile,
      ORQ_WATCHDOG_LOG_FILE: logFile,
      ORQ_WATCHDOG_USER_STOP_FILE: userStopFile,
      ORQ_WATCHDOG_SESSION_SEEN_FILE: sessionSeenFile,
      ORQ_WATCHDOG_MEM_DIR: memDir, // empty by default -> MEM_SEEN=0 -> no effect
      ORQ_WATCHDOG_STDOUT_FILE: stdoutFile, // absent by default -> no login check
      // Off by default: the heartbeat tests must not depend on whether a real
      // `claude` CLI (and a real login) exists on the machine running them.
      ORQ_WATCHDOG_LOGIN_CHECK: '0',
      ORQ_WATCHDOG_LOGIN_STATE_FILE: loginStateFile,
      ORQ_WATCHDOG_CLAUDE_BIN: fakeClaude,
      ORQ_WATCHDOG_NOW_EPOCH: String(nowEpoch),
      ...extra,
    },
  });
}

describe('orq-silence-watchdog', () => {
  it('fresh heartbeat (1h old, under 9h): OK, no alarm', () => {
    const out = run(HB_EPOCH + 1 * H);
    expect(out).toMatch(/\bOK:/);
    expect(out).not.toMatch(/ALARM/);
    expect(out).not.toMatch(/would send/);
  });

  it('one missed cycle (8h old, still under 9h): OK, no alarm — no false positive', () => {
    const out = run(HB_EPOCH + 8 * H);
    expect(out).toMatch(/\bOK:/);
    expect(out).not.toMatch(/ALARM/);
  });

  it('silence beyond threshold (10h old, over 9h): ALARM + dry-run alert', () => {
    const out = run(HB_EPOCH + 10 * H);
    expect(out).toMatch(/ALARM/);
    expect(out).toMatch(/DRY-RUN: would send/);
    expect(out).toMatch(/orquestador/);
    expect(out).toMatch(/10h/);
  });

  it('intentional silence (.user-stop, under the 24h ceiling): SKIP, no alarm', () => {
    writeFileSync(userStopFile, 'stopped via siriusos stop');
    const out = run(HB_EPOCH + 10 * H); // stopped, but only 10h — normal intentional stop
    expect(out).toMatch(/SKIP:.*user-stop/);
    expect(out).not.toMatch(/ALARM/);
    expect(out).not.toMatch(/would send/);
  });

  it('.user-stop past the 24h ceiling: ALARM as a question (orphaned vs intentional)', () => {
    // An orphaned .user-stop during a real outage is documented behavior in this
    // system; past the ceiling we must not stay silent — we ask.
    writeFileSync(userStopFile, 'stopped via siriusos stop');
    const out = run(HB_EPOCH + 30 * H); // 30h > 24h ceiling
    expect(out).toMatch(/ALARM/);
    expect(out).toMatch(/DRY-RUN: would send/);
    expect(out).toMatch(/marcador huérfano/);
    expect(out).toMatch(/30h/);
  });

  it('re-alert throttle: second run inside the cooldown does not re-send', () => {
    // First run at 10h stale -> alarms and records the alert time in STATE_FILE.
    const first = run(HB_EPOCH + 10 * H);
    expect(first).toMatch(/ALARM/);
    expect(existsSync(stateFile)).toBe(true);
    // Second run 1h later (still stale, within the 4h cooldown) -> no re-send.
    const second = run(HB_EPOCH + 11 * H);
    expect(second).toMatch(/within re-alert cooldown/);
    expect(second).not.toMatch(/DRY-RUN: would send/);
  });

  // ----- Wedge signal: alive but stuck -----

  it('wedged: heartbeat fresh (daemon filler) but session status stale -> ALARM, restart --fresh', () => {
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z'); // daemon-written
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 10 * H)); // session last wrote 10h before HB
    const out = run(HB_EPOCH + 1 * H); // heartbeat only 1h old (not dead); session ~11h stale
    expect(out).toMatch(/ALARM/);
    expect(out).toMatch(/DRY-RUN: would send/);
    expect(out).toMatch(/VIVO/);
    expect(out).toMatch(/restart orquestador --fresh/);
  });

  it('session wrote its own status: not wedged, history refreshed even if the file was stale', () => {
    writeHb('online — standby'); // session-written, fresh
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 20 * H)); // stale history...
    const out = run(HB_EPOCH + 1 * H); // ...but the session just wrote, so no wedge
    expect(out).toMatch(/\bOK:/);
    expect(out).not.toMatch(/ALARM/);
  });

  it('daemon status but session seen recently (under 9h): not wedged, OK', () => {
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z');
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 2 * H)); // session ~3h stale at run time
    const out = run(HB_EPOCH + 1 * H);
    expect(out).toMatch(/\bOK:/);
    expect(out).not.toMatch(/ALARM/);
  });

  it('bootstrap: first run, daemon status, no history -> visible BOOTSTRAP line, no alarm', () => {
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z');
    // no session-seen file exists
    const out = run(HB_EPOCH + 1 * H);
    expect(out).toMatch(/BOOTSTRAP/);
    expect(out).not.toMatch(/ALARM/);
    expect(existsSync(sessionSeenFile)).toBe(true);
  });

  it('.user-stop silences the wedge alarm too (an intentional stop is not a wedge)', () => {
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z');
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 20 * H)); // would be wedged...
    writeFileSync(userStopFile, 'stopped via siriusos stop'); // ...but intentionally stopped
    const out = run(HB_EPOCH + 1 * H); // heartbeat fresh (1h), under 24h ceiling
    expect(out).toMatch(/SKIP:.*user-stop/);
    expect(out).not.toMatch(/ALARM/);
  });

  it('dead takes precedence over wedged: stale heartbeat -> start (not restart --fresh)', () => {
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z');
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 20 * H));
    const out = run(HB_EPOCH + 12 * H); // heartbeat 12h stale -> DEAD wins over wedge
    expect(out).toMatch(/ALARM/);
    expect(out).toMatch(/start orquestador \(restart NO/);
    expect(out).not.toMatch(/--fresh/);
  });

  // ----- Memory signal: the durable session-activity fix for the 2026-09-14 race -----

  it('sampling race (2026-09-14 regression): daemon status + stalled session-seen, but a recent memory note -> NOT wedged, OK', () => {
    // Exactly the false positive that alarmed Mario: the status field happens to
    // be a daemon "[watchdog]" filler at sample time and the session-seen tracker
    // stalled hours ago — but the agent's memory shows it did real work 2h ago.
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z');
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 10 * H)); // tracker stalled 10h ago
    writeMem(HB_EPOCH - 2 * H); // ...but memory advanced only 2h ago
    const out = run(HB_EPOCH + 1 * H); // heartbeat fresh (1h)
    expect(out).toMatch(/\bOK:/);
    expect(out).not.toMatch(/ALARM/);
    expect(out).not.toMatch(/would send/);
  });

  it('real wedge: daemon status + stalled session-seen AND no recent memory writes -> ALARM, restart --fresh', () => {
    // A genuinely wedged session writes no memory, so the newest note freezes too.
    // The memory signal must NOT mask this.
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z');
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 10 * H));
    writeMem(HB_EPOCH - 11 * H); // last real work 11h before HB -> still frozen
    const out = run(HB_EPOCH + 1 * H); // heartbeat fresh (1h); session ~11h stale
    expect(out).toMatch(/ALARM/);
    expect(out).toMatch(/DRY-RUN: would send/);
    expect(out).toMatch(/VIVO/);
    expect(out).toMatch(/restart orquestador --fresh/);
  });

  it('memory note fresher than a session-written status still resolves to healthy', () => {
    // Belt-and-suspenders: even if the status logic and memory disagree, SESSION_SEEN
    // takes the most recent, so a recently-active agent never false-alarms.
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z');
    // no session-seen file (would bootstrap), memory shows work 1h ago
    writeMem(HB_EPOCH - 1 * H);
    const out = run(HB_EPOCH + 2 * H);
    expect(out).not.toMatch(/ALARM/);
  });

  // ----- Expired CLI login: wedge symptom, different cause and fix (2026-12-01) -----

  function wedge(): void {
    writeHb('[watchdog] orquestador alive — idle session 2026-01-01T00:00:00Z');
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 10 * H));
  }

  it('wedge symptom + "Not logged in" in stdout -> ALARM names the login, not restart --fresh', () => {
    wedge();
    writeFileSync(stdoutFile, 'some output\r\n⏺ Login reached its time limit · Please run /login\r\nNot logged in · run /login\r\n');
    const out = run(HB_EPOCH + 1 * H);
    expect(out).toMatch(/ALARM/);
    expect(out).toMatch(/DRY-RUN: would send/);
    expect(out).toMatch(/LOGIN de Claude CLI venció/);
    expect(out).toMatch(/claude auth login/);
    expect(out).not.toMatch(/--fresh/);
    expect(out).not.toMatch(/Probable traba/);
  });

  it('login text broken up by TUI cursor escapes is still detected', () => {
    // The PTY stream positions words with CSI codes instead of spaces.
    wedge();
    writeFileSync(stdoutFile, '\x1b[?25l\x1b[HNot\x1b[5Glogged\x1b[12Gin\x1b[15G·\x1b[17Grun\x1b[21G/login\x1b[K');
    const out = run(HB_EPOCH + 1 * H);
    expect(out).toMatch(/LOGIN de Claude CLI venció/);
    expect(out).not.toMatch(/--fresh/);
  });

  it('wedge symptom with a clean stdout -> still the tool-call wedge message', () => {
    wedge();
    writeFileSync(stdoutFile, '⏺ Ran 3 shell commands\r\n<invoke name="Bash">\r\n');
    const out = run(HB_EPOCH + 1 * H);
    expect(out).toMatch(/restart orquestador --fresh/);
    expect(out).not.toMatch(/LOGIN de Claude CLI/);
  });

  it('login text older than the inspected tail is ignored (a past, already-fixed expiry)', () => {
    wedge();
    writeFileSync(stdoutFile, 'Not logged in · run /login\r\n' + 'x'.repeat(4096));
    const out = run(HB_EPOCH + 1 * H, { ORQ_WATCHDOG_LOGIN_TAIL_BYTES: '1024' });
    expect(out).toMatch(/restart orquestador --fresh/);
    expect(out).not.toMatch(/LOGIN de Claude CLI/);
  });

  it('healthy agent with an old "Not logged in" in stdout -> OK, the login check never alarms on its own', () => {
    writeHb('online — standby');
    writeFileSync(stdoutFile, 'Not logged in · run /login\r\n');
    const out = run(HB_EPOCH + 1 * H);
    expect(out).toMatch(/\bOK:/);
    expect(out).not.toMatch(/ALARM/);
  });
});

describe('orq-silence-watchdog: Claude CLI login expiry', () => {
  const D = 24 * H;
  const NOW = HB_EPOCH + 1 * H; // heartbeat is fresh, so only the login check can alert
  const ON = { ORQ_WATCHDOG_LOGIN_CHECK: '1' };
  const iso = (epoch: number) => new Date(epoch * 1000).toISOString(); // with milliseconds

  it('login ends in 20 days (over the 7-day warning): OK, no alert', () => {
    fakeAuthStatus(authJson(true, iso(NOW + 20 * D)));
    const out = run(NOW, ON);
    expect(out).toMatch(/LOGIN-CHECK OK:.*20d left/);
    expect(out).not.toMatch(/would send/);
    expect(existsSync(loginStateFile)).toBe(false);
  });

  it('warning window is 7 days by default: 8 days left is quiet, 6 days left warns', () => {
    fakeAuthStatus(authJson(true, iso(NOW + 8 * D + H)));
    expect(run(NOW, ON)).not.toMatch(/would send/);
    fakeAuthStatus(authJson(true, iso(NOW + 6 * D + H)));
    expect(run(NOW, ON)).toMatch(/DRY-RUN: text: .*vence en 6d 1h/);
  });

  it('login ends in 3 days: warns ahead, naming the date and claude auth login', () => {
    fakeAuthStatus(authJson(true, iso(NOW + 3 * D + 2 * H)));
    const out = run(NOW, ON);
    expect(out).toMatch(/LOGIN-ALARM: Claude CLI login is expiring/);
    expect(out).toMatch(/DRY-RUN: text: .*vence en 3d 2h/);
    expect(out).toMatch(/claude auth login/);
    // The target agent is healthy and still reported as such: the two are independent.
    expect(out).toMatch(/\bOK: orquestador/);
  });

  it('accepts the end date as epoch milliseconds, epoch seconds or a bare date', () => {
    for (const value of [(NOW + 2 * D) * 1000, NOW + 2 * D, iso(NOW + 2 * D).slice(0, 10)]) {
      rmSync(loginStateFile, { force: true });
      fakeAuthStatus(authJson(true, value));
      expect(run(NOW, ON), String(value)).toMatch(/LOGIN-ALARM: Claude CLI login is expiring/);
    }
  });

  it('logged out: alerts at once that the login expired, even though the CLI exits non-zero', () => {
    fakeAuthStatus(authJson(false, null), 1);
    const out = run(NOW, ON);
    expect(out).toMatch(/LOGIN-ALARM: Claude CLI login is expired/);
    expect(out).toMatch(/DRY-RUN: text: .*LOGIN de Claude CLI está vencido/);
    expect(out).toMatch(/claude auth login/);
  });

  it('logged in with no end date (token or API-key auth): OK, no alert', () => {
    fakeAuthStatus(authJson(true, null));
    const out = run(NOW, ON);
    expect(out).toMatch(/LOGIN-CHECK OK:.*no end date/);
    expect(out).not.toMatch(/would send/);
  });

  it('expiring: reminds once a day, not on every 30-min tick', () => {
    fakeAuthStatus(authJson(true, iso(NOW + 4 * D)));
    expect(run(NOW, ON)).toMatch(/would send/);
    const again = run(NOW + 1 * H, ON);
    expect(again).toMatch(/LOGIN-ALARM \(expiring\) but within re-alert cooldown/);
    expect(again).not.toMatch(/would send/);
    expect(run(NOW + 25 * H, ON)).toMatch(/would send/);
  });

  it('expiring -> expired alerts immediately, ignoring the daily cooldown', () => {
    fakeAuthStatus(authJson(true, iso(NOW + 4 * D)));
    expect(run(NOW, ON)).toMatch(/is expiring/);
    fakeAuthStatus(authJson(false, null), 1);
    const out = run(NOW + 1 * H, ON);
    expect(out).toMatch(/LOGIN-ALARM: Claude CLI login is expired/);
    expect(out).toMatch(/would send/);
  });

  it('expired: re-alerts on the 4h cadence, not the daily one', () => {
    fakeAuthStatus(authJson(false, null), 1);
    expect(run(NOW, ON)).toMatch(/would send/);
    expect(run(NOW + 2 * H, ON)).not.toMatch(/would send/);
    expect(run(NOW + 5 * H, ON)).toMatch(/would send/);
  });

  it('renewed login clears the state, so the next expiry warns again from scratch', () => {
    fakeAuthStatus(authJson(true, iso(NOW + 4 * D)));
    expect(run(NOW, ON)).toMatch(/would send/);
    fakeAuthStatus(authJson(true, iso(NOW + 28 * D)));
    expect(run(NOW + 1 * H, ON)).toMatch(/LOGIN-CHECK OK/);
    expect(existsSync(loginStateFile)).toBe(false);
    fakeAuthStatus(authJson(true, iso(NOW + 4 * D)));
    expect(run(NOW + 2 * H, ON)).toMatch(/would send/);
  });

  it('unreadable CLI answer: quiet the first time, alerts that the check is broken if it repeats', () => {
    fakeAuthStatus('Error: something went wrong\n', 1);
    const first = run(NOW, ON);
    expect(first).toMatch(/could not read the login state \(first time\)/);
    expect(first).not.toMatch(/would send/);
    const second = run(NOW + 1 * H, ON);
    expect(second).toMatch(/LOGIN-ALARM: Claude CLI login is unknown/);
    expect(second).toMatch(/DRY-RUN: text: .*NO está funcionando/);
  });

  it('an end date in a format it cannot parse is reported, never read as healthy', () => {
    // "next Tuesday" and "tomorrow" are valid input for GNU `date -d` (Linux CI)
    // and garbage for BSD date (macOS): the verdict must not depend on which.
    for (const value of ['next Tuesday', 'tomorrow', '2027-01-28T01:02:55-05:00', '28/01/2027']) {
      rmSync(loginStateFile, { force: true });
      fakeAuthStatus(authJson(true, value));
      run(NOW, ON);
      const out = run(NOW + 1 * H, ON);
      expect(out, value).toMatch(/DRY-RUN: text: .*no pude interpretar la fecha/);
      expect(out, value).toContain(value);
      expect(out, value).not.toMatch(/LOGIN-CHECK OK/);
    }
  });

  it('no claude CLI on the machine: visible SKIP, no alert, heartbeat logic unaffected', () => {
    const out = run(NOW, ON); // fakeClaude was never created
    expect(out).toMatch(/LOGIN-CHECK SKIP: claude CLI not found/);
    expect(out).not.toMatch(/would send/);
    expect(out).toMatch(/\bOK: orquestador/);
  });

  it('a .user-stop on the target does not silence the fleet-wide login warning', () => {
    writeFileSync(userStopFile, 'stopped via siriusos stop');
    fakeAuthStatus(authJson(true, iso(NOW + 2 * D)));
    const out = run(NOW, ON);
    expect(out).toMatch(/LOGIN-ALARM: Claude CLI login is expiring/);
    expect(out).toMatch(/SKIP:.*user-stop/);
  });

  it('a missing heartbeat file does not silence it either', () => {
    rmSync(hbFile);
    fakeAuthStatus(authJson(false, null), 1);
    const out = run(NOW, ON);
    expect(out).toMatch(/LOGIN-ALARM: Claude CLI login is expired/);
    expect(out).toMatch(/SKIP: heartbeat file missing/);
  });

  it('expired login + wedged target: ONE alert (the login one), not a second wedge message', () => {
    writeHb('[watchdog] orquestador alive — idle session');
    writeFileSync(sessionSeenFile, String(HB_EPOCH - 10 * H));
    writeFileSync(stdoutFile, 'Login reached its time limit · Please run /login\n');
    fakeAuthStatus(authJson(false, null), 1);
    const out = run(NOW, ON);
    expect(out.match(/DRY-RUN: text:/g)).toHaveLength(1);
    expect(out).toMatch(/SKIP: orquestador session is .* already alerted by the login check/);
  });
});

