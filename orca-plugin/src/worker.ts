import { execFile } from 'node:child_process'
import { constants } from 'node:fs'
import { access, readFile, readdir, realpath, stat } from 'node:fs/promises'
import { homedir } from 'node:os'
import { basename, isAbsolute, join, posix, win32 } from 'node:path'
import type { HostMethods } from 'orca/host'
import type { OrcaWorkerApi } from 'orca/worker'
import { createBlockedAlertTracker, deliverBlockedAlerts, formatWaitDuration, hasWorkerAttention, isNeedsHumanState,
  type BlockedAlertCandidate } from './blocked-alert'
import { attentionItems, featureOwners, hiddenDashboardWork, isActiveDispatch, parseOrcaTime, selectFeatureDoc,
  workerRows, type FeatureOwnership, type RawDispatch, type RawRun, type RawTask } from './dashboard'
import { commandWithWorkerEngramDisabled } from './launch-hook'
import { isMainSessionSpec, promptWithWorkerMarker, windowsTokenDirectoryChecker } from './prompt-hook'
import { dashboardKey, isAgentKind, isMode, type Agent, type AgentRow, type Dashboard, type OddState,
  type ProfileList, type MutationResult, type Script, type SessionTarget, type State } from './protocol'
import { isFile, resolveScript } from './script'

const SESSION_VARIABLE = {
  claude: 'CLAUDE_CODE_SESSION_ID',
  codex: 'CODEX_THREAD_ID',
  antigravity: 'ANTIGRAVITY_CONVERSATION_ID'
} as const

// Clear all of profile.py's SESSION_VARS and any inherited profile, mode or agent hints.
const SESSION_KEYS = [
  ...Object.values(SESSION_VARIABLE), 'CODEX_SESSION_ID', 'ORCA_PANE_KEY',
  'ODD_PROFILE', 'ODD_ORCHESTRATOR_MODE', 'ODD_FLOW_AGENT', 'ORCA_TERMINAL_HANDLE'
]
const TIMEOUT_MS = 5000
// Node's 1 MiB default overflows on `task-list --full` for long-lived Runs (1.2 MB observed with 119 tasks).
const MAX_BUFFER_BYTES = 32 * 1024 * 1024
const DISPATCH_SCAN_TIMEOUT_MS = 60_000
const BUNDLED_ORCA = '/Applications/Orca.app/Contents/Resources/bin/orca'
const WORKER_LIST = ['orchestration', 'worker-list', '--environment', 'local', '--json']
const RUN_LIST = ['orchestration', 'run-list', '--environment', 'local', '--json', '--full']
const DASHBOARD_TIMEOUT_MS = 15_000
const DASHBOARD_RUN_LIMIT = 10
const LOOKUP_BACKOFF_MS = [30_000, 60_000] as const
const MAX_LOOKUP_ATTEMPTS = 3
const PERMANENT_SHOW_ERROR_CODES = new Set(['run_not_found', 'dispatch_not_found'])
const PANEL_ID = 'odd-flow-profiles'
const STATUS_ID = 'odd-flow-status'
const STATUS_REFRESH_MS = 15_000
const MAX_STATUS_REFRESH_ROUNDS = 3
const PANEL_POST_INTERVAL_MS = 250
// Orca's statusBar.update schema measures these limits in UTF-16 code units.
const STATUS_TEXT_LIMIT = 64
const STATUS_TOOLTIP_LIMIT = 256
const LOG_KEY_LIMIT = 128
const LOG_HOST_REASON_LIMIT = 256
const SESSION_UUID = /[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}/i
const PROFILE_UPGRADE_PREFIX = 'odd-flow 0.3.0 or newer is required (found '
type Env = Record<string, string | undefined>
type Mutation = 'use' | 'session-mode' | 'clear'
type Status = Omit<HostMethods['statusBar.update']['params'], 'id'> & { text: string; tooltip: string }
type StatusDispatch = {
  dispatchId: string
  taskId?: string | null
  terminal?: string | null
  workspace?: string | null
  state?: string
  agent?: string | null
  attention?: string[]
}
type CachedDispatch = {
  dispatchId: string
  taskId: string | null
  terminal: string | null
  workspace: string | null
  state: string | null
  agent: string | null
  attention: string[] | undefined
}
type ResolvedTask = { status: 'resolved'; isMain: boolean; title: string }
type LookupFailure = { status: 'permanent_failed' } | { status: 'transient_failed'; attempts: number; nextRetryAt: number }
type TaskClassification = ResolvedTask | LookupFailure
type DispatchRunRecord = { status: 'resolved'; runId: string } | LookupFailure
type StatusSnapshot = { snapshot: State; activeDispatches?: StatusDispatch[] }
type MutationOutcome = MutationResult | { openPanel: true }
type CommandResult = string | { error: string }
type CommandTrace = {
  branch?: string
  fallback?: string
  panel?: { source?: 'setting' | 'detected'; key?: string; error?: string }
}

export type Runner = (
  argv: readonly string[], env: Env, signal?: AbortSignal
) => Promise<{ stdout: string; stderr: string }>

type ExecutableRunner = (
  executable: string, argv: readonly string[], env: Env, signal?: AbortSignal, timeout?: number
) => ReturnType<Runner>

export type WorkerOptions = {
  run: Runner
  runExecutable: ExecutableRunner
  resolveOrca: (env: Env) => Promise<string | undefined>
  env: Env
  home: string
  platform: NodeJS.Platform
  scheduleRefresh: (refresh: () => Promise<void>) => () => void
}

const scheduleStatusRefresh: WorkerOptions['scheduleRefresh'] = (refresh) => {
  void refresh()
  const timer = setInterval(() => { void refresh() }, STATUS_REFRESH_MS)
  timer.unref()
  return () => clearInterval(timer)
}

const exec: ExecutableRunner = (executable, argv, env, signal, timeout = TIMEOUT_MS) => new Promise((resolve, reject) => {
  execFile(executable, [...argv], {
    env, signal, timeout, maxBuffer: MAX_BUFFER_BYTES, killSignal: 'SIGKILL', encoding: 'utf8', windowsHide: true, shell: false
  }, (error, stdout, stderr) => {
    if (error?.killed && error.signal === 'SIGKILL' && error.code == null && !signal?.aborted) {
      const program = executable === 'python3' ? 'Python' : executable === 'git' ? 'Git' : 'Orca CLI'
      reject(new Error(`${program} timed out after ${timeout / 1000} seconds.`))
    } else if (error) reject(Object.assign(error, { stdout, stderr }))
    else resolve({ stdout, stderr })
  })
})

export const runPython: Runner = (argv, env, signal) => exec('python3', argv, env, signal)

const WIN32_FULLY_QUALIFIED = /^(?:[A-Za-z]:[\\/]|[\\/]{2}[^\\/]+[\\/][^\\/]+)/
const WIN32_BATCH_EXT = /\.(?:cmd|bat)$/i

export type ResolveOrcaOptions = {
  platform?: NodeJS.Platform
  isFile?: (path: string) => Promise<boolean>
  realpath?: (path: string) => Promise<string>
}

export async function resolveOrcaExecutable(
  env: Env,
  bundled = BUNDLED_ORCA,
  { platform = process.platform, isFile: checkFile = isFile, realpath: resolveRealpath = realpath }: ResolveOrcaOptions = {}
): Promise<string | undefined> {
  const win = platform === 'win32'
  const isAllowedPath = (path: string) => win ? WIN32_FULLY_QUALIFIED.test(path) : posix.isAbsolute(path)
  const isAllowedWin32Binary = async (candidate: string): Promise<boolean> => {
    if (!await checkFile(candidate)) return false
    const resolved = await resolveRealpath(candidate).catch(() => null)
    return resolved !== null && !WIN32_BATCH_EXT.test(resolved)
  }

  const configured = env.ORCA_CLI_COMMAND
  if (configured && isAllowedPath(configured)) {
    if (!win) {
      if (await checkFile(configured)) return configured
    } else if (WIN32_BATCH_EXT.test(configured)) {
      // Node cannot launch .cmd or .bat with shell: false, and orca.cmd/.bat only wrap orca.exe.
      if (await checkFile(configured)) {
        const sibling = win32.resolve(configured, '..', 'orca.exe')
        if (await isAllowedWin32Binary(sibling)) return sibling
      }
    } else if (await isAllowedWin32Binary(configured)) {
      return configured
    }
  }
  if (win) {
    const path = env.PATH ?? env.Path ??
      Object.entries(env).find(([key, value]) => key.toLowerCase() === 'path' && value !== undefined)?.[1]
    for (const directory of path?.split(win32.delimiter) ?? []) {
      if (!directory || !isAllowedPath(directory)) continue
      const candidate = win32.resolve(directory, 'orca.exe')
      if (await isAllowedWin32Binary(candidate)) return candidate
    }
  } else {
    for (const directory of (env.PATH ?? env.Path)?.split(posix.delimiter) ?? []) {
      if (!directory || !isAllowedPath(directory)) continue
      const candidate = posix.resolve(directory, 'orca')
      if (await checkFile(candidate) && await access(candidate, constants.X_OK).then(() => true, () => false)) {
        return candidate
      }
    }
  }
  if (await checkFile(bundled)) return bundled
}

