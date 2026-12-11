import { readFile } from 'node:fs/promises'
import { posix, win32 } from 'node:path'
import { fileURLToPath } from 'node:url'
import type { PluginHooks } from 'orca/host'
import { isMainSessionSpec } from './prompt-hook.ts'
import { isFile } from './script.ts'

export type LaunchEvent = PluginHooks['agent.launch.before']['event']
type Env = Record<string, string | undefined>
type ExecutableRunner = (
  executable: string, argv: readonly string[], env: Env, signal?: AbortSignal, timeout?: number
) => Promise<{ stdout: string; stderr: string }>

export type LaunchHookOptions = {
  isolatedEnv: () => Env
  resolveOrca: (env: Env) => Promise<string | undefined>
  runExecutable: ExecutableRunner
  env: Env
  home: string
  platform: NodeJS.Platform
  now?: () => number
  isFile?: (path: string) => Promise<boolean>
  claudeSettingsPath?: string
  log?: (message: string) => void
}

const LAUNCH_HOOK_TIMEOUT_MS = 1800
const WORKER_LIST = ['orchestration', 'worker-list', '--environment', 'local', '--json']
const WORKER_SHOW_PREFIX = ['orchestration', 'worker-show', '--environment', 'local', '--dispatch']
const WORKER_SHOW_FULL_SUFFIX = ['--json', '--full']
const WORKER_SHOW_CONCISE_SUFFIX = ['--json']
const TASK_LIST_PREFIX = ['orchestration', 'task-list', '--environment', 'local', '--run']
const TASK_LIST_SUFFIX = ['--json', '--full']
const BUNDLED_CLAUDE_SETTINGS = fileURLToPath(new URL('../claude-worker-settings.json', import.meta.url))
const CLAUDE_SETTINGS_FLAG = /(?:^|\s)--settings(?:\s|=|$)/
const UNSAFE_COMMAND_CHARS = /[\r\n\0]/
const UNSAFE_WIN32_CHARS = /["`$%!]/

function asRecord(value: unknown): Record<string, unknown> | undefined {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    ? value as Record<string, unknown>
    : undefined
}

function validOrcaId(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined
  const trimmed = value.trim()
  return trimmed.length > 0 && !trimmed.startsWith('-') ? trimmed : undefined
}

function extractShownIds(result: unknown): {
  rawRunId: unknown
  rawTaskId: unknown
  agentTerminalHandle: unknown
} {
  const root = asRecord(result)
  const worker = asRecord(root?.worker)
  const dispatch = asRecord(root?.dispatch)
  const projection = asRecord(root?.projection)
  return {
    rawRunId: root?.runId ?? worker?.runId ?? dispatch?.runId ?? projection?.runId,
    rawTaskId: root?.taskId ?? worker?.taskId ?? dispatch?.taskId ?? dispatch?.task_id ?? projection?.taskId,
    agentTerminalHandle: worker?.agentTerminalHandle
  }
}

function matchesEventAgent(value: unknown, expected: 'claude' | 'codex'): boolean {
  return typeof value === 'string' && (value === expected || value.startsWith(`${expected}/`))
}

function quoteSettingsPath(settingsPath: string, platform: NodeJS.Platform): string | undefined {
  if (UNSAFE_COMMAND_CHARS.test(settingsPath)) return undefined
  if (platform === 'win32') {
    if (UNSAFE_WIN32_CHARS.test(settingsPath)) return undefined
    return `"${settingsPath}"`
  }
  return `'${settingsPath.replace(/'/g, "'\\''")}'`
}

function workspaceRootPath(workspaceId: string, platform: NodeJS.Platform): string | undefined {
  const separator = workspaceId.indexOf('::')
  if (separator < 1) return undefined
  const root = workspaceId.slice(separator + 2)
  const pathOps = platform === 'win32' ? win32 : posix
  return pathOps.isAbsolute(root) ? root : undefined
}

const CODEX_MCP_ENGRAM_TABLE = /^[ \t]*\[[ \t]*(?:"mcp_servers"|'mcp_servers'|mcp_servers)[ \t]*\.[ \t]*(?:"engram"|'engram'|engram)(?:[ \t]*\.[^\r\n#\]]*)?[ \t]*\][ \t]*(?:#[^\r\n]*)?\r?$/m
const CODEX_MCP_ENGRAM_KEY = /^[ \t]*(?:"mcp_servers"|'mcp_servers'|mcp_servers)[ \t]*\.[ \t]*(?:"engram"|'engram'|engram)(?:[ \t]*\.[^\r\n#=]*)?[ \t]*=/m

function hasCodexMcpEngram(toml: string): boolean {
  if (CODEX_MCP_ENGRAM_TABLE.test(toml)) return true
  const firstTable = toml.search(/^[ \t]*\[/m)
  return CODEX_MCP_ENGRAM_KEY.test(firstTable === -1 ? toml : toml.slice(0, firstTable))
}

async function isCodexMcpEngramConfigured(
  workspaceId: string, env: Env, home: string, platform: NodeJS.Platform
): Promise<boolean> {
  const pathOps = platform === 'win32' ? win32 : posix
  const codexHome = env.CODEX_HOME?.trim()
  const candidates = [
    codexHome ? pathOps.resolve(codexHome, 'config.toml') : pathOps.join(home, '.codex', 'config.toml')
  ]
  const workspaceRoot = workspaceRootPath(workspaceId, platform)
  if (workspaceRoot) candidates.push(pathOps.join(workspaceRoot, '.codex', 'config.toml'))

  for (const configPath of candidates) {
    const content = await readFile(configPath, 'utf8').catch(() => undefined)
    if (content !== undefined && hasCodexMcpEngram(content)) return true
  }
  return false
}

export async function commandWithWorkerEngramDisabled(
  event: LaunchEvent, options: LaunchHookOptions
): Promise<string | undefined> {
  try {
    if ((event.agent !== 'claude' && event.agent !== 'codex') ||
        typeof event.command !== 'string' || !event.command.trim() ||
        typeof event.workspaceId !== 'string' || !event.workspaceId.trim()) {
      return undefined
    }
    if (UNSAFE_COMMAND_CHARS.test(event.command)) return undefined
    if (event.agent === 'claude' && CLAUDE_SETTINGS_FLAG.test(event.command)) return undefined
    if (event.agent === 'codex' && (
      event.command.includes('plugins.engram@engram.enabled') ||
      event.command.includes('plugins."engram@engram".enabled')
    )) {
      return undefined
    }

    const now = options.now ?? (() => performance.now())
    const deadline = now() + LAUNCH_HOOK_TIMEOUT_MS
    const cliEnv = { ...options.isolatedEnv() }
    delete cliEnv.ORCA_ENVIRONMENT
    delete cliEnv.ORCA_PAIRING_CODE
    const executable = await options.resolveOrca(cliEnv)
    if (!executable) return undefined

    const runTasksCache = new Map<string, unknown[]>()
    const isExactTerminal = (row: Record<string, unknown>, agentTerminalHandle?: unknown): boolean =>
      event.terminalId !== undefined &&
      (row.terminal === event.terminalId || agentTerminalHandle === event.terminalId)

    // Any lookup error, timeout, or ID mismatch returns false so matched dispatches fail closed (Engram disabled).
    async function isMainSessionDispatch(
      row: Record<string, unknown>,
      preloadedShown?: unknown
    ): Promise<{ isMain: boolean; agentTerminalHandle?: unknown }> {
      try {
        const dispatchId = validOrcaId(row.dispatchId)
        if (!dispatchId) return { isMain: false }

        const rowTaskId = validOrcaId(row.taskId)
        if (row.taskId != null && !rowTaskId) return { isMain: false }
        const rowRunId = validOrcaId(row.runId)
        if (row.runId != null && !rowRunId) return { isMain: false }

        let runId = rowRunId
        let taskId = rowTaskId
        let agentTerminalHandle: unknown

        if (preloadedShown !== undefined || !runId || !taskId) {
          let shownResult = preloadedShown
          if (shownResult === undefined) {
            const showRemaining = Math.floor(deadline - now())
            if (showRemaining <= 0) return { isMain: false }
            const { stdout: showStdout } = await options.runExecutable(
              executable!,
              [...WORKER_SHOW_PREFIX, dispatchId, ...WORKER_SHOW_CONCISE_SUFFIX],
              cliEnv,
              undefined,
              showRemaining
            )
            const shown = JSON.parse(showStdout)
            if (shown?.ok !== true) return { isMain: false }
            shownResult = shown.result
          }

          const shownIds = extractShownIds(shownResult)
          agentTerminalHandle = shownIds.agentTerminalHandle
          const shownRunId = validOrcaId(shownIds.rawRunId)
          const shownTaskId = validOrcaId(shownIds.rawTaskId)
          if (shownIds.rawRunId != null && !shownRunId) return { isMain: false }
          if (shownIds.rawTaskId != null && !shownTaskId) return { isMain: false }
          if (rowRunId && shownRunId && rowRunId !== shownRunId) return { isMain: false }
          if (rowTaskId && shownTaskId && rowTaskId !== shownTaskId) return { isMain: false }
          runId = shownRunId ?? rowRunId
          taskId = shownTaskId ?? rowTaskId
        }

        if (!runId || !taskId) return { isMain: false }

        let tasks = runTasksCache.get(runId)
        if (!tasks) {
          const taskRemaining = Math.floor(deadline - now())
          if (taskRemaining <= 0) return { isMain: false }
          const { stdout: taskStdout } = await options.runExecutable(
            executable!,
            [...TASK_LIST_PREFIX, runId, ...TASK_LIST_SUFFIX],
            cliEnv,
            undefined,
            taskRemaining
          )
          const parsedTasks = JSON.parse(taskStdout)
          const taskResult = asRecord(parsedTasks?.result)
          if (
            parsedTasks?.ok !== true ||
            !Array.isArray(taskResult?.tasks) ||
            (taskResult.runId != null && taskResult.runId !== runId)
          ) {
            return { isMain: false }
          }
          tasks = taskResult.tasks
          runTasksCache.set(runId, tasks)
        }

        const task = tasks.find((item) => {
          const record = asRecord(item)
          return typeof record?.id === 'string' &&
            record.id.trim() === taskId &&
            (record.run_id == null || record.run_id === runId)
        })
        const spec = asRecord(task)?.spec
        return {
          isMain: typeof spec === 'string' && isMainSessionSpec(spec),
          agentTerminalHandle
        }
      } catch {
        return { isMain: false }
      }
    }

    const seenCursors = new Set<string>()
    let cursor: string | undefined
    let matched = false
    let sawProvisionalMain = false
    while (!matched) {
      const remaining = Math.floor(deadline - now())
      if (remaining <= 0) {
        if (sawProvisionalMain) {
          matched = true
          break
        }
        return undefined
      }
      const argv = cursor ? [...WORKER_LIST, '--cursor', cursor] : WORKER_LIST
      let parsed: unknown
      try {
        const { stdout } = await options.runExecutable(executable, argv, cliEnv, undefined, remaining)
        parsed = JSON.parse(stdout)
      } catch {
        if (sawProvisionalMain) {
          matched = true
          break
        }
        return undefined
      }
      const parsedRecord = asRecord(parsed)
      const result = asRecord(parsedRecord?.result)
      const scope = asRecord(result?.scope)
      if (parsedRecord?.ok !== true || !Array.isArray(result?.workers) || scope?.source === 'bound') {
        if (sawProvisionalMain) {
          matched = true
          break
        }
        return undefined
      }
      for (const rawRow of result.workers) {
        const row = asRecord(rawRow)
        if (
          !row ||
          row.state !== 'starting' ||
          row.workspace !== event.workspaceId ||
          !(row.terminal == null || (event.terminalId !== undefined && row.terminal === event.terminalId))
        ) {
          continue
        }
        if (typeof row.agent === 'string') {
          if (matchesEventAgent(row.agent, event.agent)) {
            const check = await isMainSessionDispatch(row)
            if (check.isMain) {
              if (isExactTerminal(row, check.agentTerminalHandle)) return undefined
              sawProvisionalMain = true
              continue
            }
            matched = true
            break
          }
          continue
        }
        const dispatchId = row.agent == null ? validOrcaId(row.dispatchId) : undefined
        if (dispatchId) {
          const showRemaining = Math.floor(deadline - now())
          if (showRemaining <= 0) {
            if (sawProvisionalMain) {
              matched = true
              break
            }
            return undefined
          }
          try {
            const { stdout: showStdout } = await options.runExecutable(
              executable,
              [...WORKER_SHOW_PREFIX, dispatchId, ...WORKER_SHOW_FULL_SUFFIX],
              cliEnv,
              undefined,
              showRemaining
            )
            const shown = JSON.parse(showStdout)
            if (shown?.ok !== true) {
              if (sawProvisionalMain) {
                matched = true
                break
              }
              continue
            }
            const worker = shown.result?.worker
            const declaredAgent =
              worker?.startOptions?.launch?.effective?.agent ??
              worker?.startOptions?.launch?.requested?.agent ??
              worker?.startOptions?.agent ??
              shown.result?.projection?.provider?.id
            if (
              worker?.state === 'starting' &&
              (worker?.agentTerminalHandle == null || (event.terminalId !== undefined && worker.agentTerminalHandle === event.terminalId)) &&
              (worker?.worktreeId ?? worker?.startOptions?.resolvedWorktreeId) === event.workspaceId &&
              worker?.startOptions?.mode?.mode !== 'structured' &&
              matchesEventAgent(declaredAgent, event.agent)
            ) {
              const check = await isMainSessionDispatch(row, shown.result ?? null)
              if (check.isMain) {
                if (isExactTerminal(row, worker?.agentTerminalHandle)) return undefined
                sawProvisionalMain = true
                continue
              }
              matched = true
              break
            }
          } catch {
            if (sawProvisionalMain) {
              matched = true
              break
            }
            continue
          }
        }
      }
      if (matched) break
      const nextCursor = result.nextCursor
      if (typeof nextCursor !== 'string' || !nextCursor.trim()) {
        break
      }
      if (seenCursors.has(nextCursor)) {
        if (sawProvisionalMain) matched = true
        break
      }
      seenCursors.add(nextCursor)
      cursor = nextCursor
    }
    if (!matched) return undefined

    if (event.agent === 'claude') {
      const settingsPath = options.claudeSettingsPath ?? BUNDLED_CLAUDE_SETTINGS
      if (!await (options.isFile ?? isFile)(settingsPath)) {
        options.log?.('agent.launch.before: skipped Claude --settings (bundled claude-worker-settings.json not found)')
        return undefined
      }
      const quoted = quoteSettingsPath(settingsPath, options.platform)
      if (!quoted) {
        options.log?.('agent.launch.before: skipped Claude --settings (unsafe settings path)')
        return undefined
      }
      return `${event.command} --settings ${quoted}`
    }

    let rewritten = `${event.command} -c plugins.engram@engram.enabled=false`
    const hasMcpOverride =
      event.command.includes('mcp_servers.engram.enabled') ||
      event.command.includes('mcp_servers."engram".enabled') ||
      event.command.includes("mcp_servers.'engram'.enabled")
    if (!hasMcpOverride && await isCodexMcpEngramConfigured(event.workspaceId, options.env, options.home, options.platform)) {
      rewritten += ' -c mcp_servers.engram.enabled=false'
    }
    return rewritten
  } catch {
    return undefined
  }
}
