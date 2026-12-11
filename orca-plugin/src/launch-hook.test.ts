import assert from 'node:assert/strict'
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test, type TestContext } from 'node:test'
import { fileURLToPath } from 'node:url'
import { commandWithWorkerEngramDisabled, type LaunchEvent, type LaunchHookOptions } from './launch-hook.ts'

const WORKSPACE_ID = 'ws-1::/tmp/workspace-a'
const BUNDLED_CLAUDE_SETTINGS = fileURLToPath(new URL('../claude-worker-settings.json', import.meta.url))

function launchEvent(overrides: Partial<LaunchEvent> = {}): LaunchEvent {
  return {
    agent: 'claude',
    workspaceId: WORKSPACE_ID,
    workspaceKind: 'worktree',
    terminalId: 'term-1',
    command: 'claude --model sonnet',
    env: {},
    ...overrides
  }
}

function workerListOk(workers: unknown[], extra: Record<string, unknown> = {}) {
  return {
    stdout: JSON.stringify({ ok: true, result: { workers, ...extra } }),
    stderr: ''
  }
}

function workerShowOk(worker: Record<string, unknown>, extra: Record<string, unknown> = {}) {
  return {
    stdout: JSON.stringify({ ok: true, result: { worker, ...extra } }),
    stderr: ''
  }
}

async function tempDir(t: TestContext): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), 'odd-flow-launch-hook-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  return dir
}

function baseOptions(overrides: Partial<LaunchHookOptions> = {}): LaunchHookOptions {
  return {
    isolatedEnv: () => ({ PATH: '/usr/bin', ORCA_ENVIRONMENT: 'remote', ORCA_PAIRING_CODE: 'secret' }),
    resolveOrca: async () => '/fake/orca',
    runExecutable: async () => workerListOk([]),
    env: {},
    home: '/nonexistent-home',
    platform: 'darwin',
    ...overrides
  }
}

test('fast-path skips non-Claude/Codex agents, empty or newline commands, null workspaces, and pre-flagged commands without running Orca', async () => {
  let resolveCalls = 0
  let runCalls = 0
  const options = baseOptions({
    resolveOrca: async () => { resolveCalls++; return '/fake/orca' },
    runExecutable: async () => { runCalls++; return workerListOk([]) }
  })

  const cases: LaunchEvent[] = [
    launchEvent({ agent: 'antigravity', command: 'agy' }),
    launchEvent({ agent: 'pi', command: 'pi' }),
    launchEvent({ agent: 'claude', command: '' }),
    launchEvent({ agent: 'claude', command: '   ' }),
    launchEvent({ agent: 'claude', command: 'claude\necho hi' }),
    launchEvent({ agent: 'claude', command: 'claude\r--model sonnet' }),
    launchEvent({ agent: 'claude', command: 'claude\0--model sonnet' }),
    launchEvent({ agent: 'claude', workspaceId: null }),
    launchEvent({ agent: 'claude', workspaceId: '  ' }),
    launchEvent({ agent: 'claude', command: 'claude --settings /tmp/s.json' }),
    launchEvent({ agent: 'claude', command: 'claude --settings=/tmp/s.json' }),
    launchEvent({ agent: 'claude', command: '--settings' }),
    launchEvent({ agent: 'codex', command: 'codex -c plugins.engram@engram.enabled=false' }),
    launchEvent({ agent: 'codex', command: 'codex -c plugins."engram@engram".enabled=false' })
  ]

  for (const event of cases) {
    const result = await commandWithWorkerEngramDisabled(event, options)
    assert.equal(result, undefined)
  }
  assert.equal(resolveCalls, 0)
  assert.equal(runCalls, 0)
})

test('main-session Claude and Codex launches return undefined when no starting dispatch matches', async () => {
  const scenarios = [
    [],
    [{ dispatchId: 'd1', state: 'running', agent: 'claude', workspace: WORKSPACE_ID, terminal: 'term-1' }],
    [{ dispatchId: 'd2', state: 'ready', agent: 'claude', workspace: WORKSPACE_ID, terminal: null }],
    [{ dispatchId: 'd3', state: 'starting', agent: 'claude', workspace: 'ws-other::/tmp/other', terminal: null }],
    [{ dispatchId: 'd4', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }],
    [{ dispatchId: 'd5', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: 'term-other' }]
  ]

  for (const workers of scenarios) {
    const result = await commandWithWorkerEngramDisabled(
      launchEvent({ agent: 'claude', terminalId: 'term-1' }),
      baseOptions({ runExecutable: async () => workerListOk(workers) })
    )
    assert.equal(result, undefined)
  }

  // Starting dispatch with a bound terminal does not match an event without terminalId.
  const unboundEventResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', terminalId: undefined }),
    baseOptions({
      runExecutable: async () => workerListOk([
        { dispatchId: 'd6', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: 'term-bound' }
      ])
    })
  )
  assert.equal(unboundEventResult, undefined)

  // Codex launch in workspace B does not match a starting Codex worker in workspace A.
  const wrongWorkspaceCodex = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: 'ws-2::/tmp/workspace-b' }),
    baseOptions({
      runExecutable: async () => workerListOk([
        { dispatchId: 'd7', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
      ])
    })
  )
  assert.equal(wrongWorkspaceCodex, undefined)
})

