import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process'
import { createHash, randomBytes } from 'node:crypto'
import { closeSync, lstatSync, mkdirSync, openSync, readFileSync, readdirSync, rmSync, unlinkSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { isAbsolute, join } from 'node:path'
import type { PluginHooks } from 'orca/host'

type PromptEvent = PluginHooks['agent.prompt.before']['event']
type TokenOptions = {
  stateDir?: string; now?: () => number; randomBytes?: (size: number) => Buffer; log?: (message: string) => void
}
export type WindowsDaclVerdict = { ok: true } | { ok: false; reason: string }
export const ROLE_LINE = /^# Role: (explore|write|verify|review|refute|advise)$/i
const TASK_HEADER = /^[^\S\ufeff]*=== TASK ===[^\S\ufeff]*$/
// Python's splitlines and strip treat these as line breaks or whitespace, so a header the plugin skips may still be the one scripts/prompt-submit.py sees.
const PYTHON_LINE_BREAKS = /[\r\x0b\x0c\x1c-\x1f\x85\u2028\u2029]/
const MARKER_LINE = /^odd-flow-worker: (?:explore|write|verify|review|refute|advise) ([0-9a-f]{32})$/i
const TOKEN_LIFETIME_MS = 15 * 60 * 1000
const WINDOWS_CHECK_TIMEOUT_MS = 1500
const LITERAL_SID = /S-1-\d/i

export function isMainSessionSpec(spec: string): boolean {
  return /^[^\S\ufeff]*# odd-flow: main[^\S\r\n\ufeff]*(?:\r?\n|$)/.test(spec)
}

export function evaluateWindowsDaclSddl(sddl: string, userSid: string): WindowsDaclVerdict {
  const dIndex = sddl.indexOf('D:')
  const sIndex = sddl.indexOf('S:')
  if (dIndex === -1 || (sIndex !== -1 && sIndex < dIndex)) {
    return { ok: false, reason: 'worker-tokens DACL is missing' }
  }

  const afterD = sddl.slice(dIndex + 2)
  const flags = /^((?:P|AI|AR)*)/i.exec(afterD)?.[1] ?? ''
  const afterFlags = afterD.slice(flags.length)
  if (afterFlags === 'NO_ACCESS_CONTROL' || afterFlags.startsWith('NO_ACCESS_CONTROL' + 'S:')) {
    return { ok: false, reason: 'worker-tokens has a null DACL (D:NO_ACCESS_CONTROL)' }
  }

  const allowedSids = new Set(['SY', 'S-1-5-18', 'BA', 'S-1-5-32-544', userSid.toUpperCase()])
  let pos = flags.length
  while (pos < afterD.length) {
    if (afterD.startsWith('S:', pos)) break
    if (afterD[pos] !== '(') {
      return { ok: false, reason: 'worker-tokens has an unparsable DACL' }
    }

    let depth = 0
    let end = pos
    while (end < afterD.length) {
      if (afterD[end] === '(') depth++
      else if (afterD[end] === ')') {
        depth--
        if (depth === 0) break
      }
      end++
    }
    if (depth !== 0 || end >= afterD.length) {
      return { ok: false, reason: 'worker-tokens has an unparsable DACL' }
    }

    const parts = afterD.slice(pos + 1, end).split(';')
    pos = end + 1
    if (parts.length < 6) {
      return { ok: false, reason: 'worker-tokens has an unparsable DACL' }
    }

    if (parts[0].toUpperCase() !== 'A') {
      const type = LITERAL_SID.test(parts[0]) ? '(invalid)' : parts[0]
      return { ok: false, reason: `worker-tokens DACL contains unsupported ACE type ${type}` }
    }
    if (parts.length !== 6 || !parts[5]) {
      return { ok: false, reason: 'worker-tokens has an unparsable DACL' }
    }
    if (/[^\x00-\x7f]/.test(parts[5]) || !allowedSids.has(parts[5].toUpperCase())) {
      const trustee = LITERAL_SID.test(parts[5]) ? 'another account' : parts[5]
      return { ok: false, reason: `worker-tokens DACL grants access to ${trustee}` }
    }
  }

  return { ok: true }
}

const WINDOWS_CHECK_SCRIPT = `
$ErrorActionPreference = 'Stop'
try {
  while ($null -ne ($request = [Console]::ReadLine())) {
    $nonce, $encoded = $request -split ' ', 2
    $path = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
    $acl = [System.IO.Directory]::GetAccessControl($path)
    $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    $dacl = $acl.GetSecurityDescriptorSddlForm([System.Security.AccessControl.AccessControlSections]::Access)
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    [Console]::WriteLine((@(('START ' + $nonce), $owner, $dacl, $user, ('END ' + $nonce)) -join [Environment]::NewLine))
  }
} catch {
  exit 1
}
`.trim()

type WindowsCheck = {
  dir: string
  deadline: number
  nonce: string
  output: string
  finish: (verdict: WindowsDaclVerdict) => void
}

function windowsTransportFailure(reason: string): WindowsDaclVerdict {
  return { ok: false, reason: `worker-tokens PowerShell owner, DACL and current user SID check ${reason}. Fix the permissions of worker-tokens; see orca-plugin/README.md.` }
}

class WindowsTokenDirectoryChecker {
  private enabled = false
  private closing = false
  private ready = false
  private retired = false
  private child?: ChildProcessWithoutNullStreams
  private current?: WindowsCheck
  private readonly queue: WindowsCheck[] = []

  start(): void {
    this.enabled = true
    this.pump()
  }

  async stop(): Promise<void> {
    this.enabled = false
    this.failChecks('could not run')
    const child = this.child
    if (!child) return
    const closed = new Promise<void>((resolve) => child.once('close', () => resolve()))
    this.retire()
    await closed
  }

  check(dir: string, deadline: number): Promise<WindowsDaclVerdict> {
    const systemRoot = process.env.SystemRoot
    if (!systemRoot || !isAbsolute(systemRoot)) return Promise.resolve({ ok: false, reason: 'SystemRoot is not set' })
    if (!this.enabled) return Promise.resolve(windowsTransportFailure('could not run'))
    return new Promise((resolve) => {
      const request: WindowsCheck = {
        dir, deadline, nonce: randomBytes(16).toString('hex'), output: '',
        finish: (result) => { clearTimeout(timer); resolve(result) }
      }
      const timer = setTimeout(() => this.timeout(request), Math.max(0, deadline - performance.now()))
      this.queue.push(request)
      this.pump()
    })
  }

  private timeout(request: WindowsCheck): void {
    if (this.current === request) {
      this.retire('timed out')
      return
    }

    const index = this.queue.indexOf(request)
    if (index === -1) return
    this.queue.splice(index, 1)
    request.finish(windowsTransportFailure('timed out'))
  }

  private failChecks(reason: string): void {
    const result = windowsTransportFailure(reason)
    this.current?.finish(result)
    this.current = undefined
    for (const request of this.queue.splice(0)) request.finish(result)
  }

  private retire(reason?: string): void {
    // Idle output must not count as a request retire, or a child that always writes it respawns in a loop.
    const interruptsRequest = this.current !== undefined
    if (reason) {
      this.current?.finish(windowsTransportFailure(reason))
      this.current = undefined
    }
    if (this.closing || !this.child) return
    // Keep the child until close so a late reply cannot reach another request.
    this.closing = true
    this.retired = interruptsRequest
    this.child.kill()
  }

  private pump(): void {
    if (!this.enabled || this.closing || this.current) return
    if (!this.child) {
      const systemRoot = process.env.SystemRoot
      if (!systemRoot || !isAbsolute(systemRoot)) return
      let child: ChildProcessWithoutNullStreams
      try {
        child = spawn(join(systemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
          ['-NoProfile', '-NonInteractive', '-Command', WINDOWS_CHECK_SCRIPT], { windowsHide: true })
      } catch {
        this.failChecks('could not run')
        return
      }
      this.child = child
      child.stdout.setEncoding('utf8')
      child.stdout.on('data', (chunk: string) => {
        if (this.child === child && !this.closing) this.receive(chunk)
      })
      const pipeError = () => { if (this.child === child && !this.closing) this.retire('could not run') }
      child.stdout.on('error', pipeError)
      child.stderr.on('error', pipeError)
      child.stderr.on('data', pipeError)
      child.stdin.on('error', pipeError)
      child.on('error', () => {
        if (this.child !== child || this.closing) return
        if (child.pid === undefined) {
          this.closing = true
          this.failChecks('could not run')
        } else {
          this.retire('could not run')
        }
      })
      child.once('exit', (status: number | null) => {
        this.closing = true
        this.current?.finish(windowsTransportFailure(status === null ? 'exited' : `exited with status ${status}`))
        this.current = undefined
      })
      child.once('close', () => {
        const shouldRespawn = this.ready || this.retired
        this.ready = false
        this.retired = false
        this.child = undefined
        this.closing = false
        if (shouldRespawn || this.queue.length > 0) this.pump()
      })
    }

    while (this.queue[0] && performance.now() >= this.queue[0].deadline) this.timeout(this.queue[0])
    const request = this.queue.shift()
    if (!request) return
    this.current = request
    this.child.stdin.write(`${request.nonce} ${Buffer.from(request.dir, 'utf8').toString('base64')}\n`)
  }

  private receive(chunk: string): void {
    const request = this.current
    if (!request) return this.retire('could not run')
    if (performance.now() >= request.deadline) return this.timeout(request)

    request.output += chunk
    const lines = request.output.split(/\r?\n/)
    if (lines.length === 1) return
    if (lines[0] !== `START ${request.nonce}`) return this.retire('could not run')
    const end = lines.findIndex((line, index) => index > 0 && index < lines.length - 1 && line.startsWith('END '))
    if (end === -1) {
      if (lines.length > 5) this.retire('returned extra lines')
      return
    }
    if (lines[end] !== `END ${request.nonce}` || end !== lines.length - 2 || lines[end + 1] !== '') {
      return this.retire('could not run')
    }

    this.current = undefined
    request.finish(evaluateWindowsTokenSnapshot(lines.slice(1, end)))
    this.ready = true
    if (end !== 4) this.retire()
    else this.pump()
  }
}

export const windowsTokenDirectoryChecker = new WindowsTokenDirectoryChecker()

function evaluateWindowsTokenSnapshot(lines: string[]): WindowsDaclVerdict {
  const ownerHelp = 'Fix ownership of worker-tokens; see orca-plugin/README.md.'
  const permissionsHelp = 'Fix the permissions of worker-tokens; see orca-plugin/README.md.'
  const sidOutputHelp = 'Report the PowerShell check failure.'
  const [ownerSid, sddl, userSid] = lines
  if (lines.length > 3) {
    return { ok: false, reason: `worker-tokens PowerShell owner, DACL and current user SID check returned extra lines. ${permissionsHelp}` }
  }
  if (!ownerSid) {
    return { ok: false, reason: `worker-tokens PowerShell owner check returned no owner SID. ${ownerHelp}` }
  }
  if (sddl === undefined) {
    return { ok: false, reason: `worker-tokens PowerShell ACL check returned no DACL line. ${permissionsHelp}` }
  }
  if (!/^S-1-[0-9-]+$/i.test(ownerSid)) {
    return { ok: false, reason: `worker-tokens PowerShell owner check returned a malformed owner SID. ${ownerHelp}` }
  }
  if (!userSid) {
    return { ok: false, reason: `worker-tokens PowerShell check returned bad output: missing current user SID. ${sidOutputHelp}` }
  }
  if (/[^\x00-\x7f]/.test(userSid) || !/^S-1-[0-9-]+$/i.test(userSid)) {
    return { ok: false, reason: `worker-tokens PowerShell check returned bad output: invalid current user SID. ${sidOutputHelp}` }
  }
  if (ownerSid.toUpperCase() !== userSid.toUpperCase()) {
    return { ok: false, reason: `worker-tokens is not owned by the current user. ${ownerHelp}` }
  }

  if (!sddl) {
    return { ok: false, reason: `worker-tokens has a null DACL (empty PowerShell DACL line). ${permissionsHelp}` }
  }
  const verdict = evaluateWindowsDaclSddl(sddl, userSid)
  return verdict.ok ? verdict : { ok: false, reason: `${verdict.reason}. ${permissionsHelp}` }
}

function pruneRecords(dir: string, cutoff: number): void {
  try {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name)
      try {
        if (/^odd-flow-acl-/.test(entry.name)) {
          const scratch = lstatSync(path)
          if (scratch.isDirectory() && scratch.mtimeMs < cutoff) {
            rmSync(path, { recursive: true, force: true })
          }
          continue
        }
        if (!entry.isFile() || !/^[0-9a-f]{64}$/.test(entry.name)) continue
        const record = JSON.parse(readFileSync(path, 'utf8'))
        if (typeof record?.issuedAt === 'number' && record.issuedAt < cutoff) unlinkSync(path)
      } catch {
        // Pruning is best-effort; entries may disappear between listing and removal.
      }
    }
  } catch {
    // Failure to list old records does not invalidate the newly issued record.
  }
}

