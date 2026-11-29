import { execFileSync } from 'node:child_process'
import childProcess from 'node:child_process'
import { createHash } from 'node:crypto'
import { chownSync } from 'node:fs'
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import fs, { utimesSync } from 'node:fs'
import { syncBuiltinESMExports } from 'node:module'
import { tmpdir } from 'node:os'
import { join, relative } from 'node:path'
import { test } from 'node:test'
import type { PluginHooks } from 'orca/host'
import { assert, hostError, mockHost, mountWorker } from 'orca/testing'
import { evaluateWindowsDaclSddl, promptWithWorkerMarker } from './prompt-hook'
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

function fixture(t: { after: (cleanup: () => void) => void }) {
  const stateDir = mkdtempSync(join(tmpdir(), 'odd-flow-prompt-test-'))
  t.after(() => rmSync(stateDir, { recursive: true, force: true }))
  if (process.platform === 'win32') resetPrivateWindowsAcl(stateDir)
  const dir = join(stateDir, 'worker-tokens')
  const logs: string[] = []
  const issue = (prompt: string, configuredStateDir = stateDir) => promptWithWorkerMarker(promptEvent(prompt), {
    stateDir: configuredStateDir, now: () => NOW,
    randomBytes: (size: number) => Buffer.from(TOKEN.slice(0, size * 2), 'hex'),
    log: (message: string) => { logs.push(message) }
  })
  return { stateDir, dir, issue, logs }
}

function assertIssuanceFailure(logs: string[], dir: string, reason: string) {
  assert.equal(logs.length, 1)
  assert.ok(logs[0].includes('role=write'))
  assert.ok(logs[0].includes(JSON.stringify(dir)))
  assert.ok(logs[0].includes(reason))
  assert.ok(!logs[0].includes(TOKEN))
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

test('logs once, passes unchanged and creates no record when the record write fails', (t) => {
  const { dir, issue, logs } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  mkdirSync(join(dir, recordName(TOKEN)))
  assert.equal(issue('# Role: write\nTask body'), undefined)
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
  }, (t) => {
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
    assert.equal(issue('# Role: write\nTask body'), undefined)
    assert.deepEqual(readdirSync(dir), [])
    assertIssuanceFailure(logs, dir, 'must have mode 0700')
  })
}

test('rejects and logs a relative state directory without creating a token directory', (t) => {
  const { stateDir, dir, issue, logs } = fixture(t)
  const relativeStateDir = relative(process.cwd(), stateDir)
  assert.equal(issue('# Role: write\nTask body', relativeStateDir), undefined)
  assert.equal(existsSync(dir), false)
  assertIssuanceFailure(logs, join(relativeStateDir, 'worker-tokens'), 'state directory must be absolute')
})

test('rejects and logs a token directory symlink without writing into its target', (t) => {
  const { stateDir, dir, issue, logs } = fixture(t)
  const target = join(stateDir, 'target')
  mkdirSync(target, { mode: 0o700 })
  symlinkSync(target, dir, process.platform === 'win32' ? 'junction' : 'dir')
  assert.equal(issue('# Role: write\nTask body'), undefined)
  assert.deepEqual(readdirSync(target), [])
  assertIssuanceFailure(logs, dir, 'must be a real directory')
})