test('matches provider/model agent strings via concise worker-show + task-list and rejects prefix lookalikes without calling worker-show', async () => {
  const claudeArgvs: string[][] = []
  const claudeResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude --model opus', workspaceId: WORKSPACE_ID }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        claudeArgvs.push([...argv])
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd-claude', state: 'starting', agent: 'claude/claude-opus-5-5', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        if (argv[1] === 'worker-show') {
          return { stdout: JSON.stringify({ ok: true, result: { runId: 'r-claude', taskId: 't-claude' } }), stderr: '' }
        }
        return taskListOk([{ id: 't-claude', run_id: 'r-claude', spec: '# Role: write\n' }], 'r-claude')
      }
    })
  )
  assert.equal(claudeResult, `claude --model opus --settings '${BUNDLED_CLAUDE_SETTINGS}'`)
  assert.deepEqual(claudeArgvs, [
    ['orchestration', 'worker-list', '--environment', 'local', '--json'],
    ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', 'd-claude', '--json'],
    ['orchestration', 'task-list', '--environment', 'local', '--run', 'r-claude', '--json', '--full']
  ])

  const codexArgvs: string[][] = []
  const codexResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex -m gpt-5.5', workspaceId: WORKSPACE_ID }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        codexArgvs.push([...argv])
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd-codex', state: 'starting', agent: 'codex/gpt-5.5', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        if (argv[1] === 'worker-show') {
          return { stdout: JSON.stringify({ ok: true, result: { runId: 'r-codex', taskId: 't-codex' } }), stderr: '' }
        }
        return taskListOk([{ id: 't-codex', run_id: 'r-codex', spec: '# Role: explore\n' }], 'r-codex')
      }
    })
  )
  assert.equal(codexResult, 'codex -m gpt-5.5 -c plugins.engram@engram.enabled=false')
  assert.deepEqual(codexArgvs, [
    ['orchestration', 'worker-list', '--environment', 'local', '--json'],
    ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', 'd-codex', '--json'],
    ['orchestration', 'task-list', '--environment', 'local', '--run', 'r-codex', '--json', '--full']
  ])

  const seenSubcommands: string[] = []
  const lookalikeResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        seenSubcommands.push(argv[1])
        return workerListOk([
          { dispatchId: 'd-lookalike', state: 'starting', agent: 'codexx/gpt-5.5', workspace: WORKSPACE_ID, terminal: null }
        ])
      }
    })
  )
  assert.equal(lookalikeResult, undefined)
  assert.deepEqual(seenSubcommands, ['worker-list'])
})

test('resolves starting rows with undefined agent via worker-show --full and enforces state, workspace, mode, agent, and dispatchId guards', async () => {
  const seenArgvs: string[][] = []
  const effectiveMatch = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID, terminalId: 'term-1' }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        seenArgvs.push([...argv])
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd-starting-1', state: 'starting', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        return workerShowOk({
          state: 'starting',
          worktreeId: WORKSPACE_ID,
          agentTerminalHandle: null,
          startOptions: {
            mode: { mode: 'terminal' },
            launch: { effective: { agent: 'codex/gpt-5.5' } }
          }
        })
      }
    })
  )
  assert.equal(effectiveMatch, 'codex -c plugins.engram@engram.enabled=false')
  assert.deepEqual(seenArgvs, [
    ['orchestration', 'worker-list', '--environment', 'local', '--json'],
    ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', 'd-starting-1', '--json', '--full']
  ])

  // Matches via startOptions.agent and resolvedWorktreeId fallback.
  const directAgentMatch = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID, terminalId: 'term-1' }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd-starting-2', state: 'starting', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        return workerShowOk({
          state: 'starting',
          agentTerminalHandle: null,
          startOptions: {
            agent: 'codex',
            resolvedWorktreeId: WORKSPACE_ID,
            mode: { mode: 'terminal' }
          }
        })
      }
    })
  )
  assert.equal(directAgentMatch, 'codex -c plugins.engram@engram.enabled=false')

  // Rejects antigravity, structured mode, non-starting state, and option-like dispatchId.
  const rejectWorkers = [
    {
      state: 'starting',
      worktreeId: WORKSPACE_ID,
      agentTerminalHandle: null,
      startOptions: { agent: 'antigravity', mode: { mode: 'terminal' } }
    },
    {
      state: 'starting',
      worktreeId: WORKSPACE_ID,
      agentTerminalHandle: null,
      startOptions: { agent: 'codex', mode: { mode: 'structured' } }
    },
    {
      state: 'running',
      worktreeId: WORKSPACE_ID,
      agentTerminalHandle: null,
      startOptions: { agent: 'codex', mode: { mode: 'terminal' } }
    }
  ]

  for (const worker of rejectWorkers) {
    const rejected = await commandWithWorkerEngramDisabled(
      launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
      baseOptions({
        runExecutable: async (_exe, argv) => (
          argv[1] === 'worker-list'
            ? workerListOk([{ dispatchId: 'd-reject', state: 'starting', workspace: WORKSPACE_ID, terminal: null }])
            : workerShowOk(worker)
        )
      })
    )
    assert.equal(rejected, undefined)
  }

  let showCalledForFlagId = false
  const flagDispatchId = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-show') showCalledForFlagId = true
        return workerListOk([
          { dispatchId: '--help', state: 'starting', workspace: WORKSPACE_ID, terminal: null }
        ])
      }
    })
  )
  assert.equal(flagDispatchId, undefined)
  assert.equal(showCalledForFlagId, false)

  // Continues scanning remaining starting rows if an earlier worker-show fails.
  const continuedMatch = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd-fail', state: 'starting', workspace: WORKSPACE_ID, terminal: null },
            { dispatchId: 'd-good', state: 'starting', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        if (argv.includes('d-fail')) throw new Error('show failed')
        return workerShowOk({
          state: 'starting',
          worktreeId: WORKSPACE_ID,
          agentTerminalHandle: null,
          startOptions: { agent: 'codex', mode: { mode: 'terminal' } }
        })
      }
    })
  )
  assert.equal(continuedMatch, 'codex -c plugins.engram@engram.enabled=false')
})

