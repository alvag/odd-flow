import { execFileSync } from 'node:child_process'
import childProcess from 'node:child_process'
import { createHash } from 'node:crypto'
import { EventEmitter, once } from 'node:events'
import { PassThrough, Writable } from 'node:stream'
import { chownSync } from 'node:fs'
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import fs, { utimesSync } from 'node:fs'
import { syncBuiltinESMExports } from 'node:module'
import { tmpdir } from 'node:os'
import { join, relative } from 'node:path'
import { test, type TestContext as NodeTestContext } from 'node:test'
import type { PluginHooks } from 'orca/host'
import { assert, hostError, mockHost, mountWorker } from 'orca/testing'
import { evaluateWindowsDaclSddl, promptWithWorkerMarker, windowsTokenDirectoryChecker } from './prompt-hook'
import * as main from './worker'

type PromptEvent = PluginHooks['agent.prompt.before']['event']
type WindowsAclFixture = {
  userSid: string
  cases: Array<{ name: string; sddl: string; accept: boolean; unsupportedAceType?: string }>
}
const TOKEN = '0123456789abcdef'.repeat(2)
const NOW = 1_800_000_000_000
const LIFETIME = 15 * 60 * 1000
const WINDOWS_ACL_FIXTURE: WindowsAclFixture = JSON.parse(
  readFileSync(new URL('./fixtures/windows-token-acl.json', import.meta.url), 'utf8')
)

function windowsSystemExe(name: string): string {
  const systemRoot = process.env.SystemRoot
  if (!systemRoot) throw new Error('SystemRoot is required on Windows')
  return join(systemRoot, 'System32', name)
}

function currentWindowsSid(): string {
  const stdout = execFileSync(windowsSystemExe('whoami.exe'), ['/user', '/fo', 'csv', '/nh'], {
    encoding: 'utf8', windowsHide: true, timeout: 5000
  })
  const match = /^"[^"]*","(S-1-[0-9-]+)"$/i.exec(stdout.trim())
  if (!match) throw new Error(`Unexpected whoami output: ${stdout}`)
  return match[1]
}

