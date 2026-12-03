import assert from 'node:assert/strict'
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test, type TestContext } from 'node:test'
import { commandWithWorkerEngramDisabled, type LaunchEvent, type LaunchHookOptions } from './launch-hook.ts'

const WORKSPACE_ID = 'ws-1::/tmp/workspace-a'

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
    getScript: async () => ({ error: 'no script' }),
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

test('matches provider/model agent strings and rejects prefix lookalikes without calling worker-show', async (t) => {
  const dir = await tempDir(t)
  const scriptPath = join(dir, 'profile.py')
  const settingsPath = join(dir, 'claude-worker-settings.json')
  await writeFile(scriptPath, '')
  await writeFile(settingsPath, '{}')

  const claudeResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude --model opus', workspaceId: WORKSPACE_ID }),
    baseOptions({
      getScript: async () => ({ path: scriptPath, source: 'profileScript setting' }),
      runExecutable: async (_exe, argv) => {
        assert.equal(argv[1], 'worker-list')
        return workerListOk([
          { dispatchId: 'd-claude', state: 'starting', agent: 'claude/claude-opus-5-5', workspace: WORKSPACE_ID, terminal: null }
        ])
      }
    })
  )
  assert.equal(claudeResult, `claude --model opus --settings '${settingsPath}'`)

  const codexResult = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex -m gpt-5.5', workspaceId: WORKSPACE_ID }),
    baseOptions({
      runExecutable: async (_exe, argv) => {
        assert.equal(argv[1], 'worker-list')
        return workerListOk([
          { dispatchId: 'd-codex', state: 'starting', agent: 'codex/gpt-5.5', workspace: WORKSPACE_ID, terminal: null }
        ])
      }
    })
  )
  assert.equal(codexResult, 'codex -m gpt-5.5 -c plugins.engram@engram.enabled=false')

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
  const scriptPath = join(dir, 'profile.py')
  const settingsPath = join(dir, 'claude-worker-settings.json')
  await writeFile(scriptPath, '')
  await writeFile(settingsPath, '{}')

  const result = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude --model opus', terminalId: 'term-9' }),
    baseOptions({
      platform: 'darwin',
      getScript: async () => ({ path: scriptPath, source: 'profileScript setting' }),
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
      getScript: async () => ({ path: 'C:\\Users\\max dev\\scripts\\profile.py', source: 'profileScript setting' }),
      isFile: async (p) => p === 'C:\\Users\\max dev\\scripts\\claude-worker-settings.json',
      runExecutable: startingClaude
    })
  )
  assert.equal(safe, 'claude --settings "C:\\Users\\max dev\\scripts\\claude-worker-settings.json"')

  for (const bad of [
    'C:\\Users\\max$dev\\scripts\\profile.py',
    'C:\\Users\\max"dev\\scripts\\profile.py',
    'C:\\Users\\max`dev\\scripts\\profile.py',
    'C:\\Users\\max%TEMP%\\scripts\\profile.py',
    'C:\\Users\\max!dev\\scripts\\profile.py',
    'C:\\Users\\max\ndev\\scripts\\profile.py'
  ]) {
    const rejected = await commandWithWorkerEngramDisabled(
      launchEvent({ agent: 'claude', command: 'claude', terminalId: 'term-1' }),
      baseOptions({
        platform: 'win32',
        getScript: async () => ({ path: bad, source: 'profileScript setting' }),
        isFile: async () => true,
        runExecutable: startingClaude
      })
    )
    assert.equal(rejected, undefined, `should reject unsafe Windows path: ${bad}`)
  }
})

test('starting Claude worker fails open when profileScript errors or claude-worker-settings.json is missing', async (t) => {
  const dir = await tempDir(t)
  const scriptPath = join(dir, 'profile.py')
  await writeFile(scriptPath, '')
  const startingClaude = async () => workerListOk([
    { dispatchId: 'd1', state: 'starting', agent: 'claude', workspace: WORKSPACE_ID, terminal: null }
  ])

  const missingScript = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude' }),
    baseOptions({
      getScript: async () => ({ error: 'not found' }),
      runExecutable: startingClaude
    })
  )
  assert.equal(missingScript, undefined)

  const missingSettings = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'claude', command: 'claude' }),
    baseOptions({
      getScript: async () => ({ path: scriptPath, source: 'profileScript setting' }),
      runExecutable: startingClaude
    })
  )
  assert.equal(missingSettings, undefined)
})

test('starting Codex worker disables plugin only when config.toml has no mcp_servers.engram (including comments)', async (t) => {
  const codexHome = await tempDir(t)
  await writeFile(
    join(codexHome, 'config.toml'),
    [
      '# [mcp_servers.engram]',
      'model = "gpt-5" # mcp_servers.engram = {}',
      '[mcp_servers.other]',
      'command = "other" # engram'
    ].join('\n')
  )

  const result = await commandWithWorkerEngramDisabled(
    launchEvent({ agent: 'codex', command: 'codex -m gpt-5', workspaceId: WORKSPACE_ID }),
    baseOptions({
      env: { CODEX_HOME: codexHome },
      runExecutable: async () => workerListOk([
        { dispatchId: 'd1', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
      ])
    })
  )
  assert.equal(result, 'codex -m gpt-5 -c plugins.engram@engram.enabled=false')
})

test('starting Codex worker disables both plugin and MCP server when CODEX_HOME or workspace config.toml defines mcp_servers.engram', async (t) => {
  const startingCodex = async () => workerListOk([
    { dispatchId: 'd1', state: 'starting', agent: 'codex', workspace: WORKSPACE_ID, terminal: null }
  ])

  const tomlVariants = [
    '[mcp_servers.engram]\ncommand = "engram"\n',
    '[mcp_servers."engram"]\ncommand = "engram"\n',
    "[mcp_servers.'engram']\ncommand = 'engram'\n",
    '[mcp_servers.engram.env]\nFOO = "bar"\n',
    '[mcp_servers]\nengram = { command = "engram" }\n',
    '[mcp_servers]\nengram.command = "engram"\n',
    'mcp_servers.engram.command = "engram"\n',
    'mcp_servers.engram = { command = "engram" }\n',
    '# don\'t trip on """ in a comment\n[mcp_servers.engram]\ncommand = "engram"\n'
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
    ['orchestration', 'worker-list', '--environment', 'local', '--json', '--cursor', 'c1']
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