test('starting Claude worker appends single-quoted --settings path on POSIX including spaces and single quotes', async (t) => {
  const root = await tempDir(t)
  const dir = join(root, "odd flow's dir")
  await mkdir(dir, { recursive: true })
  const settingsPath = join(dir, 'claude-worker-settings.json')
  await writeFile(settingsPath, '{}')

  const result = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude --model opus', terminalId: 'term-9' }),
    baseOptions({
      platform: 'darwin',
      claudeSettingsPath: settingsPath,
      runExecutable: async () => workerListOk([
        { dispatchId: 'd1', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: null }
      ])
    })
  )

  const expectedQuoted = `'${settingsPath.replace(/'/g, "'\\''")}'`
  assert.equal(result, `claude --model opus --settings ${expectedQuoted}`)
})

test('starting Claude worker on Windows double-quotes safe paths and fails open on unsafe characters', async () => {
  const startingClaude = async () => workerListOk([
    { dispatchId: 'd1', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: 'term-1' }
  ])

  const safe = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude', terminalId: 'term-1' }),
    baseOptions({
      platform: 'win32',
      claudeSettingsPath: 'C:\\Users\\max dev\\scripts\\claude-worker-settings.json',
      isFile: async (p) => p === 'C:\\Users\\max dev\\scripts\\claude-worker-settings.json',
      runExecutable: startingClaude
    })
  )
  assert.equal(safe, 'claude --settings "C:\\Users\\max dev\\scripts\\claude-worker-settings.json"')

  for (const bad of [
    'C:\\Users\\max$dev\\scripts\\claude-worker-settings.json',
    'C:\\Users\\max"dev\\scripts\\claude-worker-settings.json',
    'C:\\Users\\max`dev\\scripts\\claude-worker-settings.json',
    'C:\\Users\\max%TEMP%\\scripts\\claude-worker-settings.json',
    'C:\\Users\\max!dev\\scripts\\claude-worker-settings.json',
    'C:\\Users\\max\ndev\\scripts\\claude-worker-settings.json'
  ]) {
    const logs: string[] = []
    const rejected = await commandWithWorkerEngramDisabled(
      launchEvent({ agent: 'claude', command: 'claude', terminalId: 'term-1' }),
      baseOptions({
        platform: 'win32',
        claudeSettingsPath: bad,
        isFile: async () => true,
        log: (msg) => logs.push(msg),
        runExecutable: startingClaude
      })
    )
    assert.equal(rejected, undefined, `should reject unsafe Windows path: ${bad}`)
    assert.deepEqual(logs, ['agent.launch.before: skipped Claude --settings (unsafe settings path)'])
  }
})

test('starting Claude worker fails open and logs a static diagnostic when claude-worker-settings.json is missing', async (t) => {
  const dir = await tempDir(t)
  const missingPath = join(dir, 'claude-worker-settings.json')
  const logs: string[] = []
  const startingClaude = async () => workerListOk([
    { dispatchId: 'd1', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: null }
  ])

  const missingSettings = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude' }),
    baseOptions({
      claudeSettingsPath: missingPath,
      log: (msg) => logs.push(msg),
      runExecutable: startingClaude
    })
  )
  assert.equal(missingSettings, undefined)
  assert.deepEqual(logs, ['agent.launch.before: skipped Claude --settings (bundled claude-worker-settings.json not found)'])
})

test('starting Codex worker disables plugin only when config.toml is absent or has no mcp_servers.engram', async (t) => {
  const startingCodex = async () => workerListOk([
    { dispatchId: 'd1', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
  ])

  const absentHome = await tempDir(t)
  const absentResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex -m gpt-5', workspaceId: WORKSPACE_ID }),
    baseOptions({ env: { CODEX_HOME: absentHome }, runExecutable: startingCodex })
  )
  assert.equal(absentResult, 'codex -m gpt-5 -c plugins.engram@engram.enabled=false')

  const codexHome = await tempDir(t)
  await writeFile(
    join(codexHome, 'config.toml'),
    [
      '# [mcp_servers.engram]',
      '[mcp_servers.other]',
      'mcp_servers.engram = {}'
    ].join('\n')
  )
  const commentedResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex -m gpt-5', workspaceId: WORKSPACE_ID }),
    baseOptions({ env: { CODEX_HOME: codexHome }, runExecutable: startingCodex })
  )
  assert.equal(commentedResult, 'codex -m gpt-5 -c plugins.engram@engram.enabled=false')
})

test('starting Codex worker disables both plugin and MCP server when CODEX_HOME or workspace config.toml defines mcp_servers.engram', async (t) => {
  const startingCodex = async () => workerListOk([
    { dispatchId: 'd1', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
  ])

  const tomlVariants = [
    '[mcp_servers.engram]\ncommand = "engram"\n',
    '[mcp_servers."engram"]\ncommand = "engram"\n',
    'mcp_servers.engram.command = "engram"\n'
  ]

  for (const content of tomlVariants) {
    const codexHome = await tempDir(t)
    await writeFile(join(codexHome, 'config.toml'), content)
    const result = await commandWithWorkerEngramDisabled(
      launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
      baseOptions({ env: { CODEX_HOME: codexHome }, runExecutable: startingCodex })
    )
    assert.equal(
      result,
      'codex -c plugins.engram@engram.enabled=false -c mcp_servers.engram.enabled=false',
      `failed for TOML:\n${content}`
    )
  }

  // Workspace-level .codex/config.toml detection.
  const workspaceDir = await tempDir(t)
  await mkdir(join(workspaceDir, '.codex'), { recursive: true })
  await writeFile(join(workspaceDir, '.codex', 'config.toml'), '[mcp_servers.engram]\ncommand = "engram"\n')
  const wsId = `ws-local::${workspaceDir}`
  const wsResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: wsId }),
    baseOptions({
      home: await tempDir(t),
      runExecutable: async () => workerListOk([
        { dispatchId: 'd2', state: 'starting', agent: 'codex', workspace: wsId, terminal: null }
      ])
    })
  )
  assert.equal(wsResult, 'codex -c plugins.engram@engram.enabled=false -c mcp_servers.engram.enabled=false')

  // Do not duplicate mcp_servers.engram.enabled if already present in event.command.
  const alreadyHasMcp = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex -c mcp_servers.engram.enabled=false', workspaceId: wsId }),
    baseOptions({
      home: await tempDir(t),
      runExecutable: async () => workerListOk([
        { dispatchId: 'd3', state: 'starting', agent: 'codex', workspace: wsId, terminal: null }
      ])
    })
  )
  assert.equal(alreadyHasMcp, 'codex -c mcp_servers.engram.enabled=false -c plugins.engram@engram.enabled=false')
})