function message(error: unknown): string {
  if (error && typeof error === 'object' && 'stderr' in error &&
      typeof error.stderr === 'string' && error.stderr.trim()) return error.stderr.trim()
  return error instanceof Error ? error.message : String(error)
}

function dispatchPage(stdout: string): {
  workers: StatusDispatch[]
  nextCursor?: string | null
} {
  let parsed
  try {
    parsed = JSON.parse(stdout)
  } catch {
    throw new Error('Orca CLI returned invalid JSON.')
  }
  if (parsed?.ok === false) throw new Error('Orca CLI reported failure.')
  const result = parsed?.result
  // A concise dispatch record can omit terminal when it never had one.
  if (parsed?.ok !== true || !Array.isArray(result?.workers) ||
      result.workers.some((row: { terminal?: unknown; dispatchId?: unknown } | null) => {
        if (typeof row?.dispatchId !== 'string' || !row.dispatchId.trim()) return true
        return row.terminal != null && (typeof row.terminal !== 'string' || !row.terminal.trim())
      }) ||
      (result.nextCursor != null && (typeof result.nextCursor !== 'string' || !result.nextCursor.trim()))) {
    throw new Error('Orca CLI returned an invalid dispatch list.')
  }
  if (result.scope?.source === 'bound') throw new Error('Orca CLI returned a Run-scoped dispatch list.')
  return result
}

function cliErrorCode(stdout: unknown): string | undefined {
  if (typeof stdout !== 'string') return
  try {
    return JSON.parse(stdout)?.error?.code
  } catch {
    return undefined
  }
}

async function dashboardList<T>(
  runList: (argv: readonly string[]) => Promise<{ stdout: string }>, argv: readonly string[],
  key: 'runs' | 'tasks' | 'workers', runId?: string
): Promise<{ rows: T[]; cursor?: string | number } | null> {
  let stdout: string
  try {
    ({ stdout } = await runList(argv))
  } catch (error) {
    // Some CLI commands return the structured error on stdout and exit nonzero.
    if (runId && error && typeof error === 'object' &&
        (('stdout' in error && cliErrorCode(error.stdout) === 'run_not_found') ||
          message(error) === 'run_not_found')) return null
    throw error
  }
  const parsed = JSON.parse(stdout)
  if (runId && parsed?.error?.code === 'run_not_found') return null
  const { result } = parsed ?? {}
  if (parsed?.ok !== true || !Array.isArray(result?.[key]) || (runId &&
      (key === 'workers' && result.scope && (result.scope.source !== 'flag' || result.scope.run !== runId) ||
       key === 'tasks' && result.runId != null && result.runId !== runId))) {
    throw new Error('Unexpected dashboard list response.')
  }
  return { rows: result[key], cursor: result.nextCursor ?? undefined }
}

async function featureDocs(root: string, signal: AbortSignal) {
  let directory: string
  try {
    const canonicalRoot = await realpath(root)
    const expected = join(canonicalRoot, 'odd', 'tasks')
    directory = await realpath(expected)
    if (directory !== expected) throw new Error('Feature document directory is a symbolic link.')
  } catch (error) {
    if (error && typeof error === 'object' && 'code' in error && error.code === 'ENOENT') return []
    throw error
  }
  const docs = []
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    signal.throwIfAborted()
    if (!entry.isFile() || !entry.name.endsWith('.md')) continue
    const path = join(directory, entry.name)
    const { mtimeMs } = await stat(path)
    docs.push({ path: `odd/tasks/${entry.name}`, text: await readFile(path, { encoding: 'utf8', signal }), mtimeMs })
  }
  return docs
}

function dispatchRoot(workspace: string | null | undefined) {
  if (typeof workspace !== 'string') return
  const separator = workspace.indexOf('::')
  if (separator < 1) return
  const path = workspace.slice(separator + 2)
  if (isAbsolute(path)) return path
}

function normalizeTitle(value: unknown): string {
  return typeof value === 'string' ? value.trim().replace(/\s+/g, ' ') : ''
}

function taskTitle(task: { task_title?: unknown; display_name?: unknown }, spec: string): string {
  return normalizeTitle(task.task_title) || normalizeTitle(task.display_name) ||
    spec.replace(/^\ufeff/, '').split(/\r?\n/).map(normalizeTitle).find(Boolean) || ''
}

function isValidOrcaId(value: unknown): value is string {
  return typeof value === 'string' && value.trim().length > 0 && !value.trim().startsWith('-')
}

function isChatCandidateDispatch(dispatch: CachedDispatch): boolean {
  return dispatch.state != null && isActiveDispatch(dispatch.state) &&
    (dispatch.terminal == null || dispatch.terminal.startsWith('structworker_'))
}

function isTerminalWorker(dispatches: readonly CachedDispatch[], taskCache: ReadonlyMap<string, TaskClassification>): boolean {
  return dispatches.some((dispatch) => {
    const classified = dispatch.taskId ? taskCache.get(dispatch.taskId) : undefined
    return classified?.status !== 'resolved' || !classified.isMain
  })
}

function raceWithAbort<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) return Promise.reject(signal.reason)
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(signal.reason)
    signal.addEventListener('abort', onAbort, { once: true })
    promise.then(
      (value) => { signal.removeEventListener('abort', onAbort); resolve(value) },
      (error) => { signal.removeEventListener('abort', onAbort); reject(error) }
    )
  })
}

function recordTransientFailure(
  cache: { get(k: string): { status: string; attempts?: number } | undefined; set(k: string, v: LookupFailure): unknown },
  key: string
) {
  const prev = cache.get(key)
  const attempts = (prev?.status === 'transient_failed' ? (prev.attempts ?? 0) : 0) + 1
  const backoff = attempts <= LOOKUP_BACKOFF_MS.length ? LOOKUP_BACKOFF_MS[attempts - 1] : undefined
  cache.set(key, {
    status: 'transient_failed',
    attempts,
    nextRetryAt: backoff !== undefined && attempts < MAX_LOOKUP_ATTEMPTS ? Date.now() + backoff : Infinity
  })
}

function canAttemptLookup(entry: { status: string; attempts?: number; nextRetryAt?: number } | undefined, now: number): boolean {
  if (!entry) return true
  return entry.status === 'transient_failed' && (entry.attempts ?? 0) < MAX_LOOKUP_ATTEMPTS && now >= (entry.nextRetryAt ?? 0)
}

function hasSession<T extends Pick<Agent, 'agent'> & Partial<Pick<Agent, 'sessionId'>>>(row: T): row is T & SessionTarget {
  return isAgentKind(row.agent) && !!row.sessionId?.trim()
}

function coordinators({ agents }: State) {
  return agents.filter((row): row is AgentRow & SessionTarget => !row.isWorker && hasSession(row))
}

function readableShow(odd: AgentRow['odd']): OddState | { error: string } {
  if (typeof odd === 'string') return { error: odd }
  if (!odd || !isMode(odd.mode) || (odd.profile !== null && typeof odd.profile !== 'string') ||
      typeof odd.source !== 'string' || typeof odd.mode_source !== 'string') {
    return { error: 'profile.py show did not return a readable profile and mode.' }
  }
  return odd
}

function ellipsize(value: string, limit: number): string {
  return value.length <= limit ? value : value.slice(0, limit - 1).replace(/[\uD800-\uDBFF]$/u, '') + '…'
}

function tooltipLines(first: string, second?: string, limit = STATUS_TOOLTIP_LIMIT): string {
  if (!second) return first
  const budget = limit - 1 // Reserve the newline between the two details.
  if (first.length + second.length <= budget) return `${first}\n${second}`
  const firstLimit = Math.min(first.length, Math.max(Math.ceil(budget / 2), budget - second.length))
  return `${ellipsize(first, firstLimit)}\n${ellipsize(second, budget - firstLimit)}`
}

function workerAttention(
  agents: AgentRow[],
  activeDispatches: StatusDispatch[],
  taskCache: ReadonlyMap<string, TaskClassification>
): BlockedAlertCandidate[] {
  const workers: BlockedAlertCandidate[] = []
  const byTerminal = new Map(agents.flatMap((agent) => agent.terminalId ? [[agent.terminalId, agent]] : []))
  const seenTerminals = new Set<string>()
  for (const { dispatchId, taskId, terminal, agent, attention } of activeDispatches) {
    const flags = Array.isArray(attention) ? attention : undefined
    const row = terminal ? byTerminal.get(terminal) : undefined
    if (terminal && row) {
      if (!row.isWorker) continue
      const state = seenTerminals.has(terminal) ? undefined : row.state
      seenTerminals.add(terminal)
      if (!isNeedsHumanState(state) && !hasWorkerAttention(flags)) continue
      workers.push({
        dispatchId, state, stateStartedAt: row.stateStartedAt, attention: flags,
        title: row.task?.title || row.title || 'Worker',
        agent: typeof agent === 'string' && agent ? agent : row.agent
      })
      continue
    }
    if (!hasWorkerAttention(flags)) continue
    const classified = taskId ? taskCache.get(taskId) : undefined
    if (classified?.status === 'resolved' && classified.isMain) continue
    workers.push({
      dispatchId,
      attention: flags,
      title: (classified?.status === 'resolved' ? classified.title : '') || 'Worker',
      agent: typeof agent === 'string' && agent ? agent : null
    })
  }
  return workers
}