function resetPrivateWindowsAcl(dir: string): void {
  const userSid = currentWindowsSid()
  execFileSync(
    windowsSystemExe('icacls.exe'),
    [dir, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', `*${userSid}:(OI)(CI)F`],
    { encoding: 'utf8', windowsHide: true, timeout: 5000 }
  )
}

function grantWindowsEveryoneRead(dir: string): void {
  execFileSync(windowsSystemExe('icacls.exe'), [dir, '/grant', '*S-1-1-0:R'], {
    encoding: 'utf8', windowsHide: true, timeout: 5000
  })
}

function promptEvent(prompt: string, inputKind: PromptEvent['inputKind'] = 'orchestration'): PromptEvent {
  return { agent: null, terminalId: 't1', inputKind, prompt }
}

async function prewarmWindowsCheck(stateDir: string) {
  // Keep PowerShell startup outside the prompt deadline, using the private fixture directory.
  const verdict = await windowsTokenDirectoryChecker.check(stateDir, performance.now() + 10_000)
  assert.deepEqual(verdict, { ok: true })
}

function fixture(t: NodeTestContext) {
  const stateDir = mkdtempSync(join(tmpdir(), 'odd-flow-prompt-test-'))
  t.after(() => rmSync(stateDir, { recursive: true, force: true }))
  if (process.platform === 'win32') resetPrivateWindowsAcl(stateDir)
  const dir = join(stateDir, 'worker-tokens')
  const logs: string[] = []
  let started = false
  t.after(async () => { if (started) await windowsTokenDirectoryChecker.stop() })
  const issue = async (prompt: string, configuredStateDir = stateDir) => {
    if (process.platform === 'win32' && !started) {
      windowsTokenDirectoryChecker.start()
      started = true
      await prewarmWindowsCheck(stateDir)
    }
    return await promptWithWorkerMarker(promptEvent(prompt), {
      stateDir: configuredStateDir, now: () => NOW,
      randomBytes: (size: number) => Buffer.from(TOKEN.slice(0, size * 2), 'hex'),
      log: (message: string) => { logs.push(message) }
    })
  }
  return { stateDir, dir, issue, logs }
}

function assertIssuanceFailure(logs: string[], dir: string, reason: string) {
  assert.equal(logs.length, 1)
  assert.ok(logs[0].includes('role=write'), 'log should name the write role')
  assert.ok(logs[0].includes(JSON.stringify(dir)), 'log should name the token directory')
  assert.ok(logs[0].includes(reason), 'log should include the rejection reason')
  assert.ok(!logs[0].includes(TOKEN), 'log must not contain the token')
}

function recordName(token: string) {
  return createHash('sha256').update(token, 'ascii').digest('hex')
}

async function firePrompt(stateDir: string, prompt: string, inputKind?: PromptEvent['inputKind']) {
  const event = promptEvent(prompt, inputKind)
  const host = mockHost({
    results: { 'workspace.readContext': () => { throw hostError('unavailable', 'No workspace for this test.') } }
  })
  const previous = process.env.ODD_FLOW_STATE_DIR
  process.env.ODD_FLOW_STATE_DIR = stateDir
  try {
    const worker = await mountWorker(main, { host })
    try {
      if (process.platform === 'win32') await prewarmWindowsCheck(stateDir)
      return { event, decision: await worker.hooks.fire('agent.prompt.before', event), logs: [...worker.logs] }
    } finally {
      await worker.deactivate()
    }
  } finally {
    if (previous === undefined) delete process.env.ODD_FLOW_STATE_DIR
    else process.env.ODD_FLOW_STATE_DIR = previous
  }
}

test('appends the lowercase first matching role and token after writing its private record', async (t) => {
  const { stateDir, dir } = fixture(t)
  const original = 'Orca dispatch\r\n# Role: explore extra\r\n# rOlE: WrItE \t\r\n# Role: verify\r\nTask body\r\n'
  const before = Date.now()
  const { event, decision, logs } = await firePrompt(stateDir, original)
  if (decision.kind !== 'continue') throw new Error(`Expected continue, got ${decision.kind}`)
  const token = /\nodd-flow-worker: write ([0-9a-f]{32})\n$/.exec(decision.event.prompt)?.[1]
  if (token === undefined) throw new Error('Expected a 32-digit lowercase hexadecimal token')
  assert.deepEqual(decision, {
    kind: 'continue', event: { ...event, prompt: original + `\n\nodd-flow-worker: write ${token}\n` }
  })
  const name = recordName(token)
  assert.deepEqual(readdirSync(dir), [name])
  const path = join(dir, name)
  if (process.platform !== 'win32') {
    assert.equal(statSync(dir).mode & 0o777, 0o700)
    assert.equal(statSync(path).mode & 0o777, 0o600)
  }
  const record = JSON.parse(readFileSync(path, 'utf8'))
  assert.deepEqual(record, { role: 'write', issuedAt: record.issuedAt })
  assert.equal(Number.isInteger(record.issuedAt) && record.issuedAt >= before && record.issuedAt <= Date.now(), true)
  assert.deepEqual(logs, [])
})

test('logs once, passes unchanged and creates no record when the record write fails', async (t) => {
  const { dir, issue, logs } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  mkdirSync(join(dir, recordName(TOKEN)))
  assert.equal(await issue('# Role: write\nTask body'), undefined)
  assert.equal(statSync(join(dir, recordName(TOKEN))).isDirectory(), true)
  assert.deepEqual(readdirSync(dir), [recordName(TOKEN)])
  assertIssuanceFailure(logs, dir, 'could not save token record')
})

test('logs once through Orca and leaves the prompt unchanged for a non-private token directory', async (t) => {
  const { stateDir, dir } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  const windows = process.platform === 'win32'
  if (windows) grantWindowsEveryoneRead(dir)
  else chmodSync(dir, 0o755)
  const { event, decision, logs } = await firePrompt(stateDir, '# Role: write\nTask body')
  assert.deepEqual(decision, { kind: 'continue', event })
  assert.deepEqual(readdirSync(dir), [])
  assertIssuanceFailure(logs, dir, windows ? 'DACL grants access to WD' : 'must have mode 0700')
})

for (const [permission, mode] of [['setgid', 0o2700], ['sticky', 0o1700]] as const) {
  test(`rejects and logs a ${permission} token directory`, {
    skip: process.platform === 'win32' && 'Windows has no setgid or sticky bits'
  }, async (t) => {
    const { dir, issue, logs } = fixture(t)
    mkdirSync(dir, { mode: 0o700 })
    if (process.getuid && process.getgid) {
      try { chownSync(dir, process.getuid(), process.getgid()) } catch {}
    }
    chmodSync(dir, mode)
    if ((statSync(dir).mode & 0o7777) !== mode) {
      t.skip(`The filesystem did not retain the ${permission} bit on the token directory.`)
      return
    }
    assert.equal(await issue('# Role: write\nTask body'), undefined)
    assert.deepEqual(readdirSync(dir), [])
    assertIssuanceFailure(logs, dir, 'must have mode 0700')
  })
}

test('rejects and logs a relative state directory without creating a token directory', async (t) => {
  const { stateDir, dir, issue, logs } = fixture(t)
  const relativeStateDir = relative(process.cwd(), stateDir)
  assert.equal(await issue('# Role: write\nTask body', relativeStateDir), undefined)
  assert.equal(existsSync(dir), false)
  assertIssuanceFailure(logs, join(relativeStateDir, 'worker-tokens'), 'state directory must be absolute')
})

test('rejects and logs a token directory symlink without writing into its target', async (t) => {
  const { stateDir, dir, issue, logs } = fixture(t)
  const target = join(stateDir, 'target')
  mkdirSync(target, { mode: 0o700 })
  symlinkSync(target, dir, process.platform === 'win32' ? 'junction' : 'dir')
  assert.equal(await issue('# Role: write\nTask body'), undefined)
  assert.deepEqual(readdirSync(target), [])
  assertIssuanceFailure(logs, dir, 'must be a real directory')
})

test('rejects and logs a token directory owned by a different user', async (t) => {
  const getuid = process.getuid
  if (!getuid) {
    t.skip('Windows does not expose a POSIX user ID')
    return
  }
  const { dir, issue, logs } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  process.getuid = () => statSync(dir).uid + 1
  try {
    assert.equal(await issue('# Role: write\nTask body'), undefined)
    assert.deepEqual(readdirSync(dir), [])
    assertIssuanceFailure(logs, dir, 'must be owned by the running user')
  } finally {
    process.getuid = getuid
  }
})

test('passes an orchestration prompt with no matching role line unchanged', async (t) => {
  const { stateDir, dir } = fixture(t)
  const { event, decision } = await firePrompt(stateDir, ' # Role: write\n# Role: deploy\nTask says # Role: explore')
  assert.deepEqual(decision, { kind: 'continue', event })
  assert.equal(existsSync(dir), false)
})

test('passes a non-orchestration prompt unchanged even with a matching role line', async (t) => {
  const { stateDir, dir } = fixture(t)
  const { event, decision } = await firePrompt(stateDir, '# Role: write\nTask body', 'driving')
  assert.deepEqual(decision, { kind: 'continue', event })
  assert.equal(existsSync(dir), false)
})

test('passes an orchestration prompt unchanged when its last non-empty line is already a tokened marker', async (t) => {
  const { stateDir, dir } = fixture(t)
  const { event, decision } = await firePrompt(stateDir, `# Role: write\nTask body\n  ODD-FLOW-WORKER: ReViEw ${TOKEN} \n \t\n`)
  assert.deepEqual(decision, { kind: 'continue', event })
  assert.equal(existsSync(dir), false)
})

const ORCA_PREAMBLE = 'You are working inside Orca, a multi-agent IDE. You are a dispatched worker.'
const FENCED_ROLE = '```\n# Role: write\n```\nMore text'

test('issues no token and creates no directory when the task starts with the main line', async (t) => {
  const { dir, issue } = fixture(t)
  const body = `# odd-flow: main\nQuote:\n${FENCED_ROLE}`
  const variants = [
    `${ORCA_PREAMBLE}\n\n=== TASK ===\n${body}`,
    `${ORCA_PREAMBLE}\r\n\r\n=== TASK ===\r\n${body.replace(/\n/g, '\r\n')}`,
    `${ORCA_PREAMBLE}\n  === TASK ===  \n\n \t\n  # odd-flow: main \t\nQuote:\n${FENCED_ROLE}`
  ]
  for (const prompt of variants) assert.equal(await issue(prompt), undefined, JSON.stringify(prompt))
  assert.equal(existsSync(dir), false)
})

test('still appends a token when the main line is not the first task line or the header is not exact', async (t) => {
  const prompts = [
    `${ORCA_PREAMBLE}\n=== TASK ===\n# Role: write\n# odd-flow: main\nBody`,
    `${ORCA_PREAMBLE}\n=== TASK ===\nIntro\n# odd-flow: main\n# Role: write`,
    `# odd-flow: main\n${ORCA_PREAMBLE}\n=== TASK ===\n# Role: write`,
    `${ORCA_PREAMBLE}\n=== TASK ===\n# Role: write\n=== TASK ===\n# odd-flow: main`,
    `${ORCA_PREAMBLE}\n=== TASK ===\n# ODD-FLOW: MAIN\n# Role: write`,
    `${ORCA_PREAMBLE}\n=== TASK ===\n\ufeff# odd-flow: main\n# Role: write`,
    `${ORCA_PREAMBLE}\n\ufeff=== TASK ===\n# odd-flow: main\n# Role: write`,
    `${ORCA_PREAMBLE}\n=== TASK ===\u00a0\ufeff\n# odd-flow: main\n# Role: write`,
    '# odd-flow: main\nBody\n# Role: write',
    `Updated Orca dispatch\n# Role: write\n=== TASK ===\n# odd-flow: main\ufeff`,
    `# Role: write\n=== TASK ===\n# odd-flow: main\nBody`,
    `Updated Orca dispatch\n=== TASK ===\rIntro\n=== TASK ===\n# odd-flow: main\n# Role: write`,
    `Updated Orca dispatch\n=== TASK ===\x1c\nIntro\n=== TASK ===\n# odd-flow: main\n# Role: write`,
    `Updated Orca dispatch\n=== TASK ===\x85\nIntro\n=== TASK ===\n# odd-flow: main\n# Role: write`,
    `Updated Orca dispatch\n=== TASK ===\u2028\nIntro\n=== TASK ===\n# odd-flow: main\n# Role: write`
  ]
  for (const prompt of prompts) {
    const { issue } = fixture(t)
    assert.equal(await issue(prompt), prompt + `\n\nodd-flow-worker: write ${TOKEN}\n`, JSON.stringify(prompt))
  }
})

test('passes unknown roles and malformed role lines unchanged', async (t) => {
  const { stateDir } = fixture(t)
  for (const prompt of ['x\n# Role: write now', 'x\n# Role: coordinator', 'x\n# Role:write']) {
    const { event, decision } = await firePrompt(stateDir, prompt)
    assert.deepEqual(decision, { kind: 'continue', event }, prompt)
  }
})

test('still appends when a tokened marker is not on the last non-empty line', async (t) => {
  const original = `# Role: write\nodd-flow-worker: write ${'a'.repeat(32)}\nTask body`
  const { issue } = fixture(t)
  assert.equal(await issue(original), original + `\n\nodd-flow-worker: write ${TOKEN}\n`)
})

test('appends a tokened marker even when a bare marker is already last', async (t) => {
  const original = '# Role: write\nTask body\nodd-flow-worker: write'
  const { issue } = fixture(t)
  assert.equal(await issue(original), original + `\n\nodd-flow-worker: write ${TOKEN}\n`)
})

test('prunes older numeric timestamps on issuance but keeps cutoff and malformed records', async (t) => {
  const { dir, issue } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  const expired = recordName('a'.repeat(32))
  const cutoff = recordName('b'.repeat(32))
  const malformed = recordName('c'.repeat(32))
  for (const [name, issuedAt] of [
    [expired, NOW - LIFETIME - 1],
    [cutoff, NOW - LIFETIME],
    [malformed, String(NOW - LIFETIME - 1)]
  ] as const) {
    writeFileSync(join(dir, name), JSON.stringify({ role: 'write', issuedAt }), { mode: 0o600 })
  }
  await issue('# Role: write\nTask body')
  assert.deepEqual(readdirSync(dir).sort(), [cutoff, malformed, recordName(TOKEN)].sort())
})

test('uses unique names for shared Windows SDDL DACL fixtures', () => {
  const seen = new Set<string>()
  for (const item of WINDOWS_ACL_FIXTURE.cases) {
    assert.equal(seen.has(item.name), false, `duplicate fixture name: ${item.name}`)
    seen.add(item.name)
  }
})

for (const item of WINDOWS_ACL_FIXTURE.cases) {
  test(`evaluates Windows SDDL DACL fixture: ${item.name}`, () => {
    const verdict = evaluateWindowsDaclSddl(item.sddl, WINDOWS_ACL_FIXTURE.userSid)
    assert.equal(verdict.ok, item.accept, `${item.name}: expected accept=${item.accept}, got ${JSON.stringify(verdict)}`)
    if (!verdict.ok && item.unsupportedAceType) {
      assert.equal(verdict.reason, `worker-tokens DACL contains unsupported ACE type ${item.unsupportedAceType}`)
    }
  })
}

test('rejects a flagged null Windows DACL', () => {
  const nullDacl = evaluateWindowsDaclSddl('D:PAINO_ACCESS_CONTROL', WINDOWS_ACL_FIXTURE.userSid)
  assert.equal(nullDacl.ok, false)
  if (!nullDacl.ok) assert.match(nullDacl.reason, /null DACL/i)
})

test('rejects non-ASCII Windows DACL allow trustees', () => {
  const verdict = evaluateWindowsDaclSddl('D:(A;;FA;;;\u017fy)', WINDOWS_ACL_FIXTURE.userSid)
  assert.equal(verdict.ok, false)
})

test('prunes stale ACL scratch directories but preserves fresh ones', async (t) => {
  const { dir, issue } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  const stale = join(dir, 'odd-flow-acl-stale')
  const fresh = join(dir, 'odd-flow-acl-fresh')
  mkdirSync(stale)
  mkdirSync(fresh)
  writeFileSync(join(stale, 'dacl.txt'), 'leftover output')
  const cutoff = NOW - LIFETIME
  utimesSync(stale, new Date(cutoff - 60_000), new Date(cutoff - 60_000))
  utimesSync(fresh, new Date(cutoff + 60_000), new Date(cutoff + 60_000))
  assert.match(await issue('# Role: write') ?? '', /odd-flow-worker: write/)
  assert.equal(existsSync(stale), false)
  assert.equal(existsSync(fresh), true)
})

const privateDacl = 'D:(A;;FA;;;SY)(A;;FA;;;BA)'
const ownershipHint = 'Fix ownership of worker-tokens; see orca-plugin/README.md.'
const permissionsHint = 'Fix the permissions of worker-tokens; see orca-plugin/README.md.'
const sidOutputHint = 'Report the PowerShell check failure.'
for (const [name, readSnapshot, reason, hint] of [
  ['matching PowerShell SID and private DACL', () => `s-1-5-21-42\r\nD:(A;;FA;;;S-1-5-21-42)\r\nS-1-5-21-42\r\n`, undefined],
  ['different SID', (sid: string) => `S-1-5-18\n${privateDacl}\n${sid}\n`, 'not owned by the current user', ownershipHint],
  ['non-zero exit', () => { throw Object.assign(new Error(), { status: 1 }) }, 'PowerShell owner, DACL and current user SID check exited with status 1', permissionsHint],
  ['stderr output', () => { throw Object.assign(new Error(), { status: 1, stderr: 'private stderr' }) }, 'could not run', permissionsHint],
  ['timeout', () => { throw Object.assign(new Error(), { code: 'ETIMEDOUT' }) }, 'PowerShell owner, DACL and current user SID check timed out', permissionsHint],
  ['could not run', () => { throw Object.assign(new Error('private path'), { code: 'ENOENT' }) }, 'could not run', permissionsHint],
  ['empty output', () => '', 'returned no owner SID', ownershipHint],
  ['missing DACL line', (sid: string) => `${sid}\n`, 'returned no DACL line', permissionsHint],
  ['extra blank line', (sid: string) => `${sid}\r\n${privateDacl}\r\n${sid}\r\n\r\n`, 'PowerShell owner, DACL and current user SID check returned extra lines', permissionsHint],
  ['malformed owner', (sid: string) => `private output\n${privateDacl}\n${sid}`, 'returned a malformed owner SID', ownershipHint],
  ['empty DACL line', (sid: string) => `${sid}\r\n\r\n${sid}\r\n`, 'has a null DACL', permissionsHint],
  ['disallowed ACE', (sid: string) => `${sid}\nD:(A;;FA;;;WD)\n${sid}`, 'DACL grants access to WD', permissionsHint],
  ['missing current user SID line', (sid: string) => `${sid}\n${privateDacl}\n`, 'returned bad output: missing current user SID', sidOutputHint],
  ['empty current user SID line', (sid: string) => `${sid}\n${privateDacl}\n\n`, 'returned bad output: missing current user SID', sidOutputHint],
  ['malformed current user SID', (sid: string) => `${sid}\n${privateDacl}\nS-1-5-x`, 'returned bad output: invalid current user SID', sidOutputHint],
  ['non-ASCII current user SID', (sid: string) => `${sid}\n${privateDacl}\n\u017f${sid.slice(1)}`, 'returned bad output: invalid current user SID', sidOutputHint]
] as const) {
  test(`checks Windows token directory owner and DACL: ${name}`, async (t) => {
    const { children, dir, worker, fire } = await fakePromptWorker(t)
    const sid = WINDOWS_ACL_FIXTURE.userSid
    const result = fire()
    const request = await children[0].request()
    const child = children[0]
    const nonce = request.split(' ')[0]
    try {
      const snapshot = readSnapshot(sid)
      child.reply(request, snapshot && !snapshot.endsWith('\n') ? snapshot + '\n' : snapshot)
    } catch (error) {
      const { code, status, stderr } = error as NodeJS.ErrnoException & { status?: number; stderr?: string }
      if (stderr) child.stderr.write(stderr)
      if (typeof status === 'number') child.exit(status)
      else if (code !== 'ETIMEDOUT') child.emit('error', error)
    }

    const decision = await result
    const logs = [...worker.logs]
    if (reason === undefined) {
      assertMarker(decision)
      assert.equal(readdirSync(dir).length, 1)
      assert.deepEqual(logs, [])
    } else {
      assert.deepEqual(decision, { kind: 'continue', event: promptEvent(writePrompt) })
      assert.deepEqual(readdirSync(dir), [])
      assertIssuanceFailure(logs, dir, reason)
      assert.ok(logs[0].includes(hint), logs[0])
      for (const injected of ['private stderr', 'private path', 'private output', 'D:(A;;FA;;;']) {
        assert.ok(!logs[0].includes(injected), logs[0])
      }
      assert.ok(!logs[0].includes(sid), 'log must not contain the user SID')
      assert.ok(!logs[0].includes('S-1-5-x'), 'log must not contain the fake SID')
      assert.ok(!logs[0].includes(`\u017f${sid.slice(1)}`), 'log must not contain the non-ASCII SID variant')
    }
    assert.match(nonce, /^[0-9a-f]{32}$/)
  })
}

test('issues a token and writes its record in a fresh private temp state dir on Windows', {
  skip: process.platform !== 'win32' && 'Windows ACL check only runs on win32'
}, async (t) => {
  const { dir, issue, logs } = fixture(t)
  const original = '# Role: write\nTask body'
  assert.equal(await issue(original), original + `\n\nodd-flow-worker: write ${TOKEN}\n`)
  assert.deepEqual(readdirSync(dir), [recordName(TOKEN)])
  assert.deepEqual(JSON.parse(readFileSync(join(dir, recordName(TOKEN)), 'utf8')), { role: 'write', issuedAt: NOW })
  assert.deepEqual(logs, [])
})

test('issues a Windows token without creating an ACL scratch directory', {
  skip: process.platform !== 'win32' && 'Windows ACL check only runs on win32'
}, async (t) => {
  const { dir, issue } = fixture(t)
  const tempScratch = () => readdirSync(tmpdir(), { withFileTypes: true })
    .filter(entry => entry.isDirectory() && entry.name.startsWith('odd-flow-acl-'))
    .map(entry => entry.name).sort()
  const before = tempScratch()
  const mock = t.mock.method(fs, 'mkdtempSync')
  syncBuiltinESMExports()
  t.after(() => { mock.mock.restore(); syncBuiltinESMExports() })

  assert.match(await issue('# Role: write') ?? '', /odd-flow-worker: write/)
  assert.equal(mock.mock.callCount(), 0)
  assert.deepEqual(readdirSync(dir), [recordName(TOKEN)])
  assert.deepEqual(tempScratch(), before)
})

test('rejects and logs a Windows token dir with an extra grant to Everyone', {
  skip: process.platform !== 'win32' && 'Windows ACL check only runs on win32'
}, async (t) => {
  const { dir, issue, logs } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  grantWindowsEveryoneRead(dir)
  assert.equal(await issue('# Role: write\nTask body'), undefined)
  assert.deepEqual(readdirSync(dir), [])
  assertIssuanceFailure(logs, dir, 'WD')
})

test('rejects an unexpected literal SID in an allow ACE without logging it', () => {
  const verdict = evaluateWindowsDaclSddl('D:(A;;FR;;;S-1-5-21-1-2-3-1234)', WINDOWS_ACL_FIXTURE.userSid)
  assert.equal(verdict.ok, false)
  if (verdict.ok) assert.fail('Expected rejection')
  assert.ok(!/S-1-\d/i.test(verdict.reason), 'Rejection must not expose a literal SID')
})

test('rejects a literal SID in the ACE type position without logging it', () => {
  const verdict = evaluateWindowsDaclSddl('D:(S-1-5-21-1-2-3-1234;;FA;;;SY)', WINDOWS_ACL_FIXTURE.userSid)
  assert.deepEqual(verdict, { ok: false, reason: 'worker-tokens DACL contains unsupported ACE type (invalid)' })
})

const checkedSid = WINDOWS_ACL_FIXTURE.userSid
const privateSnapshot = `${checkedSid}\r\nD:(A;;FA;;;SY)\r\n${checkedSid}\r\n`
const writePrompt = '# Role: write\nTask body'

class FakePowerShell extends EventEmitter {
  pid = 1
  requests: string[] = []
  stdout = new PassThrough()
  stderr = new PassThrough()
  stdin = new Writable({
    write: (chunk, _encoding, done) => {
      this.requests.push(chunk.toString())
      this.emit('request')
      done()
    }
  })
  killed = false
  exited = false

  kill() {
    this.killed = true
    return true
  }

  exit(status: number | null) {
    this.exited = true
    this.emit('exit', status, status === null ? 'SIGTERM' : null)
    this.emit('close', status, status === null ? 'SIGTERM' : null)
  }

  async request(index = 0) {
    while (this.requests.length <= index) await once(this, 'request')
    return this.requests[index]
  }

  reply(request: string, snapshot = privateSnapshot) {
    const nonce = request.split(' ')[0]
    this.stdout.write(`START ${nonce}\r\n${snapshot}END ${nonce}\r\n`)
  }
}

async function fakePromptWorker(t: NodeTestContext, platform: NodeJS.Platform = 'win32', exitOnRequest = false) {
  const { stateDir, dir } = fixture(t)
  const priorPlatform = Object.getOwnPropertyDescriptor(process, 'platform')!
  const priorRoot = process.env.SystemRoot
  const priorState = process.env.ODD_FLOW_STATE_DIR
  const children: FakePowerShell[] = []
  const spawns = t.mock.method(childProcess, 'spawn', () => {
    assert.ok(children.every(child => child.exited), 'a second PowerShell was started before the first exited')
    const child = new FakePowerShell()
    children.push(child)
    if (exitOnRequest) child.once('request', () => setImmediate(() => child.exit(1)))
    return child
  })
  const cold = t.mock.method(childProcess, 'execFileSync', () => { throw new Error('Unexpected cold PowerShell') })
  syncBuiltinESMExports()
  Object.defineProperty(process, 'platform', { ...priorPlatform, value: platform })
  process.env.SystemRoot ||= stateDir
  process.env.ODD_FLOW_STATE_DIR = stateDir
  const worker = await mountWorker(main)
  t.after(async () => {
    const stopping = worker.deactivate()
    for (const child of children) if (!child.exited) child.exit(null)
    await stopping
    spawns.mock.restore()
    cold.mock.restore()
    syncBuiltinESMExports()
    Object.defineProperty(process, 'platform', priorPlatform)
    if (priorRoot === undefined) delete process.env.SystemRoot
    else process.env.SystemRoot = priorRoot
    if (priorState === undefined) delete process.env.ODD_FLOW_STATE_DIR
    else process.env.ODD_FLOW_STATE_DIR = priorState
  })
  const event = promptEvent(writePrompt)
  return { children, dir, event, worker, fire: () => worker.hooks.fire('agent.prompt.before', event) }
}

function assertMarker(decision: Awaited<ReturnType<Awaited<ReturnType<typeof fakePromptWorker>>['fire']>>) {
  assert.equal(decision.kind, 'continue')
  if (decision.kind !== 'continue') assert.fail('Expected continue')
  assert.equal(typeof decision.event.prompt, 'string')
  assert.match(decision.event.prompt, /\nodd-flow-worker: write [0-9a-f]{32}\n$/)
}

async function readyFakePowerShell(child: FakePowerShell, dir: string) {
  const check = windowsTokenDirectoryChecker.check(dir, performance.now() + 1500)
  child.reply(await child.request())
  assert.deepEqual(await check, { ok: true })
}

test('warm PowerShell discards a late reply after the request times out', { timeout: 4000 }, async (t) => {
  const { children, dir, event, worker, fire } = await fakePromptWorker(t)
  assert.equal(children.length, 1, 'activation must prewarm PowerShell')
  await readyFakePowerShell(children[0], dir)
  const first = fire()
  const request = await children[0].request(1)
  assert.deepEqual(await first, { kind: 'continue', event })
  assertIssuanceFailure([...worker.logs], dir, 'timed out')
  assert.deepEqual(readdirSync(dir), [])
  assert.equal(children[0].killed, true)

  const second = fire()
  children[0].reply(request)
  assert.equal(children.length, 1)
  children[0].exit(null)
  assert.equal(children.length, 2)
  const nextRequest = await children[1].request()
  assert.notEqual(nextRequest.split(' ')[0], request.split(' ')[0])
  assert.deepEqual(readdirSync(dir), [])
  children[1].reply(nextRequest)
  assertMarker(await second)
})

for (const [label, respond, reason] of [
  ['wrong nonce', (child, nonce) => child.stdout.write(`START wrong\n${privateSnapshot}END ${nonce}\n`), 'could not run'],
  ['missing end', (child, nonce) => child.stdout.write(`START ${nonce}\n${privateSnapshot}`), 'timed out'],
  ['extra inside', (child, nonce) => child.stdout.write(`START ${nonce}\n${privateSnapshot}extra\nEND ${nonce}\n`), 'returned extra lines'],
  ['extra before', (child, nonce) => child.stdout.write(`extra\nSTART ${nonce}\n${privateSnapshot}END ${nonce}\n`), 'could not run'],
  ['extra after', (child, nonce) => child.stdout.write(`START ${nonce}\n${privateSnapshot}END ${nonce}\nextra\n`), 'could not run'],
  ['more than five lines and no end', (child, nonce) => child.stdout.write(`START ${nonce}\n${privateSnapshot}extra\nextra\n`), 'returned extra lines']
] as Array<[string, (child: FakePowerShell, nonce: string) => unknown, string]>) {
  test(`warm PowerShell rejects a frame with ${label} and respawns`, { timeout: 3000 }, async (t) => {
    const { children, dir, event, worker, fire } = await fakePromptWorker(t)
    assert.equal(children.length, 1)
    await readyFakePowerShell(children[0], dir)
    const result = fire()
    const [nonce] = (await children[0].request(1)).split(' ')
    respond(children[0], nonce)
    assert.deepEqual(await result, { kind: 'continue', event })
    assertIssuanceFailure([...worker.logs], dir, reason)
    assert.deepEqual(readdirSync(dir), [])
    assert.equal(children[0].killed, true)
    children[0].exit(null)
    assert.equal(children.length, 2)
  })
}

test('warm PowerShell accepts a reply frame split across stdout chunks', { timeout: 3000 }, async (t) => {
  const { children, dir } = await fakePromptWorker(t)
  const result = windowsTokenDirectoryChecker.check(dir, performance.now() + 10_000)
  const [nonce] = (await children[0].request()).split(' ')
  const chunks = [
    'STA',
    `RT ${nonce}\r\n${checkedSid}\r\nD:(A;;FA;`,
    `;;SY)\r\n${checkedSid.slice(0, 10)}`,
    `${checkedSid.slice(10)}\r\nEN`,
    `D ${nonce}\r\n`
  ]
  const received: string[] = []
  children[0].stdout.on('data', chunk => received.push(String(chunk)))
  for (const chunk of chunks) {
    children[0].stdout.write(chunk)
    await new Promise(resolve => setImmediate(resolve))
  }
  assert.deepEqual(received, chunks)
  assert.deepEqual(await result, { ok: true })
  assert.equal(children[0].killed, false)
})

test('stopping the checker fails the in-flight prompt closed without a marker', { timeout: 3000 }, async (t) => {
  const { children, dir, event, worker, fire } = await fakePromptWorker(t)
  const result = fire()
  await children[0].request()
  const stopping = windowsTokenDirectoryChecker.stop()
  assert.deepEqual(await result, { kind: 'continue', event })
  assertIssuanceFailure([...worker.logs], dir, 'could not run')
  assert.deepEqual(readdirSync(dir), [])
  assert.equal(children[0].killed, true)
  children[0].exit(null)
  await stopping
  assert.equal(children.length, 1)
})

test('checks fail closed before start and after stop', { timeout: 3000 }, async (t) => {
  // A non-Windows activation leaves the checker unstarted.
  const { children, dir } = await fakePromptWorker(t, 'linux')
  const check = () => windowsTokenDirectoryChecker.check(dir, performance.now() + 1500)
  const closed = {
    ok: false,
    reason: 'worker-tokens PowerShell owner, DACL and current user SID check could not run. Fix the permissions of worker-tokens; see orca-plugin/README.md.'
  }
  assert.deepEqual(await check(), closed)
  assert.equal(children.length, 0)

  windowsTokenDirectoryChecker.start()
  const stopping = windowsTokenDirectoryChecker.stop()
  children[0].exit(null)
  await stopping
  assert.deepEqual(await check(), closed)
  assert.equal(children.length, 1)
})

test('warm PowerShell sends hostile path text only as base64-encoded data', { timeout: 3000 }, async (t) => {
  const { children, dir } = await fakePromptWorker(t)
  assert.equal(children.length, 1)
  const hostile = dir + `-'"${'$'}${String.fromCharCode(96)};ñ`
  const result = windowsTokenDirectoryChecker.check(hostile, performance.now() + 1500)
  const request = await children[0].request()
  const match = /^([0-9a-f]{32}) ([A-Za-z0-9+/]+={0,2})\n$/.exec(request)
  assert.ok(match, 'request should be a hex ID followed by a base64 payload')
  assert.ok(!request.includes(hostile), 'request must not contain the raw path')
  assert.equal(Buffer.from(match[2], 'base64').toString('utf8'), hostile)
  children[0].reply(request)
  assert.deepEqual(await result, { ok: true })
})

test('warm PowerShell startup is covered by the hook deadline', { timeout: 3000 }, async (t) => {
  const { children, dir, event, worker, fire } = await fakePromptWorker(t)
  assert.equal(children.length, 1)
  t.mock.method(performance, 'now', () => 0)
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const result = fire()
  await children[0].request()
  t.mock.timers.tick(1499)
  assert.equal(children[0].killed, false)
  t.mock.timers.tick(1)
  assert.equal(children[0].killed, true)
  assert.deepEqual(await result, { kind: 'continue', event })
  assertIssuanceFailure([...worker.logs], dir, 'timed out')
})

test('PowerShell retired during startup is replaced before the next prompt', { timeout: 4000 }, async (t) => {
  const { children, dir, event, worker, fire } = await fakePromptWorker(t)
  const first = fire()
  const original = children[0]
  const request = await original.request()
  assert.deepEqual(await first, { kind: 'continue', event })
  assertIssuanceFailure([...worker.logs], dir, 'timed out')
  assert.deepEqual(readdirSync(dir), [])
  assert.equal(original.killed, true)
  assert.equal(children.length, 1)

  original.exit(null)
  assert.equal(children.length, 2)
  const second = fire()
  const replacement = children[1]
  const nextRequest = await replacement.request()
  assert.notEqual(nextRequest.split(' ')[0], request.split(' ')[0])
  original.reply(request)
  assert.deepEqual(readdirSync(dir), [])
  replacement.reply(nextRequest)
  assertMarker(await second)
})

test('PowerShell startup exits stop respawning until the next prompt', { timeout: 4000 }, async (t) => {
  const { children, dir, event, worker, fire } = await fakePromptWorker(t, 'win32', true)
  assert.equal(children.length, 1)
  t.mock.timers.enable({ apis: ['setTimeout'] })
  children[0].exit(1)
  t.mock.timers.tick(1000)
  assert.equal(children.length, 1)

  assert.deepEqual(await fire(), { kind: 'continue', event })
  assert.equal(children.length, 2)
  assert.deepEqual(readdirSync(dir), [])
  assertIssuanceFailure([...worker.logs], dir, 'exited with status 1')
})

const nextTurn = () => new Promise(resolve => setImmediate(resolve))

test('idle PowerShell output causes at most one extra spawn and the next prompt still works', { timeout: 3000 }, async (t) => {
  const { children, dir, worker, fire } = await fakePromptWorker(t)
  t.mock.method(performance, 'now', () => 0)
  t.mock.timers.enable({ apis: ['setTimeout'] })
  await readyFakePowerShell(children[0], dir)

  children[0].stderr.write('unsolicited')
  await nextTurn()
  assert.equal(children[0].killed, true)
  children[0].exit(null)
  assert.equal(children.length, 2)

  children[1].stdout.write('unsolicited\n')
  await nextTurn()
  assert.equal(children[1].killed, true)
  children[1].exit(null)
  assert.equal(children.length, 2)

  const result = fire()
  await nextTurn()
  assert.equal(children.length, 3)
  children[2].reply(await children[2].request())
  assertMarker(await result)
  assert.deepEqual([...worker.logs], [])
})

test('PowerShell retired for the line count of its first reply is replaced', { timeout: 3000 }, async (t) => {
  const { children, dir } = await fakePromptWorker(t)
  const result = windowsTokenDirectoryChecker.check(dir, performance.now() + 10_000)
  children[0].reply(await children[0].request(), `${privateSnapshot}extra\r\n`)
  assert.equal((await result).ok, false)
  assert.equal(children[0].killed, true)
  children[0].exit(null)
  assert.equal(children.length, 2)
})

test('a queued PowerShell check that times out leaves the in-flight check running', { timeout: 3000 }, async (t) => {
  const { children, dir } = await fakePromptWorker(t)
  t.mock.method(performance, 'now', () => 0)
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const inFlight = windowsTokenDirectoryChecker.check(dir, 10_000)
  const queued = windowsTokenDirectoryChecker.check(dir, 1500)
  const request = await children[0].request()
  t.mock.timers.tick(1500)
  assert.deepEqual(await queued, {
    ok: false,
    reason: 'worker-tokens PowerShell owner, DACL and current user SID check timed out. Fix the permissions of worker-tokens; see orca-plugin/README.md.'
  })
  assert.equal(children[0].killed, false)
  assert.equal(children[0].requests.length, 1)
  children[0].reply(request)
  assert.deepEqual(await inFlight, { ok: true })
  assert.equal(children.length, 1)
})

test('a queued PowerShell check already expired at dequeue fails alone and keeps the child', { timeout: 3000 }, async (t) => {
  const { children, dir } = await fakePromptWorker(t)
  let now = 0
  t.mock.method(performance, 'now', () => now)
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const inFlight = windowsTokenDirectoryChecker.check(dir, 10_000)
  const expired = windowsTokenDirectoryChecker.check(`${dir}-expired`, 1500)
  const next = windowsTokenDirectoryChecker.check(`${dir}-next`, 10_000)
  const request = await children[0].request()
  // Collected rather than awaited: with the timers mocked, an unsettled verdict would never resolve.
  let expiredVerdict: unknown
  void expired.then(verdict => { expiredVerdict = verdict })
  // The deadline passes without a timer tick, so the reply is handled before the expired check's timer.
  now = 1500
  children[0].reply(request)
  assert.deepEqual(await inFlight, { ok: true })
  await nextTurn()
  assert.deepEqual(expiredVerdict, {
    ok: false,
    reason: 'worker-tokens PowerShell owner, DACL and current user SID check timed out. Fix the permissions of worker-tokens; see orca-plugin/README.md.'
  })
  assert.equal(children[0].killed, false)
  assert.equal(children.length, 1)
  assert.equal(children[0].requests.length, 2)
  const nextRequest = children[0].requests[1]
  assert.equal(Buffer.from(nextRequest.split(' ')[1], 'base64').toString('utf8'), `${dir}-next`)
  children[0].reply(nextRequest)
  assert.deepEqual(await next, { ok: true })
})

test('a hung in-flight PowerShell check is retired at its own deadline', { timeout: 3000 }, async (t) => {
  const { children, dir, event, worker, fire } = await fakePromptWorker(t)
  t.mock.method(performance, 'now', () => 0)
  t.mock.timers.enable({ apis: ['setTimeout'] })
  await readyFakePowerShell(children[0], dir)
  const hung = fire()
  await children[0].request(1)
  const queued = windowsTokenDirectoryChecker.check(dir, 10_000)
  t.mock.timers.tick(1499)
  assert.equal(children[0].killed, false)
  t.mock.timers.tick(1)
  assert.equal(children[0].killed, true)
  assert.deepEqual(await hung, { kind: 'continue', event })
  assertIssuanceFailure([...worker.logs], dir, 'timed out')
  assert.deepEqual(readdirSync(dir), [])
  children[0].exit(null)
  assert.equal(children.length, 2)
  children[1].reply(await children[1].request())
  assert.deepEqual(await queued, { ok: true })
})

test('warm PowerShell serializes prompts, respawns on exit and stops on deactivation', { timeout: 3000 }, async (t) => {
  const { children, dir, event, worker, fire } = await fakePromptWorker(t)
  assert.equal(children.length, 1)
  await readyFakePowerShell(children[0], dir)
  const failed = fire()
  await children[0].request(1)
  children[0].exit(1)
  assert.deepEqual(await failed, { kind: 'continue', event })
  assertIssuanceFailure([...worker.logs], dir, 'exited with status 1')
  assert.equal(children.length, 2)

  const first = fire()
  const second = fire()
  const request = await children[1].request()
  assert.equal(children[1].requests.length, 1)
  children[1].reply(request)
  assertMarker(await first)
  children[1].reply(await children[1].request(1))
  assertMarker(await second)
  assert.equal(children.length, 2)
  const stopping = worker.deactivate()
  assert.equal(children[1].killed, true)
  children[1].exit(null)
  await stopping
  assert.equal(children.length, 2)

  const restarted = await mountWorker(main)
  try {
    assert.equal(children.length, 3)
    const result = restarted.hooks.fire('agent.prompt.before', event)
    children[2].reply(await children[2].request())
    assertMarker(await result)
    assert.equal(children.length, 3)
  } finally {
    const stopped = restarted.deactivate()
    const child = children.at(-1)
    if (child && !child.exited) child.exit(null)
    await stopped
  }
})

test('worker activation and prompts on a non-Windows platform do not start PowerShell', async (t) => {
  const { children, fire } = await fakePromptWorker(t, 'linux')
  assert.equal((await fire()).kind, 'continue')
  assert.equal(children.length, 0)
})

test('real warm PowerShell checks a private Windows directory with special characters', {
  skip: process.platform !== 'win32' && 'Windows ACL check only runs on win32'
}, async (t) => {
  const { stateDir } = fixture(t)
  const hostile = join(stateDir, `single' dollar$ backtick${String.fromCharCode(96)} semi; ñ`)
  mkdirSync(hostile)
  const spy = t.mock.method(childProcess, 'spawn')
  syncBuiltinESMExports()
  t.after(() => { spy.mock.restore(); syncBuiltinESMExports() })
  const result = await firePrompt(hostile, writePrompt)
  assertMarker(result.decision)
  assert.deepEqual(result.logs, [])
  assert.equal(readdirSync(join(hostile, 'worker-tokens')).length, 1)
  const powershell = windowsSystemExe(join('WindowsPowerShell', 'v1.0', 'powershell.exe'))
  const calls = spy.mock.calls.filter(call => call.arguments[0] === powershell)
  assert.equal(calls.length, 1)
  const [, args, options] = calls[0].arguments
  assert.ok(args && options, 'PowerShell spawn should receive arguments and options')
  assert.deepEqual(args.slice(0, 3), ['-NoProfile', '-NonInteractive', '-Command'])
  assert.equal(args.length, 4)
  assert.match(args[3], /\[System\.IO\.Directory\]::GetAccessControl\(/)
  assert.match(args[3], /\$acl\.GetOwner\(/)
  assert.match(args[3], /\$acl\.GetSecurityDescriptorSddlForm\(/)
  assert.match(args[3], /\[System\.Security\.Principal\.WindowsIdentity\]::GetCurrent\(\)\.User\.Value/)
  assert.ok(!args[3].includes(hostile), 'PowerShell command must not embed the path')
  assert.equal(options.windowsHide, true)
})