test('follows nextCursor pagination, strips remote env vars, and stops immediately on match or repeated cursor', async () => {
  const seenArgvs: string[][] = []
  const seenEnvs: Record<string, string | undefined>[] = []

  const matched = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
    baseOptions({
      resolveOrca: async (cliEnv) => {
        seenEnvs.push({ ...cliEnv })
        return '/fake/orca'
      },
      runExecutable: async (_exe, argv, cliEnv) => {
        seenArgvs.push([...argv])
        seenEnvs.push({ ...cliEnv })
        if (argv[1] === 'worker-show') {
          return { stdout: JSON.stringify({ ok: true, result: { runId: 'run-p', taskId: 'task-p' } }), stderr: '' }
        }
        if (argv[1] === 'task-list') {
          return taskListOk([{ id: 'task-p', run_id: 'run-p', spec: '# Role: write\n' }], 'run-p')
        }
        if (argv[1] !== 'worker-list') {
          assert.fail(`unexpected subcommand: ${argv[1]}`)
        }
        if (!argv.includes('--cursor')) {
          return workerListOk([{ dispatchId: 'd1', state: 'running', agent: 'codex', workspace: WORKSPACE_ID }], { nextCursor: 'c1' })
        }
        if (argv.includes('c1')) {
          return workerListOk([{ dispatchId: 'd2', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }], { nextCursor: 'c2' })
        }
        assert.fail('should stop immediately after matching page')
      }
    })
  )

  assert.equal(matched, 'codex -c plugins.engram@engram.enabled=false')
  assert.deepEqual(seenArgvs, [
    ['orchestration', 'worker-list', '--environment', 'local', '--json'],
    ['orchestration', 'worker-list', '--environment', 'local', '--json', '--cursor', 'c1'],
    ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', 'd2', '--json'],
    ['orchestration', 'task-list', '--environment', 'local', '--run', 'run-p', '--json', '--full']
  ])
  for (const env of seenEnvs) {
    assert.equal('ORCA_ENVIRONMENT' in env, false)
    assert.equal('ORCA_PAIRING_CODE' in env, false)
    assert.equal(env.PATH, '/usr/bin')
  }

  // Repeated cursor stops cleanly without looping.
  let pages = 0
  const repeated = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
    baseOptions({
      runExecutable: async () => {
        pages++
        if (pages > 3) assert.fail('infinite pagination loop')
        return workerListOk([], { nextCursor: 'same-cursor' })
      }
    })
  )
  assert.equal(repeated, undefined)
  assert.equal(pages, 2)
})

test('fails open on missing Orca binary, non-zero exit, bad JSON, Run-scoped list, and timeout budget exhaustion', async () => {
  const cases: Array<Partial<LaunchHookOptions>> = [
    { resolveOrca: async () => undefined },
    { runExecutable: async () => { throw new Error('exit 1') } },
    { runExecutable: async () => ({ stdout: 'not-json', stderr: '' }) },
    { runExecutable: async () => ({ stdout: JSON.stringify({ ok: false }), stderr: '' }) },
    { runExecutable: async () => ({ stdout: JSON.stringify({ ok: true, result: {} }), stderr: '' }) },
    {
      runExecutable: async () => workerListOk(
        [{ dispatchId: 'd1', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }],
        { scope: { source: 'bound', run: 'run-1' } }
      )
    }
  ]

  for (const overrides of cases) {
    const result = await commandWithWorkerEngramDisabled(
      launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
      baseOptions(overrides)
    )
    assert.equal(result, undefined)
  }

  // Timeout budget exhaustion across pages.
  let tick = 0
  const seenTimeouts: Array<number | undefined> = []
  const timedOut = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', workspaceId: WORKSPACE_ID }),
    baseOptions({
      now: () => {
        // First call sets deadline = 1800, second call sees remaining = 1800, third call sees remaining = 0.
        const values = [0, 0, 1800]
        return values[Math.min(tick++, values.length - 1)]
      },
      runExecutable: async (_exe, _argv, _env, _signal, timeout) => {
        seenTimeouts.push(timeout)
        return workerListOk([], { nextCursor: 'c2' })
      }
    })
  )
  assert.equal(timedOut, undefined)
  assert.deepEqual(seenTimeouts, [1800])
})

function taskListOk(tasks: unknown[], runId?: string) {
  return {
    stdout: JSON.stringify({ ok: true, result: { ...(runId !== undefined ? { runId } : {}), tasks } }),
    stderr: ''
  }
}