function statusAttention(rows: Agent[], workers: BlockedAlertCandidate[]): string[] {
  return [
    ...rows.flatMap((row) => attentionItems(row, []).map(({ label }) => label)),
    ...workers.map(({ title, agent, state, stateStartedAt }) => {
      const label = `${title}${agent ? ` — ${agent}` : ''}`
      if (!isNeedsHumanState(state)) return label
      const duration = formatWaitDuration(stateStartedAt)
      return `${label}, ${state}${duration ? ` ${duration}` : ''}`
    })
  ]
}

function statusFor(
  snapshot: State, rows: ReturnType<typeof coordinators>, workers: BlockedAlertCandidate[], panelOpenError?: string
): Status {
  const warning = (text: string, tooltip: string, tone: 'warning' | 'danger' = 'warning'): Status =>
    ({ visible: true, text, tooltip, tone })
  if (snapshot.workerCheckError) {
    const detail = tooltipLines(snapshot.workerCheckError, panelOpenError)
    return warning('odd: worker check failed', detail, 'danger')
  }
  if (snapshot.error) return warning('odd: status unavailable', snapshot.error, 'danger')
  if (!rows.length) return { visible: false, tone: 'neutral', text: '', tooltip: '' }
  const attention = statusAttention(rows, workers)
  if (attention.length) {
    const scriptError = 'error' in snapshot.script ? snapshot.script.error : undefined
    // When both warnings are present, reserve enough room for both inside the second part.
    const detail = scriptError && panelOpenError
      ? tooltipLines(scriptError, panelOpenError, Math.floor((STATUS_TOOLTIP_LIMIT - 1) / 2))
      : scriptError || panelOpenError
    return warning('odd: ⚠ needs you', tooltipLines(attention.join('\n'), detail))
  }
  if ('error' in snapshot.script) return warning('odd: script unavailable', snapshot.script.error)
  if (panelOpenError) return warning('odd: panel unavailable', panelOpenError)
  if (rows.length > 1) {
    const outdatedShow = rows.map(({ odd }) => odd)
      .find((odd): odd is string => typeof odd === 'string' && odd.startsWith(PROFILE_UPGRADE_PREFIX))
    if (outdatedShow) return warning('odd: show failed', outdatedShow)
    return { visible: true, tone: 'neutral', text: `odd: ${rows.length} sessions`, tooltip: 'Open the ODD Flow panel' }
  }
  const odd = readableShow(rows[0].odd)
  if ('error' in odd) return warning('odd: show failed', odd.error)
  return {
    visible: true, tone: 'neutral', text: `odd: ${odd.profile ?? '(no profile)'} · ${odd.mode}`,
    tooltip: tooltipLines(`Profile source: ${odd.source}`, `Mode source: ${odd.mode_source}`)
  }
}

function pluginResult(stdout: string): { plugins?: unknown } {
  let parsed
  try {
    parsed = JSON.parse(stdout)
  } catch {
    throw new Error('Orca CLI returned invalid JSON.')
  }
  if (parsed?.ok !== true) {
    throw new Error(typeof parsed?.error?.message === 'string' ? parsed.error.message : 'Orca CLI reported failure.')
  }
  return parsed.result ?? {}
}

async function readJson<T>(
  run: Runner, path: string, command: 'list' | 'show', env: Env, signal: AbortSignal
): Promise<T | string> {
  try {
    const { stdout, stderr } = await run(['-I', path, command, '--json'], env, signal)
    try {
      const parsed = JSON.parse(stdout)
      if (command === 'list'
        ? !Array.isArray(parsed?.profiles) || parsed.profiles.some(
            (item: { name?: unknown } | null) => typeof item?.name !== 'string')
        : typeof parsed?.mode !== 'string') {
        throw new Error('Unexpected profile.py response')
      }
      return parsed as T
    } catch {
      const detail = stderr.trim()
      return `profile.py ${command} returned invalid JSON output.${detail ? ` ${detail}` : ''}`
    }
  } catch (error) {
    const stderr = error && typeof error === 'object' && 'stderr' in error ? error.stderr : undefined
    if (typeof stderr === 'string' && stderr.startsWith('usage: ') &&
        stderr.split(/\r?\n/).reverse().find((line) => line.trim()) ===
          `${basename(path)}: error: unrecognized arguments: --json`) {
      return `${PROFILE_UPGRADE_PREFIX}${path}). Update the odd-flow plugin, or set profileScript to a newer profile.py.`
    }
    return `profile.py ${command} failed: ${message(error)}`
  }
}

function sessionEnv(env: Env, { agent, sessionId }: SessionTarget): Env {
  return { ...env, [SESSION_VARIABLE[agent]]: sessionId }
}

async function agentRow(
  row: Agent, isWorkerOrError: boolean | string, script: Script, env: Env, run: Runner, signal: AbortSignal
): Promise<AgentRow> {
  if (isWorkerOrError === true) {
    return { ...row, isWorker: true, odd: null, reason: 'Dispatched worker.' }
  }
  if (typeof isWorkerOrError === 'string') return { ...row, odd: null, reason: 'Worker check unavailable.' }
  const kind = row.agent
  if (!isAgentKind(kind)) {
    return { ...row, odd: null, reason: 'Unsupported agent kind.' }
  }
  if (!row.sessionId?.trim()) return { ...row, odd: null, reason: 'No session ID reported.' }
  if ('error' in script) return { ...row, odd: script.error }
  const odd = await readJson<OddState>(run, script.path, 'show',
    sessionEnv(env, { agent: kind, sessionId: row.sessionId }), signal)
  return { ...row, odd }
}