function issueToken(role: string, options: TokenOptions, deadline: number): string | undefined | Promise<string | undefined> {
  let dir: string | undefined
  function fail(reason: string): undefined {
    try {
      options.log?.(`Worker token issuance failed: role=${role}; ${reason}; directory=${JSON.stringify(dir ?? '~/.odd-flow/worker-tokens')}`)
    } catch {
      // Diagnostics must not affect prompt delivery.
    }
  }

  try {
    const stateDir = options.stateDir || join(homedir(), '.odd-flow')
    const tokenDir = join(stateDir, 'worker-tokens')
    dir = tokenDir
    if (!isAbsolute(stateDir)) return fail('state directory must be absolute')

    mkdirSync(dir, { recursive: true, mode: 0o700 })
    const directory = lstatSync(dir)
    if (!directory.isDirectory()) return fail('worker-tokens must be a real directory')
    if (process.platform === 'win32') {
      return windowsTokenDirectoryChecker.check(tokenDir, deadline).then(verdict =>
        verdict.ok ? saveToken(tokenDir) : fail(verdict.reason)
      )
    }
    if ((directory.mode & 0o7777) !== 0o700) return fail('worker-tokens must have mode 0700')
    if (typeof process.getuid === 'function' && directory.uid !== process.getuid()) {
      return fail('worker-tokens must be owned by the running user')
    }
    return saveToken(tokenDir)
  } catch {
    return fail('could not save token record')
  }

  function saveToken(dir: string): string | undefined {
    try {
      const issuedAt = (options.now ?? Date.now)()
      const token = (options.randomBytes ?? randomBytes)(16).toString('hex')
      const path = join(dir, createHash('sha256').update(token, 'ascii').digest('hex'))
      const fd = openSync(path, 'wx', 0o600)
      try {
        try {
          writeFileSync(fd, JSON.stringify({ role, issuedAt }))
        } finally {
          closeSync(fd)
        }
      } catch (error) {
        // Only remove a partial record that this call created exclusively.
        try { unlinkSync(path) } catch { /* best-effort cleanup */ }
        throw error
      }
      pruneRecords(dir, issuedAt - TOKEN_LIFETIME_MS)
      return token
    } catch {
      return fail('could not save token record')
    }
  }
}