test('leaves dispatched main-session Claude and Codex commands unchanged across concise and full worker-show payloads', async () => {
  for (const agent of ['claude', 'codex'] as const) {
    const command = agent === 'claude' ? 'claude --model sonnet' : 'codex -m gpt-5.5'
    const argvsConcise: string[][] = []
    const conciseMain = await commandWithWorkerEngramDisabled(
      launchEvent({ agent, command, terminalId: 'term-1' }),
      baseOptions({
        runExecutable: async (_exe, argv) => {
          argvsConcise.push([...argv])
          if (argv[1] === 'worker-list') {
            return workerListOk([
              { dispatchId: 'd-main', state: 'starting', agent, workspace: WORKSPACE_ID, terminal: null }
            ])
          }
          if (argv[1] === 'worker-show') {
            return {
              stdout: JSON.stringify({ ok: true, result: { dispatchId: 'd-main', runId: 'run-main', taskId: 'task-main' } }),
              stderr: ''
            }
          }
          return taskListOk([{ id: 'task-main', run_id: 'run-main', spec: '# odd-flow: main\n\nCoordinate work.' }], 'run-main')
        }
      })
    )
    assert.equal(conciseMain, undefined)
    assert.deepEqual(argvsConcise, [
      ['orchestration', 'worker-list', '--environment', 'local', '--json'],
      ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', 'd-main', '--json'],
      ['orchestration', 'task-list', '--environment', 'local', '--run', 'run-main', '--json', '--full']
    ])

    // When row already carries valid runId and taskId, skip worker-show.
    const argvsRowIds: string[][] = []
    const rowIdsMain = await commandWithWorkerEngramDisabled(
      launchEvent({ agent, command, terminalId: 'term-1' }),
      baseOptions({
        runExecutable: async (_exe, argv) => {
          argvsRowIds.push([...argv])
          if (argv[1] === 'worker-list') {
            return workerListOk([
              { dispatchId: 'd-row', runId: 'run-row', taskId: 'task-row', state: 'starting', agent, workspace: WORKSPACE_ID, terminal: null }
            ])
          }
          return taskListOk([{ id: 'task-row', run_id: 'run-row', spec: '# odd-flow: main\n' }], 'run-row')
        }
      })
    )
    assert.equal(rowIdsMain, undefined)
    assert.deepEqual(argvsRowIds, [
      ['orchestration', 'worker-list', '--environment', 'local', '--json'],
      ['orchestration', 'task-list', '--environment', 'local', '--run', 'run-row', '--json', '--full']
    ])

    // When row.agent is null, reuse worker-show --full payload without a second worker-show call.
    const payloads = [
      {
        worker: {
          state: 'starting',
          worktreeId: WORKSPACE_ID,
          agentTerminalHandle: null,
          startOptions: { mode: { mode: 'terminal' }, launch: { effective: { agent } } }
        },
        extra: { dispatch: { runId: 'run-d', task_id: 'task-d' } }
      },
      {
        worker: {
          state: 'starting',
          worktreeId: WORKSPACE_ID,
          agentTerminalHandle: null,
          startOptions: { mode: { mode: 'terminal' }, launch: { effective: { agent } } }
        },
        extra: { projection: { runId: 'run-d', taskId: 'task-d' } }
      }
    ]
    for (const { worker, extra } of payloads) {
      const argvsFull: string[][] = []
      const fullMain = await commandWithWorkerEngramDisabled(
        launchEvent({ agent, command, terminalId: 'term-1' }),
        baseOptions({
          runExecutable: async (_exe, argv) => {
            argvsFull.push([...argv])
            if (argv[1] === 'worker-list') {
              return workerListOk([{ dispatchId: 'd-full', state: 'starting', workspace: WORKSPACE_ID, terminal: null }])
            }
            if (argv[1] === 'worker-show') {
              return workerShowOk(worker, extra)
            }
            return taskListOk([{ id: 'task-d', run_id: 'run-d', spec: '# odd-flow: main\n' }], 'run-d')
          }
        })
      )
      assert.equal(fullMain, undefined)
      assert.deepEqual(argvsFull, [
        ['orchestration', 'worker-list', '--environment', 'local', '--json'],
        ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', 'd-full', '--json', '--full'],
        ['orchestration', 'task-list', '--environment', 'local', '--run', 'run-d', '--json', '--full']
      ])
    }
  }
})