export function createWorker({
  run = runPython, runExecutable = exec, resolveOrca = resolveOrcaExecutable, env = process.env, home = homedir(),
  platform = process.platform, scheduleRefresh = scheduleStatusRefresh
}: Partial<WorkerOptions> = {}) {
  return (orca: OrcaWorkerApi): (() => void) => {
    function logDiagnostic(format: () => string) {
      try {
        orca.log(format())
      } catch {
        // Diagnostics must not affect the command or the status bar.
      }
    }

    function containsPrivateValue(text: string): boolean {
      return SESSION_UUID.test(text) ||
        Object.values(env).some((value) => value && (text === value || (value.length >= 8 && text.includes(value))))
    }

    function logHostFailure(prefix: string, error: unknown, agents: Agent[]) {
      logDiagnostic(() => {
        // Use the host message, not the subprocess-oriented stderr fallback.
        const reason = (error instanceof Error ? error.message : String(error)).replace(/[\p{Cc}\p{Zl}\p{Zp}]/gu, '')
        const privateReason = containsPrivateValue(reason) ||
          agents.some(({ sessionId }) => sessionId && reason.includes(sessionId))
        return `${prefix} ${privateReason ? '[redacted]' : ellipsize(reason, LOG_HOST_REASON_LIMIT)}`
      })
    }

    function loggedPluginKey(key: string | undefined): string {
      if (!key) return 'unresolved'
      if (!/^[a-z0-9._-]+$/i.test(key) || containsPrivateValue(key)) return '[redacted]'
      return ellipsize(key, LOG_KEY_LIMIT)
    }

    async function loggedCommand(
      id: string, signal: AbortSignal, execute: (trace: CommandTrace) => Promise<CommandResult>
    ): Promise<CommandResult> {
      logDiagnostic(() => `${id} started`)
      const trace: CommandTrace = {}
      let outcome = 'error'
      try {
        const result = await execute(trace)
        if (typeof result === 'string') outcome = 'success'
        return result
      } finally {
        logDiagnostic(() => {
          const aborted = signal.aborted
          const details = [`${id} ended: ${outcome}${aborted ? ' (aborted)' : ''}`]
          if (!aborted && trace.branch) details.push(trace.branch)
          if (!aborted && trace.fallback) {
            details.push(`${outcome === 'success' ? 'opened panel' : 'could not open panel'} (${trace.fallback})`)
          }
          if (trace.panel) {
            const { source, key, error } = trace.panel
            details.push(`keySource=${source ?? 'unresolved'}`, `key=${loggedPluginKey(key)}`)
            if (!aborted && error) details.push(error)
          }
          if (aborted) details.push('Command signal was aborted.')
          return details.join('; ')
        })
      }
    }

    function isolatedEnv(): Env {
      const cleanEnv = { ...env }
      for (const key of SESSION_KEYS) delete cleanEnv[key]
      // Orca versions before 1.4.280 start plugin workers without APPDATA, which the Windows CLI needs to find its data folder.
      if (platform === 'win32' && !cleanEnv.APPDATA) cleanEnv.APPDATA = win32.join(home, 'AppData', 'Roaming')
      return cleanEnv
    }

    const terminalSessions = new Map<string, { sessionId: string; lastSeen: number; boundary?: number }>()
    const getAgents = async (signal: AbortSignal) => {
      const { agents } = await orca.host.call('agents.list', undefined, { signal })
      const now = Date.now()
      const sessionBoundaries = new Map<string, number>()
      const liveTerminalIds = new Set<string>()
      for (const { terminalId, sessionId } of agents) {
        if (!terminalId) continue
        liveTerminalIds.add(terminalId)
        if (!sessionId?.trim()) continue
        const previous = terminalSessions.get(terminalId)
        const boundary = previous?.sessionId === sessionId ? previous.boundary : previous?.lastSeen
        terminalSessions.set(terminalId, { sessionId, lastSeen: now, boundary })
        if (boundary !== undefined) sessionBoundaries.set(terminalId, boundary)
      }
      for (const terminalId of terminalSessions.keys()) {
        if (!liveTerminalIds.has(terminalId)) terminalSessions.delete(terminalId)
      }
      return { agents, sessionBoundaries }
    }
    const getScript = async () => resolveScript(home, await orca.settings.get('profileScript'), env)
    const cachedDispatches = new Map<string, CachedDispatch>()
    let cachedActiveIds = new Set<string>()
    let statusHead = new Set<string>()
    const dispatchRunCache = new Map<string, DispatchRunRecord>()
    const runLookupCache = new Map<string, LookupFailure>()
    const taskCache = new Map<string, TaskClassification>()
    const inFlightShows = new Map<string, Promise<void>>()
    const inFlightTaskLists = new Map<string, Promise<void>>()

    async function getDispatches(signal: AbortSignal, includeAttention = false) {
      try {
        const knownIds = includeAttention ? statusHead : cachedDispatches
        const deadline = performance.now() + DISPATCH_SCAN_TIMEOUT_MS
        function remainingBudget() {
          signal.throwIfAborted()
          const remaining = Math.floor(deadline - performance.now())
          if (remaining <= 0) throw new Error('Orca CLI dispatch scan timed out after 60 seconds.')
          return remaining
        }
        // Do not let the calling pane bind the CLI's list to a single Run.
        const cliEnv = isolatedEnv()
        const executable = await resolveOrca(cliEnv)
        if (!executable) throw new Error('Orca executable not found.')
        // Publish only complete scans. A failed page must not advance the next scan's cutoff.
        const scanRows: CachedDispatch[] = []
        const head = new Set<string>()
        // A known page can precede an active dispatch whose state has changed.
        const unseenActive = new Set(cachedActiveIds)
        const seenCursors = new Set<string>()
        let cursor: string | null | undefined
        let reachedKnownPage = false
        do {
          const timeout = Math.min(TIMEOUT_MS, remainingBudget())
          const argv = cursor ? [...WORKER_LIST, '--cursor', cursor] : WORKER_LIST
          const { stdout } = await runExecutable(executable, argv, cliEnv, signal, timeout)
          const page = dispatchPage(stdout)
          for (const row of page.workers) {
            const { dispatchId, taskId, terminal, workspace, state, agent, attention } = row
            if (knownIds.has(dispatchId)) reachedKnownPage = true
            unseenActive.delete(dispatchId)
            if (includeAttention && !cursor) head.add(dispatchId)
            scanRows.push({
              dispatchId,
              taskId: isValidOrcaId(taskId) ? taskId.trim() : null,
              terminal: terminal ?? null,
              workspace: typeof workspace === 'string' ? workspace : null,
              state: typeof state === 'string' ? state : null,
              agent: typeof agent === 'string' ? agent : null,
              attention: Array.isArray(attention) ? attention : undefined
            })
          }
          cursor = page.nextCursor
          if (cursor) {
            if (seenCursors.has(cursor)) throw new Error('Orca CLI repeated a dispatch cursor.')
            seenCursors.add(cursor)
          }
        } while (cursor && (!reachedKnownPage || unseenActive.size > 0))
        remainingBudget()
        const scannedActive: string[] = []
        for (const row of scanRows) {
          cachedDispatches.set(row.dispatchId, row)
          if (row.state && isActiveDispatch(row.state)) scannedActive.push(row.dispatchId)
        }
        if (!cursor) {
          for (const id of unseenActive) {
            const stale = cachedDispatches.get(id)
            if (stale) cachedDispatches.set(id, { ...stale, state: null })
          }
        }
        cachedActiveIds = new Set([...scannedActive, ...(cursor ? unseenActive : [])])
        if (includeAttention) statusHead = head
        const activeDispatches: StatusDispatch[] = includeAttention
          ? [...cachedActiveIds].flatMap((id) => {
              const row = cachedDispatches.get(id)
              return row ? [{ ...row, state: row.state ?? undefined }] : []
            })
          : []
        return { dispatches: cachedDispatches, activeDispatches }
      } catch (error) {
        return `Could not check dispatched workers: ${message(error)}`
      }
    }

    function dedupeLookup(inFlight: Map<string, Promise<void>>, key: string, work: () => Promise<void>): Promise<void> {
      const existing = inFlight.get(key)
      if (existing) return existing
      const promise = work().finally(() => inFlight.delete(key))
      inFlight.set(key, promise)
      return promise
    }

    const isPermanentShowError = (code: unknown) => typeof code === 'string' && PERMANENT_SHOW_ERROR_CODES.has(code)

    function ensureDispatchRun(dispatchId: string, executable: string, cliEnv: Env): Promise<void> {
      return dedupeLookup(inFlightShows, dispatchId, async () => {
        let stdout: string
        try {
          ({ stdout } = await runExecutable(
            executable,
            ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', dispatchId, '--json'],
            cliEnv, lifetime.signal, TIMEOUT_MS
          ))
        } catch (error) {
          if (lifetime.signal.aborted) return
          const perm = error && typeof error === 'object' &&
            (('stdout' in error && isPermanentShowError(cliErrorCode(error.stdout))) || isPermanentShowError(message(error)))
          if (perm) dispatchRunCache.set(dispatchId, { status: 'permanent_failed' })
          else recordTransientFailure(dispatchRunCache, dispatchId)
          return
        }
        let parsed
        try {
          parsed = JSON.parse(stdout)
        } catch {
          return recordTransientFailure(dispatchRunCache, dispatchId)
        }
        if (isPermanentShowError(parsed?.error?.code)) {
          dispatchRunCache.set(dispatchId, { status: 'permanent_failed' })
          return
        }
        if (parsed?.ok !== true || !parsed.result || typeof parsed.result !== 'object') {
          return recordTransientFailure(dispatchRunCache, dispatchId)
        }
        const rawRunId = parsed.result.runId ?? parsed.result.worker?.runId
        dispatchRunCache.set(dispatchId, isValidOrcaId(rawRunId)
          ? { status: 'resolved', runId: rawRunId.trim() }
          : { status: 'permanent_failed' })
      })
    }

    function ensureRunTasks(runId: string, taskIds: readonly string[], executable: string, cliEnv: Env): Promise<void> {
      const initialTaskIds = new Set(taskIds)
      return dedupeLookup(inFlightTaskLists, runId, async () => {
        const runCli = (argv: readonly string[]) => {
          lifetime.signal.throwIfAborted()
          return runExecutable(executable, argv, cliEnv, lifetime.signal, TIMEOUT_MS)
        }
        let page: { rows: (RawTask & { display_name?: unknown })[] } | null
        try {
          page = await dashboardList<RawTask & { display_name?: unknown }>(
            runCli, ['orchestration', 'task-list', '--environment', 'local', '--run', runId, '--json', '--full'], 'tasks', runId
          )
        } catch (error) {
          if (lifetime.signal.aborted) return
          if (error && typeof error === 'object' && 'code' in error && error.code === 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER') {
            logDiagnostic(() => 'Orca task-list output exceeded the plugin buffer; sessions in that run stay classified as workers.')
          }
          recordTransientFailure(runLookupCache, runId)
          const entry = runLookupCache.get(runId)
          if (entry?.status === 'transient_failed' && entry.attempts >= MAX_LOOKUP_ATTEMPTS) {
            logDiagnostic(() => `Stopped retrying an Orca task-list lookup after ${MAX_LOOKUP_ATTEMPTS} attempts; sessions in that run stay classified as workers.`)
          }
          return
        }
        if (page === null) {
          runLookupCache.set(runId, { status: 'permanent_failed' })
          return
        }
        runLookupCache.delete(runId)
        const seenIds = new Set<string>()
        for (const row of page.rows) {
          if (typeof row?.id !== 'string' || !row.id.trim()) continue
          const id = row.id.trim()
          seenIds.add(id)
          if (typeof row.spec === 'string') {
            taskCache.set(id, { status: 'resolved', isMain: isMainSessionSpec(row.spec), title: taskTitle(row, row.spec) })
          } else if (taskCache.get(id)?.status !== 'resolved' && (!taskCache.has(id) || initialTaskIds.has(id))) {
            recordTransientFailure(taskCache, id)
          }
        }
        for (const requestedId of initialTaskIds) {
          if (!seenIds.has(requestedId) && taskCache.get(requestedId)?.status !== 'resolved') {
            recordTransientFailure(taskCache, requestedId)
          }
        }
      })
    }

    async function classifyAgents(
      agents: readonly (Omit<Agent, 'sessionId'> & { sessionId?: string | null })[],
      dispatches: ReadonlyMap<string, CachedDispatch>,
      signal: AbortSignal,
      includeAttention = false
    ): Promise<boolean[]> {
      const focusTerminals = new Set(agents.flatMap(({ terminalId }) => terminalId != null ? [terminalId] : []))
      const hasTaskChat = agents.some((row) => row.terminalId === null && row.task != null)
      const dispatchesByTerminal = new Map<string, CachedDispatch[]>()
      const chatCandidates: CachedDispatch[] = []
      const relevant: CachedDispatch[] = []

      for (const dispatch of dispatches.values()) {
        let isRelevant = false
        if (dispatch.terminal != null && focusTerminals.has(dispatch.terminal)) {
          const list = dispatchesByTerminal.get(dispatch.terminal) ?? []
          list.push(dispatch)
          dispatchesByTerminal.set(dispatch.terminal, list)
          isRelevant = true
        }
        if (isChatCandidateDispatch(dispatch)) {
          chatCandidates.push(dispatch)
          if (hasTaskChat) isRelevant = true
        }
        if (includeAttention && dispatch.state != null && isActiveDispatch(dispatch.state) &&
            hasWorkerAttention(dispatch.attention)) {
          isRelevant = true
        }
        if (isRelevant) relevant.push(dispatch)
      }

      const now = Date.now()
      const needShow = new Set<string>()
      for (const dispatch of relevant) {
        if (!dispatch.taskId || !canAttemptLookup(taskCache.get(dispatch.taskId), now) || !isValidOrcaId(dispatch.dispatchId)) continue
        if (inFlightShows.has(dispatch.dispatchId) || canAttemptLookup(dispatchRunCache.get(dispatch.dispatchId), now)) {
          needShow.add(dispatch.dispatchId)
        }
      }

      let cli: { bin: string | undefined; env: Env } | undefined
      const runBatch = async <T>(items: T[], work: (item: T, bin: string, cliEnv: Env) => Promise<void>) => {
        if (!items.length) return
        if (!cli) {
          const cliEnv = isolatedEnv()
          cli = { env: cliEnv, bin: await resolveOrca(cliEnv) }
        }
        const { bin, env: cliEnv } = cli
        if (bin) await raceWithAbort(Promise.all(items.map((item) => work(item, bin, cliEnv))), signal)
      }

      await runBatch([...needShow], ensureDispatchRun)

      const afterShowNow = Date.now()
      const needTasksByRun = new Map<string, Set<string>>()
      for (const dispatch of relevant) {
        if (!dispatch.taskId || !canAttemptLookup(taskCache.get(dispatch.taskId), afterShowNow)) continue
        const runEntry = dispatchRunCache.get(dispatch.dispatchId)
        if (runEntry?.status !== 'resolved') continue
        const { runId } = runEntry
        if (inFlightTaskLists.has(runId) || canAttemptLookup(runLookupCache.get(runId), afterShowNow)) {
          const set = needTasksByRun.get(runId) ?? new Set<string>()
          set.add(dispatch.taskId)
          needTasksByRun.set(runId, set)
        }
      }

      await runBatch([...needTasksByRun], ([runId, taskIds], bin, cliEnv) => ensureRunTasks(runId, [...taskIds], bin, cliEnv))

      const resolvedChatCandidates: ResolvedTask[] = []
      for (const dispatch of chatCandidates) {
        const classified = dispatch.taskId ? taskCache.get(dispatch.taskId) : undefined
        if (classified?.status === 'resolved') resolvedChatCandidates.push(classified)
      }

      return agents.map((row) => {
        if (row.terminalId != null) {
          const terminalDispatches = dispatchesByTerminal.get(row.terminalId) ?? []
          return terminalDispatches.length === 0 ? row.task != null : isTerminalWorker(terminalDispatches, taskCache)
        }
        if (row.task == null) return false
        const rowTitle = normalizeTitle(row.task.title)
        const matched = rowTitle
          ? resolvedChatCandidates.filter((c) => c.title === rowTitle || ellipsize(c.title, 80) === rowTitle)
          : []
        return matched.length === 0 || matched.some((c) => !c.isMain)
      })
    }

    const runCache = new Map<string, { tasks: RawTask[]; dispatches: RawDispatch[] }>()

    function formatWorkerError(command: string | null, error: unknown): string {
      const cleaned = message(error)
        .replace(new RegExp(SESSION_UUID.source, 'gi'), '[session]')
        .replace(/\btask_[a-z0-9]+\b/gi, '[task]')
        .replace(/[\p{Cc}\p{Zl}\p{Zp}\s]+/gu, ' ')
        .trim() || 'Unknown error.'
      return ellipsize(command ? `${command}: ${cleaned}` : cleaned, 160)
    }

    async function dashboardRuns(
      coordinatorIds: Set<string>,
      ownRunCoordinators: ReadonlyMap<string, ReadonlySet<string>>,
      signal: AbortSignal
    ) {
      const runs: RawRun[] = []
      const tasks: RawTask[] = []
      const dispatches: RawDispatch[] = []
      const unsettledRunIds = new Set<string>()
      const failed = new Map<string, string>()
      let listError: string | undefined
      let command: string | null = null
      try {
        const cliEnv = isolatedEnv()
        const executable = await resolveOrca(cliEnv)
        if (!executable) throw new Error('Orca executable not found.')
        const runCli = (argv: readonly string[]) => {
          signal.throwIfAborted()
          return runExecutable(executable, argv, cliEnv, signal, TIMEOUT_MS)
        }
        command = 'run-list'
        const listed: RawRun[] = []
        const cursors = new Set<string>()
        let args = RUN_LIST
        while (true) {
          const page = await dashboardList<RawRun>(runCli, args, 'runs')
          if (!page) break
          for (const row of page.rows) {
            if (typeof row?.id !== 'string' || !row.id || row.id.startsWith('-')) continue
            listed.push({ id: row.id, objective: row.objective, created_at: row.created_at,
              coordinator_handle: row.coordinator_handle })
          }
          if (page.cursor == null) break
          const cursor = String(page.cursor)
          if (cursors.has(cursor)) throw new Error('Orca CLI repeated a run cursor.')
          cursors.add(cursor)
          args = [...RUN_LIST, '--cursor', cursor]
        }
        const activeKnownRuns = new Set<string>()
        for (const dispatch of cachedDispatches.values()) {
          if (dispatch.state == null || !isActiveDispatch(dispatch.state)) continue
          const entry = dispatchRunCache.get(dispatch.dispatchId)
          if (entry?.status === 'resolved') activeKnownRuns.add(entry.runId)
        }
        const selected = new Set<string>()
        const owned = [...new Map(listed.filter((row) =>
          (row.coordinator_handle != null && coordinatorIds.has(row.coordinator_handle)) ||
          ownRunCoordinators.has(row.id)
        ).map((row) => [row.id, row])).values()]
          .sort((a, b) => (parseOrcaTime(b.created_at) ?? -Infinity) - (parseOrcaTime(a.created_at) ?? -Infinity))
        for (const coordinator of coordinatorIds) {
          for (const row of owned.filter((run) => run.coordinator_handle === coordinator).slice(0, DASHBOARD_RUN_LIMIT)) {
            selected.add(row.id)
          }
        }
        for (const row of owned) {
          if (ownRunCoordinators.has(row.id) ||
              runCache.get(row.id)?.dispatches.some(({ state }) => isActiveDispatch(state)) ||
              activeKnownRuns.has(row.id)) {
            selected.add(row.id)
          }
        }

        const refreshed = await Promise.all(owned.filter(({ id }) => selected.has(id)).map(async (row) => {
          const id = row.id
          const [taskResult, workerResult] = await Promise.allSettled([
            dashboardList<RawTask>(runCli, ['orchestration', 'task-list', '--environment', 'local',
              '--run', id, '--json', '--full'], 'tasks', id).then((page) =>
              // Keep only the fields the pure derivations consume; never expose spec text in State or logs.
              page && page.rows.map(({ id, task_title, status, created_at, completed_at,
                created_by_terminal_handle, run_id, result, spec }) =>
                ({ id, task_title, status, created_at, completed_at, created_by_terminal_handle, run_id, result, spec }))),
            scopedDispatches(runCli, id, runCache.get(id)?.dispatches ?? [])
          ])
          const runTasks = taskResult.status === 'fulfilled' ? taskResult.value : undefined
          const runWorkers = workerResult.status === 'fulfilled' ? workerResult.value : undefined
          if (runTasks === null || runWorkers === null) {
            runCache.delete(id)
            return null
          }
          if (!runTasks || !runWorkers || runWorkers.some(({ state }) => isActiveDispatch(state))) unsettledRunIds.add(id)
          const data = { tasks: runTasks ?? [], dispatches: runWorkers ?? [] }
          if (runTasks && runWorkers) runCache.set(id, data)
          else {
            const detail = taskResult.status === 'rejected'
              ? formatWorkerError('task-list', taskResult.reason)
              : workerResult.status === 'rejected'
                ? formatWorkerError('worker-list', workerResult.reason)
                : 'Unknown error.'
            const affected = new Set(ownRunCoordinators.get(id))
            if (row.coordinator_handle && coordinatorIds.has(row.coordinator_handle)) {
              affected.add(row.coordinator_handle)
            }
            for (const coordinator of affected) {
              if (!failed.has(coordinator)) failed.set(coordinator, detail)
            }
          }
          return { row, data }
        }))
        for (const item of refreshed) {
          if (!item) continue
          runs.push(item.row)
          tasks.push(...item.data.tasks)
          dispatches.push(...item.data.dispatches)
        }
        for (const row of owned) {
          if (selected.has(row.id)) continue
          const cached = runCache.get(row.id)
          if (!cached) continue
          runs.push(row)
          tasks.push(...cached.tasks)
          dispatches.push(...cached.dispatches)
          if (cached.dispatches.some(({ state }) => isActiveDispatch(state))) unsettledRunIds.add(row.id)
        }
        const listedIds = new Set(listed.map(({ id }) => id))
        for (const id of runCache.keys()) if (!listedIds.has(id)) runCache.delete(id)
      } catch (error) {
        listError = formatWorkerError(command, error)
      }
      return { runs, tasks, dispatches, unsettledRunIds, failed, listError }
    }

    async function scopedDispatches(
      runCli: (argv: readonly string[]) => Promise<{ stdout: string }>, id: string, cached: RawDispatch[]
    ): Promise<RawDispatch[] | null> {
      const known = new Set(cached.map(({ dispatchId }) => dispatchId))
      const stillActive = new Set(cached.filter(({ state }) => isActiveDispatch(state)).map(({ dispatchId }) => dispatchId))
      const argv = ['orchestration', 'worker-list', '--environment', 'local', '--run', id, '--json']
      const cursors = new Set<string>()
      const fresh = new Map<string, RawDispatch>()
      let cursor: string | undefined
      let reachedKnown = false
      do {
        const page = await dashboardList<RawDispatch>(runCli, cursor ? [...argv, '--cursor', cursor] : argv, 'workers', id)
        if (!page) return null
        for (const { dispatchId, taskId, state, agent, terminal, workspace, attention } of page.rows) {
          if (typeof dispatchId !== 'string' || typeof taskId !== 'string' || typeof state !== 'string' ||
              (attention != null && !Array.isArray(attention))) throw new Error('Invalid dashboard dispatch row.')
          if (known.has(dispatchId)) reachedKnown = true
          stillActive.delete(dispatchId)
          fresh.set(dispatchId, { dispatchId, taskId, state, agent, terminal, workspace, attention })
        }
        cursor = typeof page.cursor === 'string' && page.cursor ? page.cursor : undefined
        if (cursor) {
          if (cursors.has(cursor)) throw new Error('Orca CLI repeated a dispatch cursor.')
          cursors.add(cursor)
        }
      } while (cursor && (!reachedKnown || stillActive.size > 0))
      // Only reuse older settled rows when an incremental cutoff was reached.
      if (cursor) for (const row of cached) if (!fresh.has(row.dispatchId)) fresh.set(row.dispatchId, row)
      return [...fresh.values()]
    }

    async function workspaceRoot(signal: AbortSignal) {
      try {
        const context = await orca.host.call('workspace.readContext', undefined, { signal })
        if (context?.workspaceId) {
          const { workspaces } = await orca.host.call('workspace.list', undefined, { signal })
          const matched = workspaces.find(({ id }) => id === context.workspaceId)
          if (matched?.hostId && matched.hostId !== 'local') return { remote: true }
          if (matched && isAbsolute(matched.path)) return { root: matched.path, branch: context.branch }
        }
      } catch {
        // A scoped dispatch may still identify the local workspace.
      }
      return {}
    }

    async function workspaceData(root: string, fallbackBranch: string | undefined, signal: AbortSignal) {
      const gitEnv = { ...isolatedEnv(), GIT_OPTIONAL_LOCKS: '0',
        GIT_CONFIG_COUNT: '1', GIT_CONFIG_KEY_0: 'core.fsmonitor', GIT_CONFIG_VALUE_0: 'false' }
      const branch = async () => {
        signal.throwIfAborted()
        return (await runExecutable('git', ['-C', root, 'branch', '--show-current'], gitEnv, signal, TIMEOUT_MS)).stdout
      }
      try {
        const [docs, name] = await Promise.all([
          featureDocs(root, signal),
          branch().catch(() => fallbackBranch ?? '')
        ])
        return { docs, branch: name.trim() }
      } catch (error) {
        if (signal.aborted) throw error
        return null
      }
    }

    function resolveChatCoordinator(
      row: AgentRow & SessionTarget, focusedRoot: string | undefined
    ): { coordinatorId: string; ownRunId: string; ownDispatchId: string } | null {
      if (!focusedRoot || row.task == null) return null
      const rowTitle = normalizeTitle(row.task.title)
      if (!rowTitle) return null
      let match: CachedDispatch | undefined
      for (const dispatch of cachedDispatches.values()) {
        if (!isChatCandidateDispatch(dispatch)) continue
        const classified = dispatch.taskId ? taskCache.get(dispatch.taskId) : undefined
        if (classified?.status !== 'resolved' || !classified.isMain) continue
        if (classified.title !== rowTitle && ellipsize(classified.title, 80) !== rowTitle) continue
        if (dispatchRoot(dispatch.workspace) !== focusedRoot) continue
        if (match) return null
        match = dispatch
      }
      if (!match?.terminal) return null
      const runEntry = dispatchRunCache.get(match.dispatchId)
      if (runEntry?.status !== 'resolved') return null
      return { coordinatorId: match.terminal, ownRunId: runEntry.runId, ownDispatchId: match.dispatchId }
    }

    async function dashboardsFor(
      snapshot: State, sessionBoundaries: ReadonlyMap<string, number>, signal: AbortSignal
    ): Promise<Record<string, Dashboard>> {
      const rows = coordinators(snapshot)
      if (!rows.length) return {}
      const deadline = AbortSignal.any([signal, AbortSignal.timeout(DASHBOARD_TIMEOUT_MS)])
      const workspaces = new Map<string, ReturnType<typeof workspaceData>>()
      const ownershipByRoot = new Map<string, FeatureOwnership>()
      function loadWorkspace(root: string, branch?: string) {
        let data = workspaces.get(root)
        if (!data) {
          data = workspaceData(root, branch, deadline)
          workspaces.set(root, data)
        }
        return data
      }
      const workspace = await workspaceRoot(deadline)
      if (workspace.root) void loadWorkspace(workspace.root, workspace.branch)

      const resolvedByRow = new Map<AgentRow & SessionTarget, { coordinatorId: string } | null>()
      const coordinatorIds = new Set<string>()
      const ownRunCoordinators = new Map<string, Set<string>>()
      const ownChatDispatchIds = new Set<string>()
      for (const row of rows) {
        if (row.terminalId) {
          resolvedByRow.set(row, { coordinatorId: row.terminalId })
          coordinatorIds.add(row.terminalId)
          continue
        }
        const chat = resolveChatCoordinator(row, workspace.root)
        if (!chat) {
          resolvedByRow.set(row, null)
          continue
        }
        resolvedByRow.set(row, { coordinatorId: chat.coordinatorId })
        coordinatorIds.add(chat.coordinatorId)
        ownChatDispatchIds.add(chat.ownDispatchId)
        const set = ownRunCoordinators.get(chat.ownRunId) ?? new Set<string>()
        set.add(chat.coordinatorId)
        ownRunCoordinators.set(chat.ownRunId, set)
      }

      const sources = coordinatorIds.size > 0
        ? await dashboardRuns(coordinatorIds, ownRunCoordinators, deadline)
        : {
            runs: [] as RawRun[], tasks: [] as RawTask[], dispatches: [] as RawDispatch[],
            unsettledRunIds: new Set<string>(), failed: new Map<string, string>(), listError: undefined as string | undefined
          }
      const { runs, tasks, dispatches, unsettledRunIds, failed, listError } = sources
      const hidden = hiddenDashboardWork(runs, tasks, dispatches, Date.now(), unsettledRunIds)
      const openSessions = [...coordinatorIds]
      const knownSessions = new Set<string>(coordinatorIds)
      for (const agent of snapshot.agents) {
        if (agent.terminalId != null) knownSessions.add(agent.terminalId)
      }
      const nonWorkerTerminals = new Set(
        snapshot.agents.flatMap((agent) => !agent.isWorker && agent.terminalId != null ? [agent.terminalId] : [])
      )
      const nonWorkerDispatchIds = new Set([
        ...ownChatDispatchIds,
        ...dispatches.flatMap((dispatch) =>
          dispatch.terminal != null && nonWorkerTerminals.has(dispatch.terminal) ? [dispatch.dispatchId] : [])
      ])
      const entries = await Promise.all(rows.map(async (row): Promise<[string, Dashboard]> => {
        const key = dashboardKey(row)
        const resolved = resolvedByRow.get(row) ?? null
        let dashboard: Dashboard
        let root: string | undefined
        let ownershipSession: string

        if (!resolved) {
          dashboard = { key, attention: attentionItems(row, []), feature: null, errors: {} }
          root = workspace.root
          ownershipSession = ''
        } else {
          const { coordinatorId } = resolved
          const sessionBoundary = sessionBoundaries.get(coordinatorId)
          const { workers, workspaceCandidates } = workerRows({
            dispatches, tasks, agents: snapshot.agents, coordinator: coordinatorId, runs, hidden, sessionBoundary,
            knownSessions
          })
          const attentionWorkers = workers.filter(({ dispatchId }) => !nonWorkerDispatchIds.has(dispatchId))
          dashboard = {
            key, attention: attentionItems(row, attentionWorkers), feature: null, errors: {}
          }
          const workerError = listError ?? failed.get(coordinatorId)
          if (workerError) {
            dashboard.errors.workers = `Could not load all Orca work for this session; Needs you may be incomplete: ${workerError}`
          }
          root = workspace.root ?? (!workspace.remote ? [...workspaceCandidates]
            .map(dispatchRoot).find((path) => path !== undefined) : undefined)
          ownershipSession = coordinatorId
        }

        if (!root) {
          dashboard.errors.workspace = 'Workspace path is unavailable.'
          return [key, dashboard]
        }
        const featureSource = await loadWorkspace(root, workspace.branch)
        if (featureSource) {
          let owners = ownershipByRoot.get(root)
          if (!owners) {
            owners = featureOwners({
              docs: featureSource.docs, tasks, runs, openSessions, hidden, sessionBoundaries
            })
            ownershipByRoot.set(root, owners)
          }
          dashboard.feature = selectFeatureDoc(featureSource.docs, featureSource.branch, {
            owners, session: ownershipSession
          })
        } else {
          dashboard.errors.feature = 'Could not read feature documents for this workspace.'
        }
        return [key, dashboard]
      }))
      return Object.fromEntries(entries)
    }

    async function readState(
      signal: AbortSignal, includeProfiles: boolean, includeDashboards: boolean, includeAttention: boolean
    ): Promise<StatusSnapshot> {
      try {
        const [listed, script] = await Promise.all([getAgents(signal), getScript()])
        const cleanEnv = isolatedEnv()
        const dispatches = await getDispatches(signal, includeAttention)
        const workerCheckError = typeof dispatches === 'string' ? dispatches : undefined
        const listedAgents = listed.agents.map(({ terminalId, title, agent, state, stateStartedAt, sessionId, task }) => ({
          terminalId, title, agent, state, stateStartedAt, sessionId: sessionId ?? null,
          ...(task != null ? { task: { title: task.title } } : {})
        }))
        const workerFlags = typeof dispatches === 'string'
          ? undefined
          : await classifyAgents(listedAgents, dispatches.dispatches, signal, includeAttention)
        const [profiles, agents] = await Promise.all([
          includeProfiles && !workerCheckError && 'path' in script
            ? readJson<ProfileList>(run, script.path, 'list', cleanEnv, signal) : null,
          Promise.all(listedAgents.map((row, index) =>
            agentRow(row, workerFlags ? workerFlags[index] : (workerCheckError ?? ''), script, cleanEnv, run, signal)
          ))
        ])
        const snapshot: State = { script, profiles, agents, ...(workerCheckError ? { workerCheckError } : {}) }
        if (includeDashboards && !workerCheckError) {
          snapshot.dashboards = await dashboardsFor(snapshot, listed.sessionBoundaries, signal)
        }
        return { snapshot, activeDispatches: typeof dispatches === 'string' ? undefined : dispatches.activeDispatches }
      } catch (cause) {
        const error = message(cause)
        return { snapshot: { script: { error }, profiles: null, agents: [], error } }
      }
    }

    async function state(signal: AbortSignal, includeProfiles = true): Promise<State> {
      return (await readState(signal, includeProfiles, includeProfiles, false)).snapshot
    }

    const lifetime = new AbortController()
    const blockedAlerts = createBlockedAlertTracker()
    let focusedTerminalWaits = new Set<string>()
    let panelOpenError: string | undefined
    let refreshing: Promise<void> | undefined
    let refreshAgain = false
    let panelLoaded = false
    let panelStateDue = false
    let panelReading = false
    let bindingChanges = 0
    let postWindow: ReturnType<typeof setTimeout> | undefined
    let waitingState: State | undefined

    // A state that arrives inside the window replaces the waiting one, which is posted when the window closes.
    function postState(next: State) {
      waitingState = next
      if (!postWindow) flushState()
    }

    function flushState() {
      const next = waitingState
      waitingState = undefined
      postWindow = undefined
      if (!next) return
      try {
        orca.panels.post('state', next)
      } catch {
        logDiagnostic(() => 'Could not post the odd-flow panel state.')
      }
      postWindow = setTimeout(flushState, PANEL_POST_INTERVAL_MS)
    }

    // Runs apart from refreshStatus so a slow panel read never holds back the status bar or alerts.
    async function refreshPanel() {
      if (panelReading) return
      panelReading = true
      const { signal } = lifetime
      try {
        while (panelStateDue && !signal.aborted) {
          panelStateDue = false
          const changesBeforeRead = bindingChanges
          const next = await state(signal)
          if (!signal.aborted && changesBeforeRead === bindingChanges) postState(next)
        }
      } catch {
        if (!signal.aborted) logDiagnostic(() => 'Could not refresh the odd-flow panel.')
      } finally {
        panelReading = false
      }
    }

    function refreshStatus(snapshot?: StatusSnapshot): Promise<void> {
      const { signal } = lifetime
      if (signal.aborted) return Promise.resolve()
      if (refreshing) {
        // Focus or a binding might have changed after the current read began.
        refreshAgain = true
        return refreshing
      }
      refreshing = (async () => {
        try {
          for (let round = 0; round < MAX_STATUS_REFRESH_ROUNDS; round++) {
            refreshAgain = false
            const current = await (snapshot ?? readState(signal, false, false, true))
            snapshot = undefined
            if (signal.aborted) return
            const { activeDispatches } = current
            const { agents, error, workerCheckError } = current.snapshot
            const rows = coordinators(current.snapshot)
            const complete = !error && !workerCheckError && activeDispatches !== undefined
            const workers = complete ? workerAttention(agents, activeDispatches, taskCache) : []
            const status = statusFor(current.snapshot, rows, workers, panelOpenError)
            try {
              await orca.host.call('statusBar.update', {
                id: STATUS_ID, ...status,
                text: ellipsize(status.text, STATUS_TEXT_LIMIT), tooltip: ellipsize(status.tooltip, STATUS_TOOLTIP_LIMIT)
              }, { signal })
            } catch (error) {
              if (!signal.aborted) logHostFailure('Could not update odd-flow status:', error, agents)
            }
            if (complete && !signal.aborted) {
              const visibleWorkerTerminals = new Set(
                agents.flatMap((row) => row.terminalId !== null && row.isWorker === true ? [row.terminalId] : [])
              )
              const waitingDispatchIds = new Set(
                workers.filter((worker) => isNeedsHumanState(worker.state)).map(({ dispatchId }) => dispatchId)
              )
              const retain = new Set<string>()
              const nextTerminalWaits = new Set<string>()
              for (const { dispatchId, terminal } of activeDispatches) {
                if (waitingDispatchIds.has(dispatchId)) {
                  nextTerminalWaits.add(dispatchId)
                } else if (focusedTerminalWaits.has(dispatchId) && (!terminal || !visibleWorkerTerminals.has(terminal))) {
                  nextTerminalWaits.add(dispatchId)
                  retain.add(dispatchId)
                }
              }
              focusedTerminalWaits = nextTerminalWaits
              const notifications = blockedAlerts.update(workers, undefined, retain)
              if (notifications.length) {
                void deliverBlockedAlerts(orca.host, notifications, {
                  signal, onError: (error) => logHostFailure('Could not show odd-flow worker notification:', error, agents)
                })
              }
            }
            void refreshPanel()
            if (!refreshAgain) break
          }
        } catch {
          if (!signal.aborted) logDiagnostic(() => 'Could not refresh odd-flow status.')
        } finally {
          refreshAgain = false
          refreshing = undefined
        }
      })()
      return refreshing
    }

    async function openPanel(signal: AbortSignal, trace: CommandTrace) {
      const panel: NonNullable<CommandTrace['panel']> = {}
      trace.panel = panel
      // External errors can contain child output or secrets. Keep them in the
      // command result and status bar, but log only the failed step or a local validation error.
      let diagnostic = 'Could not resolve the Orca executable.'
      function fail(detail: string): never {
        diagnostic = detail
        throw new Error(detail)
      }
      try {
        const cliEnv = isolatedEnv()
        delete cliEnv.ORCA_ENVIRONMENT
        delete cliEnv.ORCA_PAIRING_CODE
        const executable = await resolveOrca(cliEnv)
        if (!executable) fail('Orca executable not found.')
        diagnostic = 'Could not read the pluginKey setting.'
        const configured = await orca.settings.get('pluginKey')
        panel.source = configured === undefined ? 'detected' : 'setting'
        if (configured !== undefined && typeof configured !== 'string') {
          fail('The pluginKey setting must be a string.')
        }
        let key = configured?.trim()
        panel.source = key ? 'setting' : 'detected'
        if (!key) {
          diagnostic = 'Could not list installed plugins with the Orca CLI.'
          const { stdout } = await runExecutable(executable, ['plugin', 'list', '--json'], cliEnv, signal)
          const { plugins } = pluginResult(stdout)
          if (!Array.isArray(plugins)) fail('Orca CLI returned an invalid plugin list.')
          const matches = plugins.filter((entry) => typeof entry?.pluginKey === 'string' &&
            entry.pluginKey.endsWith(`.${PANEL_ID}`) && typeof entry.status === 'string' && entry.status !== 'disabled')
          if (matches.length !== 1) {
            fail(`Found ${matches.length} enabled ODD Flow plugins. Set pluginKey in Orca Settings.`)
          }
          key = matches[0].pluginKey as string
        }
        if (!key || key.startsWith('-')) fail('The pluginKey setting must name an installed plugin, not an option.')
        panel.key = key
        signal.throwIfAborted()
        diagnostic = 'The Orca CLI could not open the panel.'
        const { stdout } = await runExecutable(executable, ['plugin', 'open', key, '--panel', PANEL_ID, '--json'], cliEnv, signal)
        pluginResult(stdout)
        if (panelOpenError) {
          panelOpenError = undefined
          await refreshStatus()
        }
        return 'Opened the ODD Flow panel.'
      } catch (error) {
        panel.error = diagnostic
        const detail = `Could not open the ODD Flow panel: ${message(error)}`
        if (!signal.aborted) {
          panelOpenError = detail
          await refreshStatus()
        }
        return { error: detail }
      }
    }

    async function mutate(command: Mutation, input: unknown, signal: AbortSignal): Promise<MutationResult>
    async function mutate(command: Mutation, input: unknown, signal: AbortSignal, soleCoordinator: true): Promise<MutationOutcome>
    async function mutate(
      command: Mutation, input: unknown, signal: AbortSignal, soleCoordinator = false
    ): Promise<MutationOutcome> {
      if (!input || typeof input !== 'object') return { error: 'Invalid session request.' }
      const { agent, sessionId, profile, mode } = input as Record<string, unknown>
      if (!isAgentKind(agent)) return { error: 'Unsupported agent kind.' }
      if (typeof sessionId !== 'string' || !sessionId.trim()) {
        return { error: 'A session ID is required.' }
      }
      const args: string[] = []
      if (command === 'session-mode') {
        if (!isMode(mode)) return { error: 'Mode must be organic or full-delegation.' }
        args.push(mode)
      } else if (command === 'use') {
        if (typeof profile !== 'string' || !profile.trim()) return { error: 'A profile name is required.' }
        args.push('--', profile)
      }

      async function targetError(): Promise<MutationOutcome | undefined> {
        const { agents } = await getAgents(signal)
        const matches = agents.filter((row) => row.agent === agent && row.sessionId === sessionId)
        if (!matches.length) return soleCoordinator ? { openPanel: true }
          : { error: 'This agent session is not reported in the focused workspace.' }
        const dispatches = await getDispatches(signal)
        if (typeof dispatches === 'string') return soleCoordinator ? { openPanel: true }
          : { error: dispatches, workerCheckUnavailable: true }
        const workerFlags = await classifyAgents(agents, dispatches.dispatches, signal)
        if (matches.some((row) => workerFlags[agents.indexOf(row)])) {
          return soleCoordinator ? { openPanel: true } : { error: 'Dispatched worker sessions cannot be changed.' }
        }
        if (soleCoordinator && agents.filter((row, index) => hasSession(row) && !workerFlags[index]).length !== 1) {
          return { openPanel: true }
        }
      }
      try {
        const error = await targetError()
        if (error) return error
        const script = await getScript()
        if ('error' in script) return script
        const cleanEnv = isolatedEnv()
        if (command === 'use') {
          const profiles = await readJson<ProfileList>(run, script.path, 'list', cleanEnv, signal)
          if (typeof profiles === 'string') return { error: profiles }
          if (!profiles.profiles.some(({ name }) => name === profile)) {
            return { error: `Unknown profile: ${profile}.` }
          }
          // A workspace or session can change while Python reads the profile list.
          const error = await targetError()
          if (error) return error
        }
        await run(['-I', script.path, command, ...args], sessionEnv(cleanEnv, { agent, sessionId }), signal)
        // A panel state still being read or held for posting predates this change, so replace it.
        bindingChanges++
        if (panelReading || waitingState) panelStateDue = true
        waitingState = undefined
        const current = await readState(signal, true, !soleCoordinator, true)
        void refreshStatus(signal.aborted ? undefined : current)
        return { state: current.snapshot }
      } catch (cause) {
        return { error: `Could not run ${command}: ${message(cause)}` }
      }
    }

    function cliFailureMessage(error: unknown): string {
      if (error && typeof error === 'object' && 'stdout' in error && typeof error.stdout === 'string') {
        try {
          const parsed = JSON.parse(error.stdout)
          if (parsed?.ok === false && typeof parsed?.error?.message === 'string' && parsed.error.message.trim()) {
            return parsed.error.message.trim()
          }
        } catch {
          // Fall through to stderr/message.
        }
      }
      return message(error)
    }

    async function focusTerminal(input: unknown, signal: AbortSignal): Promise<{ error?: string }> {
      if (!input || typeof input !== 'object') return { error: 'Invalid terminal focus request.' }
      const { terminalId } = input as Record<string, unknown>
      if (!isValidOrcaId(terminalId)) return { error: 'A valid terminal ID is required.' }
      try {
        const { agents } = await getAgents(signal)
        const matches = agents.flatMap((row, index) => (row.terminalId === terminalId ? [{ row, index }] : []))
        if (!matches.length) {
          return { error: 'This terminal is not reported in the focused workspace.' }
        }
        const dispatches = await getDispatches(signal)
        if (typeof dispatches === 'string') {
          return { error: dispatches }
        }
        const workerFlags = await classifyAgents(agents, dispatches.dispatches, signal)
        if (!matches.some(({ row, index }) => workerFlags[index] && isNeedsHumanState(row.state))) {
          return { error: 'Only waiting or blocked worker terminals can be focused.' }
        }
        const cliEnv = isolatedEnv()
        const executable = await resolveOrca(cliEnv)
        if (!executable) return { error: 'Orca executable not found.' }
        const { stdout } = await runExecutable(
          executable, ['terminal', 'switch', '--terminal', terminalId, '--json'], cliEnv, signal, TIMEOUT_MS
        )
        pluginResult(stdout)
        return {}
      } catch (cause) {
        return { error: `Could not switch terminal: ${cliFailureMessage(cause)}` }
      }
    }

    orca.panels.handle('state', (_input, { signal }) => {
      panelLoaded = true
      return state(signal)
    })
    orca.panels.handle('use', (input, { signal }) => mutate('use', input, signal))
    orca.panels.handle('sessionMode', (input, { signal }) => mutate('session-mode', input, signal))
    orca.panels.handle('clear', (input, { signal }) => mutate('clear', input, signal))
    orca.panels.handle('focusTerminal', (input, { signal }) => focusTerminal(input, signal))
    orca.commands.register('odd-flow.openProfiles', (_args, { signal }) =>
      loggedCommand('odd-flow.openProfiles', signal, (trace) => openPanel(signal, trace)))
    orca.commands.register('odd-flow.toggleMode', (_args, { signal }) =>
      loggedCommand('odd-flow.toggleMode', signal, async (trace) => {
        const fallback = (reason: string) => {
          trace.branch = undefined
          trace.fallback = reason
          return openPanel(signal, trace)
        }
        trace.branch = 'could not read workspace state'
        const snapshot = await state(signal, false)
        if (snapshot.error) return { error: snapshot.error }
        const rows = coordinators(snapshot)
        if (snapshot.workerCheckError) return fallback('worker check unavailable')
        if (rows.length !== 1) return fallback(rows.length ? 'several coordinators' : 'zero coordinators')
        const { agent, sessionId } = rows[0]
        trace.branch = 'could not read current mode'
        const odd = readableShow(rows[0].odd)
        if ('error' in odd) return odd
        const mode = odd.mode === 'organic' ? 'full-delegation' : 'organic'
        trace.branch = `could not switch to ${mode}`
        const result = await mutate('session-mode', { agent, sessionId, mode }, signal, true)
        if ('openPanel' in result) return fallback('coordinator re-check')
        if (result.error) return { error: result.error }
        trace.branch = `switched to ${mode}`
        return `Switched odd-flow mode to ${mode}.`
      }))
    const refreshOnEvent = () => {
      panelStateDue = panelLoaded
      void refreshStatus()
    }
    orca.events.on('agent.status.changed', refreshOnEvent)
    orca.events.on('workspace.changed', refreshOnEvent)
    const launchHook = orca.hooks?.on('agent.launch.before', async (event, next) => {
      const command = await commandWithWorkerEngramDisabled(event, {
        isolatedEnv, resolveOrca, runExecutable, env, home, platform,
        log: (text) => logDiagnostic(() => text)
      })
      if (command !== undefined) return next({ ...event, command })
    })
    const stopRefresh = scheduleRefresh(refreshStatus)
    return () => {
      launchHook?.dispose()
      lifetime.abort()
      stopRefresh()
      clearTimeout(postWindow)
    }
  }
}

let stop: (() => void) | undefined
export default function activate(orca: OrcaWorkerApi): void {
  if (process.platform === 'win32') windowsTokenDirectoryChecker.start()
  orca.hooks.on('agent.prompt.before', async (event, next) => {
    const prompt = await promptWithWorkerMarker(event, { stateDir: process.env.ODD_FLOW_STATE_DIR, log: (message) => orca.log(message) })
    if (prompt !== undefined) return next({ ...event, prompt })
  })
  stop = createWorker()(orca)
}

export async function deactivate(): Promise<void> {
  stop?.()
  stop = undefined
  await windowsTokenDirectoryChecker.stop()
}