test('rejects and logs a token directory owned by a different user', (t) => {
  const getuid = process.getuid
  if (!getuid) {
    t.skip('Windows does not expose a POSIX user ID')
    return
  }
  const { dir, issue, logs } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  process.getuid = () => statSync(dir).uid + 1
  try {
    assert.equal(issue('# Role: write\nTask body'), undefined)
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

test('passes unknown roles and malformed role lines unchanged', async (t) => {
  const { stateDir } = fixture(t)
  for (const prompt of ['x\n# Role: write now', 'x\n# Role: coordinator', 'x\n# Role:write']) {
    const { event, decision } = await firePrompt(stateDir, prompt)
    assert.deepEqual(decision, { kind: 'continue', event }, prompt)
  }
})

test('still appends when a tokened marker is not on the last non-empty line', (t) => {
  const original = `# Role: write\nodd-flow-worker: write ${'a'.repeat(32)}\nTask body`
  const { issue } = fixture(t)
  assert.equal(issue(original), original + `\n\nodd-flow-worker: write ${TOKEN}\n`)
})

test('appends a tokened marker even when a bare marker is already last', (t) => {
  const original = '# Role: write\nTask body\nodd-flow-worker: write'
  const { issue } = fixture(t)
  assert.equal(issue(original), original + `\n\nodd-flow-worker: write ${TOKEN}\n`)
})

test('prunes older numeric timestamps on issuance but keeps cutoff and malformed records', (t) => {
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
  issue('# Role: write\nTask body')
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

test('prunes stale ACL scratch directories but preserves fresh ones', (t) => {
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
  assert.match(issue('# Role: write') ?? '', /odd-flow-worker: write/)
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
  ['non-zero exit', () => { throw Object.assign(new Error('private stderr'), { status: 1 }) }, 'PowerShell owner, DACL and current user SID check exited with status 1', permissionsHint],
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
  test(`checks Windows token directory owner and DACL: ${name}`, {
    skip: process.platform !== 'win32' && 'Windows ACL check only runs on win32'
  }, (t) => {
    const { dir, issue, logs } = fixture(t)
    const sid = WINDOWS_ACL_FIXTURE.userSid
    const powerShell = windowsSystemExe(join('WindowsPowerShell', 'v1.0', 'powershell.exe'))
    const mock = t.mock.method(childProcess, 'execFileSync', (file: string, args: string[], options: {
      env?: NodeJS.ProcessEnv; timeout?: number; windowsHide?: boolean
    }) => file === powerShell ? readSnapshot(sid) : `"user","${sid}"\n`)
    syncBuiltinESMExports()
    t.after(() => { mock.mock.restore(); syncBuiltinESMExports() })

    const prompt = issue('# Role: write')
    if (reason === undefined) {
      assert.equal(prompt, `# Role: write\n\nodd-flow-worker: write ${TOKEN}\n`)
      assert.deepEqual(readdirSync(dir), [recordName(TOKEN)])
      assert.deepEqual(logs, [])
    } else {
      assert.equal(prompt, undefined)
      assert.deepEqual(readdirSync(dir), [])
      assertIssuanceFailure(logs, dir, reason)
      assert.ok(logs[0].includes(hint), logs[0])
      assert.ok(!logs[0].includes('private'))
      assert.ok(!logs[0].includes(sid))
      assert.ok(!logs[0].includes('S-1-5-x'))
      assert.ok(!logs[0].includes(`\u017f${sid.slice(1)}`))
    }
    const calls = mock.mock.calls.filter(call => call.arguments[0] === powerShell)
    assert.equal(calls.length, 1)
    if (reason === undefined) assert.equal(mock.mock.callCount(), 1)
    const [, args, options] = calls[0].arguments
    if (!args || !options) throw new Error('Expected PowerShell arguments and execution options')
    assert.deepEqual(args.slice(0, 3), ['-NoProfile', '-NonInteractive', '-Command'])
    assert.equal(args.length, 4)
    assert.equal(args[3].match(/\bGetAccessControl\(/g)?.length, 1)
    assert.match(args[3], /\$acl\.GetOwner\(/)
    assert.match(args[3], /\$acl\.GetSecurityDescriptorSddlForm\(/)
    if (reason === undefined) assert.match(args[3], /\[System\.Security\.Principal\.WindowsIdentity\]::GetCurrent\(\)\.User\.Value/)
    assert.ok(!args[3].includes(dir))
    assert.equal(options.env?.ODD_FLOW_TOKEN_DIR, dir)
    assert.equal(options.timeout, 5000)
    assert.equal(options.windowsHide, true)
  })
}

test('issues a token and writes its record in a fresh private temp state dir on Windows', {
  skip: process.platform !== 'win32' && 'Windows ACL check only runs on win32'
}, (t) => {
  const { dir, issue, logs } = fixture(t)
  const original = '# Role: write\nTask body'
  assert.equal(issue(original), original + `\n\nodd-flow-worker: write ${TOKEN}\n`)
  assert.deepEqual(readdirSync(dir), [recordName(TOKEN)])
  assert.deepEqual(JSON.parse(readFileSync(join(dir, recordName(TOKEN)), 'utf8')), { role: 'write', issuedAt: NOW })
  assert.deepEqual(logs, [])
})

test('issues a Windows token without creating an ACL scratch directory', {
  skip: process.platform !== 'win32' && 'Windows ACL check only runs on win32'
}, (t) => {
  const { dir, issue } = fixture(t)
  const tempScratch = () => readdirSync(tmpdir(), { withFileTypes: true })
    .filter(entry => entry.isDirectory() && entry.name.startsWith('odd-flow-acl-'))
    .map(entry => entry.name).sort()
  const before = tempScratch()
  const mock = t.mock.method(fs, 'mkdtempSync')
  syncBuiltinESMExports()
  t.after(() => { mock.mock.restore(); syncBuiltinESMExports() })

  assert.match(issue('# Role: write') ?? '', /odd-flow-worker: write/)
  assert.equal(mock.mock.callCount(), 0)
  assert.deepEqual(readdirSync(dir), [recordName(TOKEN)])
  assert.deepEqual(tempScratch(), before)
})

test('rejects and logs a Windows token dir with an extra grant to Everyone', {
  skip: process.platform !== 'win32' && 'Windows ACL check only runs on win32'
}, (t) => {
  const { dir, issue, logs } = fixture(t)
  mkdirSync(dir, { mode: 0o700 })
  grantWindowsEveryoneRead(dir)
  assert.equal(issue('# Role: write\nTask body'), undefined)
  assert.deepEqual(readdirSync(dir), [])
  assertIssuanceFailure(logs, dir, 'WD')
})