test('keeps Engram disabled for role workers, ordinary Orca workers, and non-matching main-header edge cases', async () => {
  const workerSpecs = [
    '# Role: write\nImplement feature.',
    '# Role: explore\nInspect code.',
    'Fix parser edge case.',
    '\ufeff# odd-flow: main\n',
    '# ODD-FLOW: main\n',
    '# odd-flow: Main\n',
    '# odd-flow: main extra\n'
  ]
  for (const spec of workerSpecs) {
    for (const agent of ['claude', 'codex'] as const) {
      const command = agent === 'claude' ? 'claude --model sonnet' : 'codex'
      const result = await commandWithWorkerEngramDisabled(
        launchEvent({ agent, command, terminalId: 'term-1' }),
        baseOptions({
          runExecutable: async (_exe, argv) => {
            if (argv[1] === 'worker-list') {
              return workerListOk([
                { dispatchId: 'd-w', state: 'starting', agent, workspace: WORKSPACE_ID, terminal: null }
              ])
            }
            if (argv[1] === 'worker-show') {
              return { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
            }
            return taskListOk([{ id: 't1', run_id: 'r1', spec }], 'r1')
          }
        })
      )
      assert.equal(
        result,
        agent === 'claude'
          ? `claude --model sonnet --settings '${BUNDLED_CLAUDE_SETTINGS}'`
          : 'codex -c plugins.engram@engram.enabled=false',
        `expected Engram disabled for ${agent} spec ${JSON.stringify(spec)}`
      )
    }
  }

  for (const matchingSpec of [
    '\n\n  # odd-flow: main  \r\nNext line',
    '# odd-flow: main\r\nNext line',
    '  # odd-flow: main  '
  ]) {
    const result = await commandWithWorkerEngramDisabled(
      launchEvent({ agent: 'claude', command: 'claude --model sonnet', terminalId: 'term-1' }),
      baseOptions({
        runExecutable: async (_exe, argv) => {
          if (argv[1] === 'worker-list') {
            return workerListOk([
              { dispatchId: 'd-m', runId: 'r1', taskId: 't1', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: null }
            ])
          }
          return taskListOk([{ id: 't1', run_id: 'r1', spec: matchingSpec }], 'r1')
        }
      })
    )
    assert.equal(result, undefined, `expected main exemption for spec ${JSON.stringify(matchingSpec)}`)
  }
})

test('keeps Engram disabled on any lookup doubt, ID mismatch, bad payload, or budget exhaustion', async () => {
  const unexpectedCalls: string[] = []
  const forbidden = (message: string): never => {
    unexpectedCalls.push(message)
    throw new Error(message)
  }
  const expectDisabled = async (
    label: string,
    runExecutable: LaunchHookOptions['runExecutable'],
    now?: LaunchHookOptions['now'],
    workers: unknown[] = [{ dispatchId: 'd1', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }]
  ) => {
    const result = await commandWithWorkerEngramDisabled(
      launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }),
      baseOptions({
        ...(now ? { now } : {}),
        runExecutable: async (exe, argv, cliEnv, signal, timeout) => {
          if (argv[1] === 'worker-list') return workerListOk(workers)
          return runExecutable(exe, argv, cliEnv, signal, timeout)
        }
      })
    )
    assert.equal(result, 'codex -c plugins.engram@engram.enabled=false', `failed doubt case: ${label}`)
    assert.deepEqual(unexpectedCalls, [], `unexpected call in doubt case: ${label}`)
  }

  await expectDisabled('missing dispatchId', async () => forbidden('should not invoke CLI'), undefined, [
    { dispatchId: '', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
  ])
  await expectDisabled('flag-like dispatchId with leading space', async () => forbidden('should not invoke CLI'), undefined, [
    { dispatchId: ' --help', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
  ])
  await expectDisabled('missing dispatchId even with row runId and taskId', async () => forbidden('should not invoke CLI'), undefined, [
    { runId: 'r1', taskId: 't1', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
  ])
  await expectDisabled('row.taskId vs shown taskId mismatch', async (_exe, argv) => {
    if (argv[1] === 'worker-show') {
      return { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't-other' } }), stderr: '' }
    }
    return forbidden('should not call task-list on taskId mismatch')
  }, undefined, [
    { dispatchId: 'd1', taskId: 't1', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
  ])
  await expectDisabled('flag-like runId from worker-show', async () => ({
    stdout: JSON.stringify({ ok: true, result: { runId: ' -r', taskId: 't1' } }), stderr: ''
  }))
  await expectDisabled('flag-like taskId from worker-show', async () => ({
    stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: '--task' } }), stderr: ''
  }))
  await expectDisabled('missing taskId/runId from worker-show', async () => ({
    stdout: JSON.stringify({ ok: true, result: { runId: 'r1' } }), stderr: ''
  }))
  await expectDisabled('worker-show error', async () => { throw new Error('show failed') })
  await expectDisabled('worker-show bad JSON', async () => ({ stdout: 'not-json', stderr: '' }))
  await expectDisabled('worker-show ok: false', async () => ({ stdout: JSON.stringify({ ok: false }), stderr: '' }))

  await expectDisabled('task-list error', async (_exe, argv) => (
    argv[1] === 'worker-show'
      ? { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
      : Promise.reject(new Error('task-list failed'))
  ))
  await expectDisabled('task-list bad JSON', async (_exe, argv) => (
    argv[1] === 'worker-show'
      ? { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
      : { stdout: '{bad', stderr: '' }
  ))
  await expectDisabled('task-list ok: false', async (_exe, argv) => (
    argv[1] === 'worker-show'
      ? { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
      : { stdout: JSON.stringify({ ok: false }), stderr: '' }
  ))
  await expectDisabled('task-list runId mismatch', async (_exe, argv) => (
    argv[1] === 'worker-show'
      ? { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
      : taskListOk([{ id: 't1', run_id: 'r1', spec: '# odd-flow: main\n' }], 'r-other')
  ))
  await expectDisabled('task not found in task-list', async (_exe, argv) => (
    argv[1] === 'worker-show'
      ? { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
      : taskListOk([{ id: 't2', run_id: 'r1', spec: '# odd-flow: main\n' }], 'r1')
  ))
  await expectDisabled('task.run_id mismatch', async (_exe, argv) => (
    argv[1] === 'worker-show'
      ? { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
      : taskListOk([{ id: 't1', run_id: 'r-other', spec: '# odd-flow: main\n' }], 'r1')
  ))
  await expectDisabled('non-string task spec', async (_exe, argv) => (
    argv[1] === 'worker-show'
      ? { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
      : taskListOk([{ id: 't1', run_id: 'r1', spec: null }], 'r1')
  ))

  // Budget exhausted before concise worker-show.
  let tickShow = 0
  await expectDisabled(
    'budget exhausted before worker-show',
    async () => forbidden('should not call worker-show after budget exhaustion'),
    () => [0, 0, 1800][Math.min(tickShow++, 2)]
  )

  // Budget exhausted before task-list in row.agent present path.
  let tickTask = 0
  await expectDisabled(
    'budget exhausted before task-list',
    async (_exe, argv) => {
      if (argv[1] === 'worker-show') {
        return { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
      }
      return forbidden('should not call task-list after budget exhaustion')
    },
    () => [0, 0, 1000, 1800][Math.min(tickTask++, 3)]
  )

  // Budget exhausted before task-list in row.agent == null path (and task-list failure stays inside main check).
  let tickFullTask = 0
  await expectDisabled(
    'budget exhausted before task-list in full worker-show path',
    async (_exe, argv) => {
      if (argv[1] === 'worker-show') {
        return workerShowOk({
          state: 'starting',
          worktreeId: WORKSPACE_ID,
          agentTerminalHandle: null,
          startOptions: { agent: 'codex', mode: { mode: 'terminal' } }
        }, { runId: 'r1', taskId: 't1' })
      }
      return forbidden('should not call task-list after budget exhaustion')
    },
    () => [0, 0, 500, 1800][Math.min(tickFullTask++, 3)],
    [{ dispatchId: 'd1', state: 'starting', workspace: WORKSPACE_ID, terminal: null }]
  )

  // Trimmed equal row.taskId and shown taskId still succeed as main session.
  const trimmedMatch = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd1', taskId: '  t1 ', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        if (argv[1] === 'worker-show') {
          return { stdout: JSON.stringify({ ok: true, result: { runId: 'r1', taskId: 't1' } }), stderr: '' }
        }
        return taskListOk([{ id: ' t1 ', run_id: 'r1', spec: '# odd-flow: main\n' }], 'r1')
      }
    })
  )
  assert.equal(trimmedMatch, undefined)
})

test('handles multiple starting rows: terminal-null main continues to worker and shares task-list cache, while exact-terminal main returns immediately', async () => {
  // terminal: null main row followed by worker row in the same Run caches task-list per runId and disables Engram.
  const taskListCalls: string[] = []
  const nullMainThenWorker = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd-main', runId: 'run-shared', taskId: 't-main', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null },
            { dispatchId: 'd-work', runId: 'run-shared', taskId: 't-work', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        taskListCalls.push(argv[5])
        return taskListOk([
          { id: 't-main', run_id: 'run-shared', spec: '# odd-flow: main\n' },
          { id: 't-work', run_id: 'run-shared', spec: '# Role: write\n' }
        ], 'run-shared')
      }
    })
  )
  assert.equal(nullMainThenWorker, 'codex -c plugins.engram@engram.enabled=false')
  assert.deepEqual(taskListCalls, ['run-shared'])

  // Exact-terminal main row (via row.terminal) returns undefined without inspecting subsequent terminal: null worker row.
  const seenDispatches: string[] = []
  const exactRowMain = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude --model sonnet', terminalId: 'term-main' }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd-exact', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: 'term-main' },
            { dispatchId: 'd-later-worker', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        if (argv[1] === 'worker-show') {
          seenDispatches.push(argv[5])
          return { stdout: JSON.stringify({ ok: true, result: { runId: 'run-exact', taskId: 't-exact' } }), stderr: '' }
        }
        return taskListOk([{ id: 't-exact', run_id: 'run-exact', spec: '# odd-flow: main\n' }], 'run-exact')
      }
    })
  )
  assert.equal(exactRowMain, undefined)
  assert.deepEqual(seenDispatches, ['d-exact'])

  // Exact-terminal main row via worker.agentTerminalHandle when row.agent is null returns undefined immediately.
  const seenFullDispatches: string[] = []
  const exactHandleMain = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude --model sonnet', terminalId: 'term-main' }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-list') {
          return workerListOk([
            { dispatchId: 'd-exact-full', state: 'starting', workspace: WORKSPACE_ID, terminal: null },
            { dispatchId: 'd-later-worker', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: null }
          ])
        }
        if (argv[1] === 'worker-show') {
          seenFullDispatches.push(argv[5])
          return workerShowOk({
            state: 'starting',
            worktreeId: WORKSPACE_ID,
            agentTerminalHandle: 'term-main',
            startOptions: { agent: 'claude', mode: { mode: 'terminal' } }
          }, { runId: 'run-exact-full', taskId: 't-exact-full' })
        }
        return taskListOk([{ id: 't-exact-full', run_id: 'run-exact-full', spec: '# odd-flow: main\n' }], 'run-exact-full')
      }
    })
  )
  assert.equal(exactHandleMain, undefined)
  assert.deepEqual(seenFullDispatches, ['d-exact-full'])
})

