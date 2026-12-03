import { readFile } from 'node:fs/promises'
import { posix, win32 } from 'node:path'
import type { PluginHooks } from 'orca/host'
import type { Script } from './protocol'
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
  getScript: () => Promise<Script>
  env: Env
  home: string
  platform: NodeJS.Platform
  now?: () => number
  isFile?: (path: string) => Promise<boolean>
}

const LAUNCH_HOOK_TIMEOUT_MS = 1800
const WORKER_LIST = ['orchestration', 'worker-list', '--environment', 'local', '--json']
const WORKER_SHOW_PREFIX = ['orchestration', 'worker-show', '--environment', 'local', '--dispatch']
const WORKER_SHOW_SUFFIX = ['--json', '--full']
const CLAUDE_SETTINGS_FILE = 'claude-worker-settings.json'
const CLAUDE_SETTINGS_FLAG = /(?:^|\s)--settings(?:\s|=|$)/
const UNSAFE_COMMAND_CHARS = /[\r\n\0]/
const UNSAFE_WIN32_CHARS = /["`$%!]/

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

function stripTomlComments(content: string): string[] {
  const lines: string[] = []
  let multiline: '"""' | "'''" | null = null
  for (const rawLine of content.split(/\r?\n/)) {
    let out = ''
    let i = 0
    let quote: '"' | "'" | null = null
    while (i < rawLine.length) {
      if (multiline) {
        if (multiline === '"""' && rawLine[i] === '\\') {
          out += rawLine.slice(i, i + 2)
          i += 2
          continue
        }
        if (rawLine.startsWith(multiline, i)) {
          out += multiline
          i += 3
          multiline = null
          continue
        }
        out += rawLine[i++]
        continue
      }
      const ch = rawLine[i]
      if (quote) {
        if (quote === '"' && ch === '\\') {
          out += rawLine.slice(i, i + 2)
          i += 2
          continue
        }
        out += ch
        if (ch === quote) quote = null
        i++
        continue
      }
      if (ch === '#') break
      if (rawLine.startsWith('"""', i) || rawLine.startsWith("'''", i)) {
        multiline = rawLine.slice(i, i + 3) as '"""' | "'''"
        out += multiline
        i += 3
        continue
      }
      if (ch === '"' || ch === "'") {
        quote = ch
        out += ch
        i++
        continue
      }
      out += ch
      i++
    }
    lines.push(out.trim())
  }
  return lines
}

function splitTomlKey(raw: string): string[] {
  const parts: string[] = []
  let current = ''
  let quote: '"' | "'" | null = null
  for (let i = 0; i < raw.length; i++) {
    const ch = raw[i]
    if (quote) {
      if (quote === '"' && ch === '\\' && i + 1 < raw.length) {
        current += raw[++i]
        continue
      }
      if (ch === quote) {
        quote = null
        continue
      }
      current += ch
      continue
    }
    if (ch === '"' || ch === "'") {
      quote = ch
      continue
    }
    if (ch === '.') {
      parts.push(current.trim())
      current = ''
      continue
    }
    current += ch
  }
  parts.push(current.trim())
  return parts
}

function findUnquotedEquals(line: string): number {
  let quote: '"' | "'" | null = null
  for (let i = 0; i < line.length; i++) {
    const ch = line[i]
    if (quote) {
      if (quote === '"' && ch === '\\') {
        i++
        continue
      }
      if (ch === quote) quote = null
      continue
    }
    if (ch === '"' || ch === "'") {
      quote = ch
      continue
    }
    if (ch === '=') return i
  }
  return -1
}

function hasCodexMcpEngram(toml: string): boolean {
  let section: 'root' | 'mcp_servers' | 'other' = 'root'
  for (const line of stripTomlComments(toml)) {
    if (!line) continue
    if (line.startsWith('[')) {
      const inner = line.startsWith('[[') && line.endsWith(']]')
        ? line.slice(2, -2)
        : line.endsWith(']')
          ? line.slice(1, -1)
          : null
      if (inner === null) continue
      const parts = splitTomlKey(inner)
      if (parts[0] === 'mcp_servers' && parts[1] === 'engram') return true
      section = parts.length === 1 && parts[0] === 'mcp_servers' ? 'mcp_servers' : 'other'
      continue
    }
    const eq = findUnquotedEquals(line)
    if (eq < 1) continue
    const parts = splitTomlKey(line.slice(0, eq))
    if (section === 'mcp_servers' && parts[0] === 'engram') return true
    if (section === 'root' && parts[0] === 'mcp_servers' && parts[1] === 'engram') return true
  }
  return false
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

    const seenCursors = new Set<string>()
    let cursor: string | undefined
    let matched = false
    while (!matched) {
      const remaining = Math.floor(deadline - now())
      if (remaining <= 0) return undefined
      const argv = cursor ? [...WORKER_LIST, '--cursor', cursor] : WORKER_LIST
      const { stdout } = await options.runExecutable(executable, argv, cliEnv, undefined, remaining)
      const parsed = JSON.parse(stdout)
      const result = parsed?.result
      if (parsed?.ok !== true || !Array.isArray(result?.workers) || result.scope?.source === 'bound') {
        return undefined
      }
      for (const row of result.workers) {
        if (
          row?.state !== 'starting' ||
          row?.workspace !== event.workspaceId ||
          !(row?.terminal == null || (event.terminalId !== undefined && row.terminal === event.terminalId))
        ) {
          continue
        }
        if (typeof row.agent === 'string') {
          if (matchesEventAgent(row.agent, event.agent)) {
            matched = true
            break
          }
          continue
        }
        if (
          row.agent == null &&
          typeof row.dispatchId === 'string' &&
          row.dispatchId.trim().length > 0 &&
          !row.dispatchId.startsWith('-')
        ) {
          const showRemaining = Math.floor(deadline - now())
          if (showRemaining <= 0) return undefined
          try {
            const { stdout: showStdout } = await options.runExecutable(
              executable,
              [...WORKER_SHOW_PREFIX, row.dispatchId, ...WORKER_SHOW_SUFFIX],
              cliEnv,
              undefined,
              showRemaining
            )
            const shown = JSON.parse(showStdout)
            if (shown?.ok !== true) continue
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
              matched = true
              break
            }
          } catch {
            continue
          }
        }
      }
      if (matched) break
      const nextCursor = result.nextCursor
      if (typeof nextCursor !== 'string' || !nextCursor.trim() || seenCursors.has(nextCursor)) {
        break
      }
      seenCursors.add(nextCursor)
      cursor = nextCursor
    }
    if (!matched) return undefined

    if (event.agent === 'claude') {
      const script = await options.getScript()
      if ('error' in script) return undefined
      const pathOps = options.platform === 'win32' ? win32 : posix
      const settingsPath = pathOps.join(pathOps.dirname(script.path), CLAUDE_SETTINGS_FILE)
      if (!await (options.isFile ?? isFile)(settingsPath)) return undefined
      const quoted = quoteSettingsPath(settingsPath, options.platform)
      if (!quoted) return undefined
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