export function promptWithWorkerMarker({ inputKind, prompt }: PromptEvent, options: TokenOptions = {}): string | undefined | Promise<string | undefined> {
  const deadline = performance.now() + WINDOWS_CHECK_TIMEOUT_MS
  if (inputKind !== 'orchestration') return

  const lines = prompt.trimEnd().split(/\r?\n/)
  const existingToken = MARKER_LINE.exec(lines[lines.length - 1].trim())?.[1]
  if (existingToken && existingToken === existingToken.toLowerCase()) return

  const rawLines = prompt.split(/\r?\n/)
  const first = rawLines.findIndex(line => TASK_HEADER.test(line) || ROLE_LINE.test(line.trimEnd()) || PYTHON_LINE_BREAKS.test(line))
  if (first !== -1 && TASK_HEADER.test(rawLines[first]) && isMainSessionSpec(rawLines.slice(first + 1).join('\n'))) return

  for (const line of lines) {
    const match = ROLE_LINE.exec(line.trimEnd())
    if (!match) continue
    const role = match[1].toLowerCase()
    const appendMarker = (token: string | undefined) => token === undefined ? undefined : prompt + `\n\nodd-flow-worker: ${role} ${token}\n`
    const token = issueToken(role, options, deadline)
    return token instanceof Promise ? token.then(appendMarker) : appendMarker(token)
  }
}