test('falls back to disabling Engram when scan ends inconclusively after a provisional terminal-null main match', async () => {
  const mainRow = { dispatchId: 'd-main', runId: 'run-main', taskId: 't-main', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
  const mainTask = () => taskListOk([{ id: 't-main', run_id: 'run-main', spec: '# odd-flow: main\n' }], 'run-main')
  const disabledCodex = 'codex -c plugins.engram@engram.enabled=false'

  // (a) Deadline expiry before page 2.
  let tickPage = 0
  let page2ListCalled = false
  assert.equal(
    await commandWithWorkerEngramDisabled(launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }), baseOptions({
      now: () => [0, 0, 100, 1800][Math.min(tickPage++, 3)],
      runExecutable: async (_exe, argv) => argv[1] !== 'worker-list' ? mainTask()
        : argv.includes('--cursor') ? (page2ListCalled = true, assert.fail('unexpected page 2 call')) : workerListOk([mainRow], { nextCursor: 'c2' })
    })),
    disabledCodex
  )
  assert.equal(page2ListCalled, false)

  // (b) Page-2 worker-list failures (throw, bad JSON, ok: false, non-array workers, Run-scoped), plus agent-less provisional main.
  const page2Failures: Array<[string, () => Promise<{ stdout: string; stderr: string }>, Record<string, unknown>?]> = [
    ['throw', async () => { throw new Error('page 2 failed') }],
    ['bad JSON', async () => ({ stdout: 'not-json', stderr: '' })],
    ['ok: false', async () => ({ stdout: JSON.stringify({ ok: false }), stderr: '' })],
    ['non-array workers', async () => ({ stdout: JSON.stringify({ ok: true, result: {} }), stderr: '' })],
    ['Run-scoped', async () => workerListOk([], { scope: { source: 'bound', run: 'run-1' } })],
    ['agent-less provisional main + page 2 throw', async () => { throw new Error('page 2 failed') }, { dispatchId: 'd-main', state: 'starting', workspace: WORKSPACE_ID, terminal: null }]
  ]
  for (const [label, respond, page1Row] of page2Failures) {
    const result = await commandWithWorkerEngramDisabled(launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }), baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-list') return argv.includes('--cursor') ? respond() : workerListOk([page1Row ?? mainRow], { nextCursor: 'c2' })
        if (argv[1] === 'worker-show') return workerShowOk({ state: 'starting', worktreeId: WORKSPACE_ID, agentTerminalHandle: null, startOptions: { agent: 'codex', mode: { mode: 'terminal' } } }, { runId: 'run-main', taskId: 't-main' })
        return mainTask()
      }
    }))
    assert.equal(result, disabledCodex, `expected conservative fallback on page-2 ${label}`)
  }

  // (c) Repeated nextCursor falls back conservatively; conclusive pagination stays undefined.
  assert.equal(
    await commandWithWorkerEngramDisabled(launchEvent({ agent: 'claude', command: 'claude --model sonnet', terminalId: 'term-1' }), baseOptions({
      runExecutable: async (_exe, argv) => argv[1] !== 'worker-list' ? mainTask()
        : argv.includes('--cursor') ? workerListOk([], { nextCursor: 'c-loop' }) : workerListOk([{ ...mainRow, agent: 'claude' }], { nextCursor: 'c-loop' })
    })),
    `claude --model sonnet --settings '${BUNDLED_CLAUDE_SETTINGS}'`
  )
  assert.equal(
    await commandWithWorkerEngramDisabled(launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }), baseOptions({
      runExecutable: async (_exe, argv) => argv[1] !== 'worker-list' ? mainTask()
        : argv.includes('--cursor') ? workerListOk([]) : workerListOk([mainRow], { nextCursor: 'c2' })
    })),
    undefined
  )

  // (d) Subsequent agent-less starting row whose worker-show --full fails or hits the deadline falls back conservatively.
  const fullShowFailures: Array<[string, () => Promise<{ stdout: string; stderr: string }>]> = [
    ['throw', async () => { throw new Error('full show failed') }],
    ['bad JSON', async () => ({ stdout: '{bad', stderr: '' })],
    ['ok: false', async () => ({ stdout: JSON.stringify({ ok: false }), stderr: '' })]
  ]
  const agentless = { dispatchId: 'd-agentless', state: 'starting', workspace: WORKSPACE_ID, terminal: null }
  const orders: Array<[string, unknown[][]]> = [
    ['after the main row', [[mainRow, agentless]]],
    ['before the main row', [[agentless, mainRow]]],
    ['on page 1 with the main row on page 2', [[agentless], [mainRow]]]
  ]
  for (const [label, respond] of fullShowFailures) {
    for (const [order, pages] of orders) {
      const result = await commandWithWorkerEngramDisabled(launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }), baseOptions({
        runExecutable: async (_exe, argv) => {
          if (argv[1] === 'worker-list') {
            const index = argv.includes('--cursor') ? 1 : 0
            return workerListOk(pages[index], index + 1 < pages.length ? { nextCursor: 'c2' } : {})
          }
          return argv[1] === 'worker-show' ? respond() : mainTask()
        }
      }))
      assert.equal(result, disabledCodex, `expected conservative fallback on agent-less worker-show ${label} ${order}`)
    }
  }

  let tickFullShow = 0
  let fullShowCalled = false
  assert.equal(
    await commandWithWorkerEngramDisabled(launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }), baseOptions({
      now: () => [0, 0, 100, 1800][Math.min(tickFullShow++, 3)],
      runExecutable: async (_exe, argv) => argv[1] === 'worker-list'
        ? workerListOk([mainRow, { dispatchId: 'd-agentless', state: 'starting', workspace: WORKSPACE_ID, terminal: null }])
        : argv[1] === 'worker-show' ? (fullShowCalled = true, assert.fail('unexpected worker-show')) : mainTask()
    })),
    disabledCodex
  )
  assert.equal(fullShowCalled, false)

  // Preserves fail-open behavior when no provisional main match was seen.
  let tickNoMain = 0
  assert.equal(
    await commandWithWorkerEngramDisabled(launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }), baseOptions({
      now: () => [0, 0, 1800][Math.min(tickNoMain++, 2)],
      runExecutable: async () => workerListOk([{ dispatchId: 'd-agentless', state: 'starting', workspace: WORKSPACE_ID, terminal: null }])
    })),
    undefined
  )
  assert.equal(
    await commandWithWorkerEngramDisabled(launchEvent({ agent: 'codex', command: 'codex', terminalId: 'term-1' }), baseOptions({
      runExecutable: async (_exe, argv) => {
        if (argv[1] === 'worker-list') return workerListOk([{ dispatchId: 'd-agentless', state: 'starting', workspace: WORKSPACE_ID, terminal: null }])
        throw new Error('full show failed')
      }
    })),
    undefined
  )
})
