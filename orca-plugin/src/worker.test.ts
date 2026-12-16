import { copyFile, mkdir, mkdtemp, readFile, readdir, realpath, rm, symlink, utimes, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join, sep, win32 } from 'node:path'
import { test, type TestContext } from 'node:test'
import { setImmediate as nextTurn, setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'
import type { HostMethods } from 'orca/host'
import { assert, hostError, mockHost, mountWorker, type MockHostOptions } from 'orca/testing'
import type { OrcaWorkerApi } from 'orca/worker'
import * as main from './worker'
import type { Agent, State } from './protocol'
import { isFile } from './script'

const keys = {
  CLAUDE_CODE_SESSION_ID: 'parent-claude',
  CODEX_THREAD_ID: 'parent-codex',
  CODEX_SESSION_ID: 'parent-codex-legacy',
  ANTIGRAVITY_CONVERSATION_ID: 'parent-antigravity',
  ORCA_PANE_KEY: 'parent-orca',
  ODD_PROFILE: 'parent-profile',
  ODD_ORCHESTRATOR_MODE: 'organic',
  ODD_FLOW_AGENT: 'parent-agent',
  ORCA_TERMINAL_HANDLE: 'parent-terminal'
}
const env = { ...keys, ODD_FLOW_HOME: '/keep' }
const list = {
  path: null, default: null, profiles: [{ name: 'test', default: false, mode: 'organic', roles: {} }]
}
const currentScript = fileURLToPath(new URL('../../skills/odd-flow/scripts/profile.py', import.meta.url))
const oldScript = fileURLToPath(new URL('./fixtures/old-profile.py', import.meta.url))
const show = {
  profile: 'test', source: 'file default', session_key: null, agent: null,
  mode: 'organic', mode_source: 'default', rules: 'references/mode-organic.md',
  roles: {}, orca_terminal: null
}
const fakeRun: import('./worker').Runner = async (argv) => ({
  stdout: JSON.stringify(argv[2] === 'list' ? list : show),
  stderr: ''
})

function agent(kind: string, sessionId: string | null = kind): Agent & { stateStartedAt: number } {
  return { terminalId: kind, title: kind, agent: kind, sessionId, state: 'waiting', stateStartedAt: 0 }
}

const task = { title: 'T5 verify: panel session switching' }
const dispatched = { ...agent('claude', 'worker-sid'), task }
const terminalOnly = { ...dispatched, task: null }
const workerListArgv = ['orchestration', 'worker-list', '--environment', 'local', '--json']
const fakeOrca = '/fake/orca'
const statusHostResults = {
  // Drive status events explicitly instead of delivering the automatic initial snapshot.
  'workspace.readContext': () => { throw hostError('unavailable', 'No initial snapshot in this fixture.') },
  'statusBar.update': { ok: true as const }
}

function dispatches(terminals: (string | null)[] = [], nextCursor?: string) {
  return dispatchResult(terminals.map((terminal, index) => ({ dispatchId: `dispatch-${terminal}-${index}`, terminal })),
    nextCursor)
}

function dispatchResult(workers: { dispatchId: string; terminal?: string | null }[], nextCursor?: string) {
  return {
    stdout: JSON.stringify({ ok: true, result: {
      workers: workers.map((row) => ({ ...row, state: 'succeeded', liveness: 'exited' })),
      nextCursor
    } }),
    stderr: ''
  }
}

async function fixture(
  settings: MockHostOptions['settings'],
  agents: ReturnType<typeof agent>[],
  options: Partial<import('./worker').WorkerOptions> = {},
  results: MockHostOptions['results'] = { 'agents.list': { agents } },
  double: (api: OrcaWorkerApi) => OrcaWorkerApi = (api) => api
) {
  const host = mockHost({
    capabilities: ['agent:read', 'workspace:read', 'settings:own'],
    settings,
    results: { ...statusHostResults, ...results }
  })
  const defaults = {
    env, run: fakeRun, resolveOrca: async () => fakeOrca, runExecutable: async () => dispatches(),
    scheduleRefresh: () => () => {}, platform: 'linux' as const
  }
  let stop: (() => void) | undefined
  const activate = main.createWorker({ ...defaults, ...options })
  return mountWorker({
    default: (api) => { stop = activate(double(api)) },
    deactivate: () => stop?.()
  }, { host })
}

// mockHost rejects blank session IDs, so this answers agents.list without its schema check.
function uncheckedAgentList(orca: OrcaWorkerApi, list: () => HostMethods['agents.list']['result']): OrcaWorkerApi {
  const call = ((method, ...args) => method === 'agents.list'
    ? Promise.resolve(list())
    : orca.host.call(method, ...args)) as OrcaWorkerApi['host']['call']
  return { ...orca, host: { ...orca.host, call } }
}

async function temp(t: { after: (cleanup: () => Promise<void>) => void }): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), 'odd-flow-orca-test-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  return dir
}

async function nodePreload(home: string, source: string): Promise<string> {
  const preload = join(home, 'preload.cjs')
  await writeFile(preload, source)
  return `--require "${preload.split(sep).join('/')}"`
}

const sleepPreload = 'Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20000)\n'

async function scriptAt(path: string): Promise<string> {
  await mkdir(dirname(path), { recursive: true })
  await writeFile(path, '')
  return path
}

test('uses the focused workspace and maps Claude, Codex and Antigravity to one clean session variable each', async () => {
  const script = currentScript
  const agents = [agent('claude'), agent('codex'), agent('antigravity')]
  const calls: { argv: readonly string[]; env: Record<string, string | undefined> }[] = []
  const worker = await fixture({ profileScript: script }, agents, {
    run: async (argv, childEnv) => { calls.push({ argv, env: childEnv }); return fakeRun(argv, childEnv) }
  })
  const state = await worker.request('state')
  assert.deepEqual(state.profiles, list)
  assert.deepEqual(state.agents, agents.map((identity) => ({ ...identity, odd: show })))
  assert.deepEqual(worker.host.callsOf('agents.list'), [undefined])
  assert.deepEqual(calls, [
    { argv: ['-I', script, 'list', '--json'], env: { ODD_FLOW_HOME: '/keep' } },
    { argv: ['-I', script, 'show', '--json'], env: { ODD_FLOW_HOME: '/keep', CLAUDE_CODE_SESSION_ID: 'claude' } },
    { argv: ['-I', script, 'show', '--json'], env: { ODD_FLOW_HOME: '/keep', CODEX_THREAD_ID: 'codex' } },
    { argv: ['-I', script, 'show', '--json'], env: { ODD_FLOW_HOME: '/keep', ANTIGRAVITY_CONVERSATION_ID: 'antigravity' } }
  ])
  assert.deepEqual(worker.refusals, [])
  await worker.deactivate()
})

test('on Windows gives child processes the Roaming APPDATA from home unless APPDATA is already set', async () => {
  for (const [childEnv, appData] of [
    [env, 'C:\\Users\\max\\AppData\\Roaming'],
    [{ ...env, APPDATA: 'D:\\Roaming' }, 'D:\\Roaming']
  ] as const) {
    const envs: Record<string, string | undefined>[] = []
    const worker = await fixture({ profileScript: currentScript }, [], {
      env: childEnv, home: 'C:\\Users\\max', platform: 'win32',
      run: async (argv, runEnv) => { envs.push(runEnv); return fakeRun(argv, runEnv) },
      runExecutable: async (_executable, argv, cliEnv) => {
        envs.push(cliEnv)
        return argv[1] === 'run-list' ? cliOk({ runs: [] }) : dispatches()
      }
    })
    try {
      await worker.request('state')
      assert.ok(envs.length > 0, 'at least one CLI environment should be captured')
      for (const seen of envs) assert.deepEqual(seen, { ODD_FLOW_HOME: '/keep', APPDATA: appData })
    } finally {
      await worker.deactivate()
    }
  }
})

test('skips Show for unsupported agents and agents with no session id, with a reason', async () => {
  const script = currentScript
  const commands: string[] = []
  const worker = await fixture({ profileScript: script }, [agent('pi'), agent('codex', null)], {
    run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  const { agents } = await worker.request('state')
  assert.deepEqual(commands, ['list'])
  assert.deepEqual(agents.map((row) => row.odd), [null, null])
  assert.match(agents[0].reason ?? '', /unsupported/i)
  assert.match(agents[1].reason ?? '', /session id/i)
  await worker.deactivate()
})

test('reports the worker task without running a process for its row', async () => {
  const commands: string[] = []
  const worker = await fixture({ profileScript: currentScript }, [dispatched], {
    run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  const { agents } = await worker.request('state')
  assert.deepEqual(commands, ['list'])
  assert.deepEqual(agents.map(({ task, isWorker, odd }) => ({ task, isWorker, odd })),
    [{ task, isWorker: true, odd: null }])
  await worker.deactivate()
})

test('marks a taskless row from a later dispatch page and skips its show without changing other rows', async () => {
  const python: string[][] = []
  const dispatchArgv: string[][] = []
  const worker = await fixture({ profileScript: currentScript }, [terminalOnly, agent('codex')], {
    run: async (argv, childEnv) => {
      python.push([...argv])
      return fakeRun(argv, childEnv)
    },
    runExecutable: async (executable, argv) => {
      assert.equal(executable, fakeOrca)
      dispatchArgv.push([...argv])
      if (argv[1] === 'run-list') return cliOk({ runs: [] })
      if (argv.includes('--cursor')) return dispatches([terminalOnly.terminalId])
      return dispatchResult([{ dispatchId: 'null-terminal', terminal: null }, { dispatchId: 'without-terminal' }], 'next')
    }
  })
  try {
    const state = await worker.request('state')
    assert.deepEqual(dispatchArgv, [workerListArgv, [...workerListArgv, '--cursor', 'next'], runListArgv])
    assert.deepEqual(state.agents.map(({ isWorker, odd }) => [isWorker, odd]), [[true, null], [undefined, show]])
    assert.deepEqual(python.map((argv) => argv[2]), ['list', 'show'])
  } finally {
    await worker.deactivate()
  }
})

test('stops at the page with a known dispatch ID and rebuilds the full cache on restart', async () => {
  const cursors: (string | undefined)[] = []
  let newPage = false
  const options: Partial<main.WorkerOptions> = {
    runExecutable: async (_executable, argv) => {
      const cursor = argv[6]
      cursors.push(cursor)
      if (cursor === 'older') return dispatches([terminalOnly.terminalId])
      if (!cursor && newPage) return dispatches(['new-terminal'], 'known')
      return dispatchResult([{ dispatchId: 'known-without-terminal' }], 'older')
    }
  }
  const mount = () => fixture({ profileScript: currentScript }, [terminalOnly], options)
  const worker = await mount()
  try {
    assert.equal((await worker.request('state')).agents[0].isWorker, true)
    assert.deepEqual(cursors.splice(0), [undefined, 'older'])
    newPage = true
    assert.equal((await worker.request('state')).agents[0].isWorker, true)
    assert.deepEqual(cursors.splice(0), [undefined, 'known'])
  } finally {
    await worker.deactivate()
  }
  const restarted = await mount()
  try {
    assert.equal((await restarted.request('state')).agents[0].isWorker, true)
    assert.deepEqual(cursors, [undefined, 'known', 'older'])
  } finally {
    await restarted.deactivate()
  }
})

test('marks a newly dispatched row on the next state read and skips its show', async () => {
  let added = false
  const commands: string[] = []
  const cursors: (string | undefined)[] = []
  const worker = await fixture({ profileScript: currentScript }, [terminalOnly], {
    run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) },
    runExecutable: async (_executable, argv) => {
      if (argv[1] === 'run-list') return cliOk({ runs: [] })
      cursors.push(argv[6])
      if (argv[6]) return dispatches(['older-terminal'])
      return dispatchResult([
        ...(added ? [{ dispatchId: 'new-dispatch', terminal: terminalOnly.terminalId }] : []),
        { dispatchId: 'known', terminal: 'unrelated-terminal' }
      ], 'older')
    }
  })
  try {
    assert.equal((await worker.request('state')).agents[0].isWorker, undefined)
    assert.deepEqual(commands.splice(0), ['list', 'show'])
    assert.deepEqual(cursors.splice(0), [undefined, 'older'])
    added = true
    const { agents } = await worker.request('state')
    assert.deepEqual([agents[0].isWorker, agents[0].odd], [true, null])
    assert.deepEqual(commands, ['list'])
    assert.deepEqual(cursors, [undefined])
  } finally {
    await worker.deactivate()
  }
})

test('gives each page five seconds and does not cache IDs or terminals from a timed-out read', async () => {
  let phase: 'seed' | 'timeout' | 'recover' = 'seed'
  const commands: string[] = []
  const timeoutBudgets: (number | undefined)[] = []
  const existing = { dispatchId: 'existing' }
  const worker = await fixture({ profileScript: currentScript }, [terminalOnly, agent('codex')], {
    run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) },
    runExecutable: async (_executable, argv, _env, _signal, timeout) => {
      if (argv[1] === 'run-list') return cliOk({ runs: [] })
      if (phase === 'seed') return dispatchResult([existing])
      if (phase === 'timeout') timeoutBudgets.push(timeout)
      if (!argv[6]) return dispatchResult(
        [{ dispatchId: 'tentative', terminal: phase === 'timeout' ? 'codex' : null }], 'next'
      )
      if (phase === 'timeout') throw new Error('Orca CLI timed out.')
      return dispatchResult([{ dispatchId: 'another', terminal: terminalOnly.terminalId }, existing])
    }
  })
  try {
    await worker.request('state')
    commands.length = 0
    phase = 'timeout'
    const failed = await worker.request('state')
    assert.match(failed.workerCheckError ?? '', /timed out/)
    assert.deepEqual(failed.agents.map((row) => row.odd), [null, null])
    assert.deepEqual(commands, [])
    phase = 'recover'
    const recovered = await worker.request('state')
    assert.equal(recovered.workerCheckError, undefined)
    assert.deepEqual(recovered.agents.map(({ isWorker, odd }) => [isWorker, odd]), [[true, null], [undefined, show]])
    assert.deepEqual(timeoutBudgets, [5000, 5000])
  } finally {
    await worker.deactivate()
  }
})

test('loads many pages on a cold read even when their elapsed time exceeds five seconds', async () => {
  let pages = 0
  const worker = await fixture({ profileScript: currentScript }, [terminalOnly], {
    runExecutable: async (_executable, _argv, _env, _signal, timeout) => {
      const page = ++pages
      const elapsed = page === 1 ? 4800 : 350
      if (timeout === undefined || timeout < elapsed) throw new Error('Orca CLI timed out.')
      if (page <= 2) await delay(elapsed)
      return page === 36
        ? dispatches([terminalOnly.terminalId])
        : dispatchResult([{ dispatchId: `dispatch-${page}` }], String(page + 1))
    }
  })
  try {
    const { agents, workerCheckError } = await worker.request('state')
    assert.equal(workerCheckError, undefined)
    assert.equal(agents[0].isWorker, true)
    assert.equal(pages, 36)
  } finally {
    await worker.deactivate()
  }
})

test('reports the shorter page timeout applied near the dispatch scan deadline', async (t) => {
  const NODE_OPTIONS = await nodePreload(await temp(t), sleepPreload)
  // The scan fixes its deadline before it resolves the executable, so 250 ms of budget remain.
  let nearDeadline = false
  t.mock.method(performance, 'now', () => nearDeadline ? 59_750 : 0)
  const worker = await fixture({ profileScript: currentScript }, [terminalOnly], {
    // Node preloads the sleeper before it would fail to load the dispatch-list argv as a script.
    env: { NODE_OPTIONS },
    resolveOrca: async () => { nearDeadline = true; return process.execPath },
    runExecutable: undefined
  })
  try {
    const { workerCheckError } = await worker.request('state')
    assert.equal(workerCheckError, 'Could not check dispatched workers: Orca CLI timed out after 0.25 seconds.')
  } finally {
    await worker.deactivate()
  }
})

test('resolves an absolute configured file, then an executable on PATH, then the bundled file', {
  skip: process.platform === 'win32' && 'relies on the POSIX executable bit to pass over a non-executable file on PATH'
}, async (t) => {
  const home = await temp(t)
  const configured = await scriptAt(join(home, 'configured'))
  const first = join(home, 'first')
  const second = join(home, 'second')
  const installed = join(second, 'orca')
  const bundled = await scriptAt(join(home, 'bundled/orca'))
  await scriptAt(join(first, 'orca'))
  await mkdir(second)
  await writeFile(installed, '', { mode: 0o755 })
  const PATH = [first, second].join(':')
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: configured, PATH }, bundled), configured)
  for (const invalid of ['orca', join(home, 'missing'), first]) {
    assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: invalid, PATH }, bundled), installed)
  }
  assert.equal(await main.resolveOrcaExecutable({ PATH: first }, bundled), bundled)
  assert.equal(await main.resolveOrcaExecutable({}, join(home, 'missing')), undefined)
})

test('skips empty and relative PATH segments when resolving orca on POSIX', {
  skip: process.platform === 'win32' && 'uses POSIX PATH delimiter and executable bit'
}, async (t) => {
  const home = await temp(t)
  const first = join(home, 'first')
  const second = join(home, 'second')
  const installed = join(second, 'orca')
  const bundled = await scriptAt(join(home, 'bundled/orca'))
  await scriptAt(join(first, 'orca'))
  await mkdir(second)
  await writeFile(installed, '', { mode: 0o755 })
  await writeFile(join(home, 'orca'), '', { mode: 0o755 })
  await mkdir(join(home, 'rel'))
  await writeFile(join(home, 'rel', 'orca'), '', { mode: 0o755 })
  const PATH = [first, second].join(':')

  const cwd = t.mock.method(process, 'cwd', () => home)
  try {
    assert.equal(await main.resolveOrcaExecutable({ PATH: `:${PATH}` }, bundled), installed)
    assert.equal(await main.resolveOrcaExecutable({ PATH: `${first}::${second}` }, bundled), installed)
    assert.equal(await main.resolveOrcaExecutable({ PATH: `${first}:` }, bundled), bundled)
    assert.equal(await main.resolveOrcaExecutable({ PATH: '' }, bundled), bundled)
    assert.equal(await main.resolveOrcaExecutable({ PATH: `.:${PATH}` }, bundled), installed)
    assert.equal(await main.resolveOrcaExecutable({ PATH: '.' }, bundled), bundled)
    assert.equal(await main.resolveOrcaExecutable({ PATH: `rel:${PATH}` }, bundled), installed)
    assert.equal(await main.resolveOrcaExecutable({ PATH: 'rel' }, bundled), bundled)
    assert.equal(await main.resolveOrcaExecutable({ PATH: `./rel:${PATH}` }, bundled), installed)
  } finally {
    cwd.mock.restore()
  }
})

test('resolves an absolute configured file, then orca.exe on PATH, then the bundled file on Windows', {
  skip: process.platform !== 'win32'
}, async (t) => {
  const home = await temp(t)
  const configured = await scriptAt(join(home, 'configured.exe'))
  const first = join(home, 'first')
  const second = join(home, 'second')
  const installed = await scriptAt(join(second, 'orca.exe'))
  const bundled = await scriptAt(join(home, 'bundled', 'orca.exe'))
  const missing = join(home, 'missing.exe')
  const cmdOnly = await scriptAt(join(home, 'cmd-only', 'orca.cmd'))
  const batOnly = await scriptAt(join(home, 'bat-only', 'orca.bat'))
  const upperCmdOnly = await scriptAt(join(home, 'upper-cmd-only', 'ORCA.CMD'))
  const cmdWithExeDir = join(home, 'cmd-with-exe')
  const cmdWithExe = await scriptAt(join(cmdWithExeDir, 'orca.cmd'))
  const upperCmdWithExe = await scriptAt(join(cmdWithExeDir, 'ORCA.CMD'))
  const batWithExe = await scriptAt(join(cmdWithExeDir, 'orca.BAT'))
  const siblingExe = await scriptAt(join(cmdWithExeDir, 'orca.exe'))
  await scriptAt(join(first, 'orca.cmd'))
  await scriptAt(join(first, 'orca.bat'))
  await mkdir(join(first, 'orca.exe'))
  const Path = [first, second].join(';')

  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: configured, Path }, bundled), configured)
  for (const invalid of ['orca.exe', missing, first]) {
    assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: invalid, Path }, bundled), installed)
  }
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: cmdWithExe, Path }, bundled), siblingExe)
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: upperCmdWithExe, Path }, bundled), siblingExe)
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: batWithExe, Path }, bundled), siblingExe)
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: cmdOnly, Path }, bundled), installed)
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: batOnly, Path }, bundled), installed)
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: upperCmdOnly, Path }, bundled), installed)
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: cmdOnly, Path: first }, bundled), bundled)
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: join(first, 'orca.cmd'), Path }, bundled), installed)
  assert.equal(await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: join(first, 'orca.bat'), Path }, bundled), installed)
  assert.equal(await main.resolveOrcaExecutable({ path: Path }, bundled), installed)
  assert.equal(await main.resolveOrcaExecutable({ PATH: Path }, bundled), installed)
  assert.equal(await main.resolveOrcaExecutable({ PaTh: Path }, bundled), installed)
  assert.equal(await main.resolveOrcaExecutable({ PATH: undefined, Path }, missing), installed)
  assert.equal(await main.resolveOrcaExecutable({ path: undefined, PATH: Path }, missing), installed)
  assert.equal(await main.resolveOrcaExecutable({ Path: first, PATH: second }, missing), installed)
  assert.equal(await main.resolveOrcaExecutable({ PATH: first }, bundled), bundled)
  assert.equal(await main.resolveOrcaExecutable({ PATH: first }, missing), undefined)

  await scriptAt(join(home, 'orca.exe'))
  await scriptAt(join(home, 'rel', 'orca.exe'))
  const cwd = t.mock.method(process, 'cwd', () => home)
  try {
    assert.equal(await main.resolveOrcaExecutable({ Path: `;${Path}` }, bundled), installed)
    assert.equal(await main.resolveOrcaExecutable({ Path: `${first};;${second}` }, bundled), installed)
    assert.equal(await main.resolveOrcaExecutable({ Path: `${first};` }, bundled), bundled)
    assert.equal(await main.resolveOrcaExecutable({ Path: '' }, bundled), bundled)
    assert.equal(await main.resolveOrcaExecutable({ Path: `.;${Path}` }, bundled), installed)
    assert.equal(await main.resolveOrcaExecutable({ Path: '.' }, bundled), bundled)
    assert.equal(await main.resolveOrcaExecutable({ Path: `rel;${Path}` }, bundled), installed)
    assert.equal(await main.resolveOrcaExecutable({ Path: 'rel' }, bundled), bundled)
    assert.equal(await main.resolveOrcaExecutable({ Path: `.\\rel;${Path}` }, bundled), installed)
  } finally {
    cwd.mock.restore()
  }
})

test('on win32 rejects drive-relative paths in ORCA_CLI_COMMAND and PATH and accepts UNC prefixes', async () => {
  const files = new Set([
    'D:\\repo\\orca.exe',
    'C:\\repo\\orca.exe',
    'C:\\real\\orca.exe',
    '\\\\server\\share\\orca.exe',
    '\\\\server\\share\\bin\\orca.exe',
    '//server/share/orca.exe',
    'C:\\bundled\\orca.exe'
  ])
  const realPaths = new Map<string, string>([...files].map((p) => [p, p]))
  const options = {
    platform: 'win32' as const,
    isFile: async (path: string) => files.has(path),
    realpath: async (path: string) => {
      const target = realPaths.get(path)
      if (!target) throw new Error(`ENOENT: ${path}`)
      return target
    }
  }
  const bundled = 'C:\\bundled\\orca.exe'

  assert.equal(
    await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: '\\repo\\orca.exe', Path: '\\repo;C:\\real' }, bundled, options),
    'C:\\real\\orca.exe'
  )
  assert.equal(
    await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: 'C:repo\\orca.exe', Path: 'C:repo;C:\\real' }, bundled, options),
    'C:\\real\\orca.exe'
  )
  assert.equal(
    await main.resolveOrcaExecutable({ Path: '\\repo;C:repo;/repo' }, bundled, options),
    bundled
  )
  assert.equal(
    await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: '\\\\server\\share\\orca.exe', Path: 'C:\\real' }, bundled, options),
    '\\\\server\\share\\orca.exe'
  )
  assert.equal(
    await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: '//server/share/orca.exe', Path: 'C:\\real' }, bundled, options),
    '//server/share/orca.exe'
  )
  assert.equal(
    await main.resolveOrcaExecutable({ Path: '\\repo;\\\\server\\share;C:\\real' }, bundled, options),
    '\\\\server\\share\\orca.exe'
  )
  assert.equal(
    await main.resolveOrcaExecutable({ Path: '//server/share/bin;C:\\real' }, bundled, options),
    '\\\\server\\share\\bin\\orca.exe'
  )
})

test('on win32 never returns a drive-relative ORCA_CLI_COMMAND or PATH candidate, even when it exists', async () => {
  const seen: string[] = []
  const options = {
    platform: 'win32' as const,
    isFile: async (path: string) => { seen.push(path); return true },
    realpath: async (path: string) => path
  }
  assert.equal(
    await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: '\\repo\\orca.exe', Path: '\\repo;C:repo;C:\\real' }, 'C:\\b\\orca.exe', options),
    'C:\\real\\orca.exe'
  )
  assert.deepEqual(seen, ['C:\\real\\orca.exe'])
})

test('on win32 rejects symlinked orca.exe targeting .cmd or .bat while keeping configured .cmd sibling lookup', async (t) => {
  const dir = await temp(t)
  const shimDir = join(dir, 'shim')
  const batDir = join(dir, 'bat')
  const cmdSiblingDir = join(dir, 'cmd-sibling')
  const cmdSymlinkSiblingDir = join(dir, 'cmd-symlink-sibling')
  const realDir = join(dir, 'real')
  await mkdir(shimDir)
  await mkdir(batDir)
  await mkdir(cmdSiblingDir)
  await mkdir(cmdSymlinkSiblingDir)
  await mkdir(realDir)

  const cmdTarget = await scriptAt(join(shimDir, 'orca.cmd'))
  const batTarget = await scriptAt(join(batDir, 'orca.BAT'))
  await scriptAt(join(cmdSiblingDir, 'orca.cmd'))
  await scriptAt(join(cmdSiblingDir, 'orca.exe'))
  const symlinkSiblingTarget = await scriptAt(join(cmdSymlinkSiblingDir, 'orca.cmd'))
  await scriptAt(join(realDir, 'orca.exe'))

  try {
    await symlink(cmdTarget, join(shimDir, 'orca.exe'))
    await symlink(batTarget, join(batDir, 'orca.exe'))
    await symlink(symlinkSiblingTarget, join(cmdSymlinkSiblingDir, 'orca.exe'))
  } catch (error) {
    if (error && typeof error === 'object' && 'code' in error && (error.code === 'EPERM' || error.code === 'EACCES')) {
      t.skip(`OS refused symlink creation (${error.code})`)
      return
    }
    throw error
  }

  const winRoot = 'C:\\winroot'
  const toLocal = (winPath: string) => {
    if (/^C:\\winroot(?:$|[\\/])/i.test(winPath)) {
      const rest = winPath.slice(winRoot.length).replace(/^[\\/]+/, '')
      return rest ? join(dir, ...rest.split(/[\\/]/)) : dir
    }
    return winPath
  }
  const options = {
    platform: 'win32' as const,
    isFile: (path: string) => isFile(toLocal(path)),
    realpath: (path: string) => realpath(toLocal(path))
  }
  const bundled = 'C:\\winroot\\missing.exe'

  assert.equal(
    await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: 'C:\\winroot\\shim\\orca.exe', Path: 'C:\\winroot\\real' }, bundled, options),
    'C:\\winroot\\real\\orca.exe'
  )
  assert.equal(
    await main.resolveOrcaExecutable({ Path: 'C:\\winroot\\shim;C:\\winroot\\bat;C:\\winroot\\real' }, bundled, options),
    'C:\\winroot\\real\\orca.exe'
  )
  assert.equal(
    await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: 'C:\\winroot\\cmd-sibling\\orca.cmd', Path: 'C:\\winroot\\real' }, bundled, options),
    'C:\\winroot\\cmd-sibling\\orca.exe'
  )
  assert.equal(
    await main.resolveOrcaExecutable({ ORCA_CLI_COMMAND: 'C:\\winroot\\cmd-symlink-sibling\\orca.cmd', Path: 'C:\\winroot\\real' }, bundled, options),
    'C:\\winroot\\real\\orca.exe'
  )
})

test('executes the Orca file directly and passes the dispatch list argv unchanged', async (t) => {
  const home = await temp(t)
  const executable = join(home, 'orca literal; $(printf marker).exe')
  await copyFile(process.execPath, executable)
  // Node resolves the script argument in process.argv; the report retains the original command line.
  const NODE_OPTIONS = await nodePreload(home, `
require('node:assert/strict').deepEqual(process.report.getReport().header.commandLine.slice(1), ${JSON.stringify(workerListArgv)})
require('node:fs').writeSync(1, ${JSON.stringify(dispatches([terminalOnly.terminalId]).stdout)})
process.exit(0)
`)
  const worker = await fixture({ profileScript: currentScript }, [terminalOnly], {
    env: { ORCA_CLI_COMMAND: executable, NODE_OPTIONS }, resolveOrca: undefined, runExecutable: undefined
  })
  try {
    const state = await worker.request('state')
    assert.equal(state.workerCheckError, undefined)
    assert.equal(state.agents[0].isWorker, true)
  } finally {
    await worker.deactivate()
  }
})

test('keeps nonzero-exit and malformed-JSON failures in their own rows and retains stderr', async () => {
  const script = currentScript
  const worker = await fixture({ profileScript: script }, [agent('claude'), agent('codex'), agent('antigravity')], {
    run: async (argv, childEnv) => {
      if (childEnv.CLAUDE_CODE_SESSION_ID) throw Object.assign(new Error('exit 2'), { stderr: 'unsupported flag' })
      if (childEnv.CODEX_THREAD_ID) return { stdout: 'not JSON', stderr: 'bad response detail' }
      return fakeRun(argv, childEnv)
    }
  })
  const { agents } = await worker.request('state')
  assert.match(String(agents[0].odd), /unsupported flag/)
  assert.match(String(agents[1].odd), /bad response detail/)
  assert.deepEqual(agents[2].odd, show)
  await worker.deactivate()
})

const SCRIPT_SUFFIX = 'skills/odd-flow/scripts/profile.py'

async function installs(home: string, versions: { claude?: string; codex?: string; gemini?: string | null }) {
  const claude = versions.claude ? await scriptAt(join(home, '.claude/plugins/cache/odd-flow/odd-flow', versions.claude, SCRIPT_SUFFIX)) : ''
  const codex = versions.codex ? await scriptAt(join(home, '.codex/plugins/cache/odd-flow/odd-flow', versions.codex, SCRIPT_SUFFIX)) : ''
  const root = join(home, '.gemini/config/plugins/odd-flow')
  const gemini = versions.gemini === undefined ? '' : await scriptAt(join(root, SCRIPT_SUFFIX))
  if (versions.gemini) {
    await mkdir(join(root, '.antigravity-plugin'), { recursive: true })
    await writeFile(join(root, '.antigravity-plugin/plugin.json'), JSON.stringify({ version: versions.gemini }))
  }
  return { claude, codex, gemini }
}

async function resolved(home: string, profileScript = '') {
  const worker = await fixture({ profileScript }, [], { home })
  try {
    return (await worker.request('state')).script
  } finally {
    await worker.deactivate()
  }
}

test('uses the explicit setting over every installed location', async (t) => {
  const home = await temp(t)
  const setting = await scriptAt(join(home, 'explicit/profile.py'))
  await installs(home, { claude: '1.0.0', codex: '2.0.0', gemini: '3.0.0' })
  assert.deepEqual(await resolved(home, setting), { path: setting, source: 'profileScript setting' })
})

test('picks the newest semver directory within a cache', async (t) => {
  const home = await temp(t)
  const claudeCache = join(home, '.claude/plugins/cache/odd-flow/odd-flow')
  for (const version of ['1.9.9', '1.10.0-rc.1', 'invalid']) await scriptAt(join(claudeCache, version, SCRIPT_SUFFIX))
  const claude = await scriptAt(join(claudeCache, '1.10.0', SCRIPT_SUFFIX))
  assert.deepEqual(await resolved(home), { path: claude, source: 'Claude cache' })
})

test('skips an orphaned higher cache version when an active lower version exists', async (t) => {
  const home = await temp(t)
  const claudeCache = join(home, '.claude/plugins/cache/odd-flow/odd-flow')
  const active = await scriptAt(join(claudeCache, '0.9.0', SCRIPT_SUFFIX))
  await scriptAt(join(claudeCache, '0.10.0', SCRIPT_SUFFIX))
  await writeFile(join(claudeCache, '0.10.0', '.orphaned_at'), '')
  assert.deepEqual(await resolved(home), { path: active, source: 'Claude cache' })
})

test('picks the newest orphaned cache version when no active version exists', async (t) => {
  const home = await temp(t)
  const claudeCache = join(home, '.claude/plugins/cache/odd-flow/odd-flow')
  await scriptAt(join(claudeCache, '0.9.0', SCRIPT_SUFFIX))
  await writeFile(join(claudeCache, '0.9.0', '.orphaned_at'), '')
  const newestOrphaned = await scriptAt(join(claudeCache, '0.10.0', SCRIPT_SUFFIX))
  await writeFile(join(claudeCache, '0.10.0', '.orphaned_at'), '')
  assert.deepEqual(await resolved(home), { path: newestOrphaned, source: 'Claude cache' })
})

test('compares the newest active cache version across locations rather than an orphaned higher version', async (t) => {
  const home = await temp(t)
  const claudeCache = join(home, '.claude/plugins/cache/odd-flow/odd-flow')
  await scriptAt(join(claudeCache, '0.9.0', SCRIPT_SUFFIX))
  await scriptAt(join(claudeCache, '0.10.0', SCRIPT_SUFFIX))
  await mkdir(join(claudeCache, '0.10.0', '.orphaned_at'))
  const codex = await scriptAt(join(home, '.codex/plugins/cache/odd-flow/odd-flow/0.9.5', SCRIPT_SUFFIX))
  assert.deepEqual(await resolved(home), { path: codex, source: 'Codex cache' })
})

test('picks the newest version across locations', async (t) => {
  const home = await temp(t)
  const paths = await installs(home, { claude: '0.3.0', codex: '0.5.0' })
  assert.deepEqual(await resolved(home), { path: paths.codex, source: 'Codex cache' })
  const second = await temp(t)
  const other = await installs(second, { claude: '1.10.0', codex: '2.0.0' })
  assert.deepEqual(await resolved(second), { path: other.codex, source: 'Codex cache' })
})

test('picks a newer Antigravity install by its plugin manifest version', async (t) => {
  const home = await temp(t)
  const paths = await installs(home, { claude: '0.3.0', codex: '0.4.0', gemini: '0.5.0' })
  assert.deepEqual(await resolved(home), { path: paths.gemini, source: 'Gemini config' })
})

async function stamp(paths: string[], seconds: number) {
  for (const path of paths) await utimes(path, seconds, seconds)
}

test('keeps Claude, then Codex, then Gemini on equal versions and equal modification times', async (t) => {
  const home = await temp(t)
  const paths = await installs(home, { claude: '1.0.0', codex: '1.0.0', gemini: '1.0.0' })
  await stamp([paths.claude, paths.codex, paths.gemini], 1_700_000_000)
  assert.deepEqual(await resolved(home), { path: paths.claude, source: 'Claude cache' })
  await rm(join(home, '.claude'), { recursive: true })
  assert.deepEqual(await resolved(home), { path: paths.codex, source: 'Codex cache' })
  await rm(join(home, '.codex'), { recursive: true })
  assert.deepEqual(await resolved(home), { path: paths.gemini, source: 'Gemini config' })
})

test('picks the newer profile.py on equal versions', async (t) => {
  const home = await temp(t)
  const paths = await installs(home, { claude: '1.0.0', codex: '1.0.0' })
  await stamp([paths.claude], 1_700_000_000)
  await stamp([paths.codex], 1_700_000_100)
  assert.deepEqual(await resolved(home), { path: paths.codex, source: 'Codex cache' })

  const second = await temp(t)
  const other = await installs(second, { claude: '1.0.0', codex: '1.0.0', gemini: '1.0.0' })
  await stamp([other.claude, other.codex], 1_700_000_000)
  await stamp([other.gemini], 1_700_000_100)
  assert.deepEqual(await resolved(second), { path: other.gemini, source: 'Gemini config' })
})

test('lets a newer version beat an older version with a newer profile.py', async (t) => {
  const home = await temp(t)
  const paths = await installs(home, { claude: '1.1.0', codex: '1.0.0' })
  await stamp([paths.claude], 1_700_000_000)
  await stamp([paths.codex], 1_700_000_100)
  assert.deepEqual(await resolved(home), { path: paths.claude, source: 'Claude cache' })
})

test('ranks Antigravity without a valid manifest version last despite a newer profile.py', async (t) => {
  const home = await temp(t)
  const paths = await installs(home, { claude: '0.1.0', gemini: null })
  await stamp([paths.claude], 1_700_000_000)
  await stamp([paths.gemini], 1_700_000_100)
  assert.deepEqual(await resolved(home), { path: paths.claude, source: 'Claude cache' })
})

test('treats Antigravity without a valid manifest version as the last choice', async (t) => {
  for (const manifest of [undefined, '{not json', JSON.stringify({ version: 'latest' })]) {
    const home = await temp(t)
    const paths = await installs(home, { claude: '0.1.0', gemini: null })
    const root = join(home, '.gemini/config/plugins/odd-flow')
    if (manifest !== undefined) {
      await mkdir(join(root, '.antigravity-plugin'), { recursive: true })
      await writeFile(join(root, '.antigravity-plugin/plugin.json'), manifest)
    }
    assert.deepEqual(await resolved(home), { path: paths.claude, source: 'Claude cache' })
    await rm(join(home, '.claude'), { recursive: true })
    assert.deepEqual(await resolved(home), { path: paths.gemini, source: 'Gemini config' })
  }
})

test('passes worker env to resolveScript for CLAUDE_CONFIG_DIR and CODEX_HOME', async (t) => {
  const home = await temp(t)
  const cfg = join(home, 'custom-claude')
  const codexHome = join(home, 'custom-codex')
  const claudeScript = await scriptAt(join(cfg, 'plugins/cache/odd-flow/odd-flow/0.5.0', SCRIPT_SUFFIX))
  await scriptAt(join(home, '.claude/plugins/cache/odd-flow/odd-flow/0.9.0', SCRIPT_SUFFIX))

  const claudeWorker = await fixture({ profileScript: '' }, [], { home, env: { ...env, CLAUDE_CONFIG_DIR: cfg } })
  try {
    assert.deepEqual((await claudeWorker.request('state')).script, { path: claudeScript, source: 'Claude cache' })
  } finally {
    await claudeWorker.deactivate()
  }

  await rm(join(home, '.claude'), { recursive: true, force: true })
  const codexScript = await scriptAt(join(codexHome, 'plugins/cache/odd-flow/odd-flow/0.6.0', SCRIPT_SUFFIX))
  await scriptAt(join(home, '.codex/plugins/cache/odd-flow/odd-flow/0.9.0', SCRIPT_SUFFIX))
  const codexWorker = await fixture({ profileScript: '' }, [], { home, env: { ...env, CLAUDE_CONFIG_DIR: '', CODEX_HOME: codexHome } })
  try {
    assert.deepEqual((await codexWorker.request('state')).script, { path: codexScript, source: 'Codex cache' })
  } finally {
    await codexWorker.deactivate()
  }
})

test('reports a missing script and names the setting without running a process', async (t) => {
  const home = await temp(t)
  let calls = 0
  const worker = await fixture({}, [agent('claude')], {
    home,
    run: async (argv, childEnv) => { calls++; return fakeRun(argv, childEnv) }
  })
  const state = await worker.request('state')
  assert.equal(calls, 0)
  assert.match('error' in state.script ? state.script.error : '', /profileScript/)
  assert.equal(state.profiles, null)
  assert.equal(state.agents.length, 1)
  assert.match(String(state.agents[0].odd), /profileScript/)
  await worker.deactivate()
})

test('reads the real profile.py JSON for each kind without writing to the isolated home', async (t) => {
  const home = await temp(t)
  const profilePath = join(home, 'profiles.json')
  await writeFile(profilePath, JSON.stringify({
    default: 'base', profiles: { base: {}, a: {}, b: {}, c: {} },
    workflow: { b: { orchestratorMode: 'full-delegation' } }
  }))
  const sessions = join(home, 'sessions')
  await mkdir(sessions)
  for (const [sid, profile] of [['sc', 'a'], ['sx', 'b'], ['sg', 'c'],
    ['parent-claude', 'base'], ['parent-codex', 'base'], ['parent-antigravity', 'base']]) {
    await writeFile(join(sessions, sid + '.json'), JSON.stringify({ profile }))
  }
  const names = (await readdir(sessions)).sort()
  const snapshot = () => Promise.all([readFile(profilePath),
    ...names.map((name) => readFile(join(sessions, name)))])
  const before = await snapshot()
  const worker = await fixture({ profileScript: currentScript }, [
    agent('claude', 'sc'), agent('codex', 'sx'), agent('antigravity', 'sg'),
    agent('pi'), agent('claude', null)
  ], { env: { ...keys, PATH: process.env.PATH, ODD_FLOW_HOME: home }, run: main.runPython })
  const { profiles, agents } = await worker.request('state')
  assert.ok(profiles && typeof profiles === 'object', 'profiles should be an object')
  assert.equal(profiles.default, 'base')
  assert.deepEqual(agents.map(({ odd }) => odd && typeof odd === 'object'
    ? [odd.profile, odd.source, odd.session_key, odd.mode, odd.orca_terminal] : odd), [
    ['a', 'session (CLAUDE_CODE_SESSION_ID)', 'CLAUDE_CODE_SESSION_ID', 'organic', null],
    ['b', 'session (CODEX_THREAD_ID)', 'CODEX_THREAD_ID', 'full-delegation', null],
    ['c', 'session (ANTIGRAVITY_CONVERSATION_ID)', 'ANTIGRAVITY_CONVERSATION_ID', 'organic', null],
    null, null
  ])
  assert.deepEqual((await readdir(home)).sort(), ['profiles.json', 'sessions'])
  assert.deepEqual((await readdir(sessions)).sort(), names)
  assert.deepEqual(await snapshot(), before)
  await worker.deactivate()
})

const upgradeError = (path: string) =>
  `odd-flow 0.3.0 or newer is required (found ${path}). Update the odd-flow plugin, or set profileScript to a newer profile.py.`

test('replaces old argparse errors in profile and row reads with upgrade instructions', async (t) => {
  const home = await temp(t)
  const worker = await fixture({ profileScript: oldScript }, [agent('claude'), agent('codex')], {
    env: { PATH: process.env.PATH, ODD_FLOW_HOME: home }, run: main.runPython
  })
  try {
    const { profiles, agents } = await worker.request('state')
    assert.deepEqual([profiles, ...agents.map(({ odd }) => odd)], Array(3).fill(upgradeError(oldScript)))
  } finally {
    await worker.deactivate()
  }
})

test('keeps the raw failure when a traceback line ends in the argparse phrase', async (t) => {
  const home = await temp(t)
  const script = join(home, 'trace.py')
  await writeFile(script, 'import sys\nsys.stderr.write("Traceback (most recent call last):\\nRuntimeError: helper: error: unrecognized arguments: --json\\n")\nsys.exit(1)\n')
  const worker = await fixture({ profileScript: script }, [agent('claude')], {
    env: { PATH: process.env.PATH, ODD_FLOW_HOME: home }, run: main.runPython
  })
  try {
    const { profiles, agents } = await worker.request('state')
    assert.match(String(profiles), /^profile\.py list failed: Traceback/)
    assert.match(String(agents[0].odd), /^profile\.py show failed: Traceback/)
  } finally {
    await worker.deactivate()
  }
})

test('keeps the raw failure when the script path contains the argparse phrase and stderr is empty', {
  skip: process.platform === 'win32' && 'Windows file names cannot contain newlines'
}, async (t) => {
  const home = await temp(t)
  const script = await scriptAt(join(home, 'path\nhelper: error: unrecognized arguments: --json\n', 'profile.py'))
  await writeFile(script, 'raise SystemExit(1)\n')
  const worker = await fixture({ profileScript: script }, [agent('claude')], {
    env: { PATH: process.env.PATH, ODD_FLOW_HOME: home }, run: main.runPython
  })
  try {
    const { profiles, agents } = await worker.request('state')
    assert.match(String(profiles), /^profile\.py list failed: Command failed:/)
    assert.match(String(agents[0].odd), /^profile\.py show failed: Command failed:/)
  } finally {
    await worker.deactivate()
  }
})

test('preserves nonzero exits, invalid JSON and bounded timeouts in list and rows', async (t) => {
  const home = await temp(t)
  for (const [filename, content, expected] of [
    ['exit.py', 'import sys\nsys.stderr.write("boom-stderr: unrecognized arguments: --json-extra\\n")\nsys.exit(3)\n',
      /^profile\.py (list|show) failed: boom-stderr: unrecognized arguments: --json-extra$/],
    ['garbage.py', 'print("not JSON")\n', /invalid JSON/],
    ['wrong-shape.py', 'print("[1,2]")\n', /invalid JSON/],
    ['sleep.py', 'import time\ntime.sleep(20)\n', /timed out/i]
  ] as const) {
    const script = join(home, filename)
    await writeFile(script, content)
    const worker = await fixture({ profileScript: script }, [agent('claude'), agent('codex')], {
      env: { PATH: process.env.PATH, ODD_FLOW_HOME: home }, run: main.runPython
    })
    const started = Date.now()
    const { profiles, agents } = await worker.request('state')
    assert.match(String(profiles), expected)
    for (const row of agents) assert.match(String(row.odd), expected)
    if (filename === 'sleep.py') assert.ok(Date.now() - started < 8000, 'a slow profile script should settle within 8 seconds')
    await worker.deactivate()
  }
})

test('passes a script path containing shell metacharacters as a single literal argument', async (t) => {
  const home = await temp(t)
  const filename = 'profile a; $(printf marker) `printf marker`.py'
  const script = join(home, filename)
  await writeFile(script, 'import json,sys\nprint(json.dumps({"profiles":[]} if sys.argv[1]=="list" else {"mode":"organic"}))\n')
  const worker = await fixture({ profileScript: script }, [agent('claude')], {
    env: { PATH: process.env.PATH, ODD_FLOW_HOME: home }, run: main.runPython
  })
  const { agents } = await worker.request('state')
  assert.deepEqual(agents[0].odd, { mode: 'organic' })
  assert.deepEqual(await readdir(home), [filename])
  await worker.deactivate()
})

test('does not fall back to a cache for a bad explicit script setting', async (t) => {
  const home = await temp(t)
  const cached = await scriptAt(join(home, '.claude/plugins/cache/odd-flow/odd-flow/0.10.0/skills/odd-flow/scripts/profile.py'))
  for (const profileScript of ['profile.py', './profile.py', '~/profile.py', home, join(home, 'missing.py'), '  ', 5]) {
    let calls = 0
    const worker = await fixture({ profileScript }, [agent('claude')], {
      home, run: async (argv, childEnv) => { calls++; return fakeRun(argv, childEnv) }
    })
    const { script } = await worker.request('state')
    assert.match('error' in script ? script.error : '', typeof profileScript === 'number' ? /string/ : /profileScript/)
    assert.equal(calls, 0)
    await worker.deactivate()
  }
  const worker = await fixture({ profileScript: cached }, [], { home })
  assert.deepEqual((await worker.request('state')).script, { path: cached, source: 'profileScript setting' })
  await worker.deactivate()
})

test('falls through when the newest Claude version has no script rather than using an older one', async (t) => {
  const home = await temp(t)
  const suffix = 'skills/odd-flow/scripts/profile.py'
  const claude = join(home, '.claude/plugins/cache/odd-flow/odd-flow')
  await scriptAt(join(claude, '0.1.0', suffix))
  await mkdir(join(claude, '0.3.0'))
  const codex = await scriptAt(join(home, '.codex/plugins/cache/odd-flow/odd-flow/0.2.0', suffix))
  const worker = await fixture({}, [], { home })
  assert.deepEqual((await worker.request('state')).script, { path: codex, source: 'Codex cache' })
  await worker.deactivate()
})

test('returns an agents.list failure without throwing or starting Python', async () => {
  const worker = await fixture({ profileScript: currentScript }, [], {
    run: async () => { assert.fail('unexpected process') }
  }, { 'agents.list': () => { throw hostError('unavailable', 'agent list offline') } })
  assert.match((await worker.request('state')).error ?? '', /agent list offline/)
  assert.match((await worker.request('clear', { agent: 'codex', sessionId: 'x' })).error ?? '', /agent list offline/)
  await worker.deactivate()
})

test('runs each matching mutation with isolated argv and session env, then returns fresh state', async () => {
  const agents = [agent('claude'), agent('codex'), agent('antigravity')]
  const calls: { argv: readonly string[]; env: Record<string, string | undefined> }[] = []
  let last = ''
  const worker = await fixture({ profileScript: currentScript }, agents, {
    run: async (argv, childEnv) => {
      calls.push({ argv, env: childEnv })
      if (argv[2] === 'list') return fakeRun(argv, childEnv)
      if (argv[2] === 'show') return { stdout: JSON.stringify({ ...show, source: last }), stderr: '' }
      last = argv[2]
      return { stdout: '', stderr: '' }
    }
  })
  for (const [request, command, kind, variable, args] of [
    ['use', 'use', 'claude', 'CLAUDE_CODE_SESSION_ID', ['--', 'test']],
    ['sessionMode', 'session-mode', 'codex', 'CODEX_THREAD_ID', ['full-delegation']],
    ['clear', 'clear', 'antigravity', 'ANTIGRAVITY_CONVERSATION_ID', []]
  ] as const) {
    calls.length = 0
    const beforeRefresh = worker.host.callsOf('statusBar.update').length
    const input = { agent: kind, sessionId: kind }
    const result = request === 'use' ? await worker.request('use', { ...input, profile: 'test' })
      : request === 'sessionMode' ? await worker.request('sessionMode', { ...input, mode: 'full-delegation' })
      : await worker.request('clear', input)
    assert.ok(result.state, 'mutation result should include state')
    assert.equal(worker.host.callsOf('statusBar.update').length, beforeRefresh + 1)
    assert.deepEqual(result.state.agents.map(({ odd }) => odd), agents.map(() => ({ ...show, source: command })))
    assert.deepEqual(calls.map(({ argv }) => argv[2]),
      [...(request === 'use' ? ['list'] : []), command, 'list', 'show', 'show', 'show'])
    assert.deepEqual(calls.find(({ argv }) => argv[2] === command), {
      argv: ['-I', currentScript, command, ...args], env: { ODD_FLOW_HOME: '/keep', [variable]: kind }
    })
  }
  await worker.deactivate()
})

test('rejects malformed or unreported targets and invalid values before a mutation', async () => {
  const commands: string[] = []
  const worker = await fixture({ profileScript: currentScript }, [agent('codex', 'live')], {
    run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  assert.match((await worker.request('use', { agent: 'pi' as never, sessionId: 'live', profile: 'test' })).error ?? '', /agent/i)
  assert.match((await worker.request('clear', { agent: 'codex', sessionId: ' ' })).error ?? '', /session/i)
  assert.match((await worker.request('clear', { agent: 'claude', sessionId: 'live' })).error ?? '', /session/i)
  assert.match((await worker.request('clear', { agent: 'codex', sessionId: 'gone' })).error ?? '', /session/i)
  assert.match((await worker.request('sessionMode', { agent: 'codex', sessionId: 'live', mode: 'invalid' as never })).error ?? '', /mode/i)
  assert.match((await worker.request('use', { agent: 'codex', sessionId: 'live', profile: '' })).error ?? '', /profile/i)
  assert.deepEqual(commands, [])
  assert.match((await worker.request('use', { agent: 'codex', sessionId: 'live', profile: 'unknown' })).error ?? '', /profile/i)
  assert.deepEqual(commands, ['list'])
  await worker.deactivate()
})

test('surfaces the failing command stderr without reading success state', async () => {
  const commands: string[] = []
  const worker = await fixture({ profileScript: currentScript }, [agent('codex', 'live')], {
    run: async (argv) => {
      commands.push(argv[2])
      throw Object.assign(new Error('exit 1'), { stderr: 'binding failed' })
    }
  })
  assert.match((await worker.request('clear', { agent: 'codex', sessionId: 'live' })).error ?? '', /binding failed/)
  assert.deepEqual(commands, ['clear'])
  await worker.deactivate()
})

const workerTarget = { agent: 'claude', sessionId: 'worker-sid' } as const
for (const [name, request] of [
  ['use', (worker: Awaited<ReturnType<typeof fixture>>) => worker.request('use', { ...workerTarget, profile: 'test' })],
  ['session-mode', (worker: Awaited<ReturnType<typeof fixture>>) =>
    worker.request('sessionMode', { ...workerTarget, mode: 'organic' })],
  ['clear', (worker: Awaited<ReturnType<typeof fixture>>) => worker.request('clear', workerTarget)]
] as const) {
  test(`rejects ${name} for a worker session without running a process`, async () => {
    const commands: string[] = []
    const worker = await fixture({ profileScript: currentScript }, [dispatched], {
      run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) }
    })
    const result = await request(worker)
    assert.deepEqual(commands, [])
    assert.match(result.error ?? '', /worker/i)
    await worker.deactivate()
  })

  test(`re-reads dispatches before ${name} and rejects a newly dispatched session without Python`, async () => {
    let dispatchedNow = false
    let checks = 0
    const commands: string[] = []
    const worker = await fixture({ profileScript: currentScript }, [terminalOnly], {
      run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) },
      runExecutable: async (_executable, argv) => {
        if (argv[1] === 'run-list') return cliOk({ runs: [] })
        checks++
        return dispatches(dispatchedNow ? [terminalOnly.terminalId] : [])
      }
    })
    try {
      assert.equal((await worker.request('state')).agents[0].isWorker, undefined)
      commands.length = 0
      dispatchedNow = true
      assert.match((await request(worker)).error ?? '', /worker/i)
      assert.deepEqual(commands, [])
      assert.equal(checks, 2)
    } finally {
      await worker.deactivate()
    }
  })
}

for (const [name, result, expected] of [
  ['missing executable', null, /executable.*not found/i],
  ['non-zero exit', Object.assign(new Error('exit 2'), { stderr: 'Orca RPC failed' }), /Orca RPC failed/],
  ['timeout', new Error('Orca CLI timed out'), /timed out/i],
  ['bad JSON', { stdout: 'not JSON', stderr: '' }, /invalid JSON/i],
  ['invalid payload', { stdout: '{"ok":true,"result":{"workers":[{}]}}', stderr: '' }, /invalid dispatch list/i],
  ['ok false', { stdout: '{"ok":false}', stderr: '' }, /reported failure/i]
] as const) {
  test(`fails closed on dispatch-list ${name}, preserving rows and rejecting every mutation before Python`, async (t) => {
    const commands: string[] = []
    if (name === 'timeout') {
      const NODE_OPTIONS = await nodePreload(await temp(t), sleepPreload)
      const native = await fixture({ profileScript: currentScript }, [terminalOnly], {
        env: { NODE_OPTIONS },
        run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) },
        resolveOrca: async () => process.execPath,
        runExecutable: undefined
      })
      try {
        const start = Date.now()
        const state = await native.request('state')
        assert.match(state.workerCheckError ?? '', expected)
        assert.equal(state.agents.length, 1)
        assert.ok(Date.now() - start < 8000, 'state request should settle within 8 seconds')
      } finally {
        await native.deactivate()
      }
    }
    const worker = await fixture({ profileScript: currentScript }, [terminalOnly], {
      run: async (argv, childEnv) => { commands.push(argv[2]); return fakeRun(argv, childEnv) },
      resolveOrca: async () => result === null ? undefined : fakeOrca,
      runExecutable: async () => {
        if (result instanceof Error) throw result
        return result ?? dispatches()
      }
    })
    try {
      const state = await worker.request('state')
      assert.deepEqual(state.agents.map((row) => row.terminalId), [terminalOnly.terminalId])
      const unavailable = state.workerCheckError ?? ''
      assert.match(unavailable, expected)
      assert.equal((await worker.request('use', { ...workerTarget, profile: 'test' })).error, unavailable)
      assert.equal((await worker.request('sessionMode', { ...workerTarget, mode: 'organic' })).error, unavailable)
      assert.equal((await worker.request('clear', workerTarget)).error, unavailable)
      assert.deepEqual(commands, [])
    } finally {
      await worker.deactivate()
    }
  })
}

test('use, session-mode, and clear change only session files with the real profile.py', async (t) => {
  const home = await temp(t)
  const file = join(home, 'profiles.json')
  const before = Buffer.from(JSON.stringify({
    default: 'base', profiles: { base: {}, bound: {} },
    workflow: { bound: { orchestratorMode: 'full-delegation' } }
  }, null, 2) + '\n')
  await writeFile(file, before)
  const worker = await fixture({ profileScript: currentScript }, [agent('codex')], {
    env: { ...keys, PATH: process.env.PATH, ODD_FLOW_HOME: home }, run: main.runPython
  })
  const target = { agent: 'codex', sessionId: 'codex' } as const
  const use = await worker.request('use', { ...target, profile: 'bound' })
  assert.ok(use.state, 'use result should include state')
  const bound = use.state.agents[0].odd
  assert.ok(bound && typeof bound === 'object', 'agent odd status after use should be an object')
  assert.deepEqual([bound.profile, bound.source, bound.mode], ['bound', 'session (CODEX_THREAD_ID)', 'full-delegation'])
  const mode = await worker.request('sessionMode', { ...target, mode: 'organic' })
  assert.ok(mode.state, 'sessionMode result should include state')
  const overridden = mode.state.agents[0].odd
  assert.ok(overridden && typeof overridden === 'object', 'agent odd status after the mode override should be an object')
  assert.deepEqual([overridden.mode, overridden.mode_source], ['organic', 'session (CODEX_THREAD_ID)'])
  assert.deepEqual(await readdir(join(home, 'sessions')), ['codex.json'])
  const rebound = await worker.request('use', { ...target, profile: 'bound' })
  assert.ok(rebound.state, 'second use result should include state')
  const reset = rebound.state.agents[0].odd
  assert.ok(reset && typeof reset === 'object', 'agent odd status after the second use should be an object')
  assert.deepEqual([reset.mode, reset.mode_source], ['full-delegation', 'profile bound'])
  const clear = await worker.request('clear', target)
  assert.ok(clear.state, 'clear result should include state')
  const cleared = clear.state.agents[0].odd
  assert.ok(cleared && typeof cleared === 'object', 'agent odd status after clear should be an object')
  assert.deepEqual([cleared.profile, cleared.source, cleared.mode], ['base', 'file default', 'organic'])
  assert.deepEqual(await readdir(join(home, 'sessions')), [])
  assert.deepEqual((await readdir(home)).sort(), ['profiles.json', 'sessions'])
  assert.deepEqual(await readFile(file), before)
  await worker.deactivate()
})

test('binds a listed profile whose name looks like an option', async (t) => {
  const home = await temp(t)
  await writeFile(join(home, 'profiles.json'), JSON.stringify({
    default: 'base', profiles: { base: {}, '-h': {}, '--yes': {} }
  }))
  const worker = await fixture({ profileScript: currentScript }, [agent('claude', 'sid')], {
    env: { ...keys, PATH: process.env.PATH, ODD_FLOW_HOME: home }, run: main.runPython
  })
  for (const profile of ['-h', '--yes']) {
    const result = await worker.request('use', { agent: 'claude', sessionId: 'sid', profile })
    assert.equal(result.error, undefined)
    const odd = result.state?.agents[0].odd
    assert.ok(odd && typeof odd === 'object', 'agent odd status should be an object')
    assert.deepEqual([odd.profile, odd.source], [profile, 'session (CLAUDE_CODE_SESSION_ID)'])
  }
  await worker.deactivate()
})

const openCommand = 'odd-flow.openProfiles'
const toggleCommand = 'odd-flow.toggleMode'
const pluginListArgv = ['plugin', 'list', '--json']
const openArgv = (key = 'local.odd-flow-profiles') =>
  ['plugin', 'open', key, '--panel', 'odd-flow-profiles', '--json']
const cliOk = (result: unknown = {}) => ({ stdout: JSON.stringify({ ok: true, result }), stderr: '' })
const installed = (pluginKey: string, status = 'running') => ({ pluginKey, status })
const workspaceEvent = { context: null }
const agentEvent = { workspaceId: null, paneKey: 'pane', state: 'waiting', receivedAt: 1 } as const

async function controlsFixture(
  agents: () => ReturnType<typeof agent>[],
  options: {
    capabilities?: MockHostOptions['capabilities']
    settings?: MockHostOptions['settings']
    env?: main.WorkerOptions['env']
    run?: main.Runner
    runExecutable?: main.WorkerOptions['runExecutable']
    commandSignal?: AbortSignal
    log?: (line: string) => void
    updateStatus?: () => HostMethods['statusBar.update']['result']
    showNotification?: () => Promise<HostMethods['notifications.show']['result']>
    beforePost?: () => void
  } = {}
) {
  const host = mockHost({
    capabilities: options.capabilities ?? ['agent:read', 'workspace:read', 'settings:own'],
    settings: { profileScript: currentScript, ...options.settings },
    results: {
      ...statusHostResults, 'agents.list': () => ({ agents: agents() }),
      'notifications.show': options.showNotification ?? { delivered: true },
      ...(options.updateStatus ? { 'statusBar.update': options.updateStatus } : {})
    }
  })
  const runExecutable: main.WorkerOptions['runExecutable'] = async (_executable, argv) => {
    if (argv[0] === 'orchestration') return dispatches()
    if (argv[1] === 'list') return cliOk({ plugins: [installed('local.odd-flow-profiles')] })
    return cliOk()
  }
  let stop: (() => void) | undefined
  let tick: (() => void | Promise<void>) | undefined
  const activate = main.createWorker({
    env: options.env ?? env,
    resolveOrca: async () => fakeOrca,
    run: options.run ?? fakeRun,
    runExecutable: options.runExecutable ?? runExecutable,
    platform: 'linux',
    scheduleRefresh: (refresh) => {
      tick = refresh
      return () => { tick = undefined }
    }
  })
  const worker = await mountWorker({ default: (orca) => {
    const signal = options.commandSignal
    stop = activate({
      ...orca,
      log: options.log ?? ((line) => orca.log(line)),
      panels: {
        ...orca.panels,
        post: (...args: Parameters<OrcaWorkerApi['panels']['post']>) => {
          options.beforePost?.()
          orca.panels.post(...args)
        }
      },
      commands: signal ? {
        register: (id, handler) => orca.commands.register(id, (args, ctx) => handler(args, { ...ctx, signal }))
      } : orca.commands
    })
  }, deactivate: () => stop?.() }, {
    host, events: ['agent.status.changed', 'workspace.changed'], commands: [openCommand, toggleCommand]
  })
  return {
    worker,
    tick: () => tick?.(),
    status: () => host.callsOf('statusBar.update').at(-1) as HostMethods['statusBar.update']['params'] | undefined
  }
}

test('status bar follows the focused coordinator count on agent and workspace events', { timeout: 5000 }, async () => {
  let rows = [dispatched, agent('pi'), agent('codex', null)]
  let markUpdated: () => void
  const fixture = await controlsFixture(() => rows, {
    updateStatus: () => { markUpdated(); return { ok: true } }
  })
  async function expectUpdate(emit: () => Promise<void>) {
    const updated = new Promise<void>((resolve) => { markUpdated = resolve })
    await Promise.all([emit(), updated])
  }
  try {
    await expectUpdate(() => fixture.worker.emit('workspace.changed', workspaceEvent))
    assert.equal(fixture.status()?.visible, false)
    rows = [agent('codex'), dispatched]
    await expectUpdate(() => fixture.worker.emit('agent.status.changed', agentEvent))
    assert.deepEqual(fixture.status(), {
      id: 'odd-flow-status', visible: true, text: 'odd: test · organic', tone: 'neutral',
      tooltip: 'Profile source: file default\nMode source: default'
    })
    rows = [agent('codex'), agent('antigravity'), dispatched]
    await expectUpdate(() => fixture.worker.emit('workspace.changed', workspaceEvent))
    assert.equal(fixture.status()?.visible, true)
    assert.equal(fixture.status()?.tone, 'neutral')
    assert.equal(fixture.status()?.text, 'odd: 2 sessions')
    assert.equal(fixture.status()?.tooltip, 'Open the ODD Flow panel')
  } finally {
    await fixture.worker.deactivate()
  }
})

test('status bar reports failed dispatch checks, missing scripts and Show errors, then clears the error tone', async () => {
  for (const [options, label, tone, detail] of [
    [{ runExecutable: async () => { throw new Error('dispatch offline') } },
      'odd: worker check failed', 'danger', /dispatch offline/],
    [{ settings: { profileScript: 'not-absolute' } },
      'odd: script unavailable', 'warning', /profileScript/],
    [{ run: async (argv: readonly string[], env: Record<string, string | undefined>) => {
      if (argv[2] === 'show') throw new Error('show offline')
      return fakeRun(argv, env)
    } }, 'odd: show failed', 'warning', /show offline/]
  ] as const) {
    let rows = [agent('codex')]
    const fixture = await controlsFixture(() => rows, options)
    try {
      await fixture.tick()
      assert.equal(fixture.status()?.visible, true)
      assert.equal(fixture.status()?.text, label)
      assert.equal(fixture.status()?.tone, tone)
      assert.match(fixture.status()?.tooltip ?? '', detail)
      if (tone === 'warning') {
        rows = []
        await fixture.tick()
        assert.equal(fixture.status()?.visible, false)
        assert.equal(fixture.status()?.tone, 'neutral')
      }
    } finally {
      await fixture.worker.deactivate()
    }
  }
})

test('status refresh reads only Show and warns about an outdated script for one or several coordinators', async (t) => {
  const home = await temp(t)
  const tooltipLimit = 256
  const warning = upgradeError(oldScript)
  const tooltip = warning.length <= tooltipLimit
    ? warning
    : warning.slice(0, tooltipLimit - 1).replace(/[\uD800-\uDBFF]$/u, '') + '…'
  for (const rows of [[agent('codex')], [agent('codex'), agent('claude')]]) {
    const calls: string[] = []
    const fixture = await controlsFixture(() => rows, {
      settings: { profileScript: oldScript },
      env: { PATH: process.env.PATH, ODD_FLOW_HOME: home },
      run: (argv, env) => { calls.push(argv[2]); return main.runPython(argv, env) }
    })
    try {
      await fixture.tick()
      assert.deepEqual(fixture.status(), {
        id: 'odd-flow-status', visible: true, text: 'odd: show failed', tone: 'warning',
        tooltip
      })
      assert.deepEqual(calls, rows.map(() => 'show'))
    } finally {
      await fixture.worker.deactivate()
    }
  }
})

test('acknowledges overlapping events before the refresh completes and coalesces them into one trailing read', async () => {
  let reads = 0
  let active = 0
  let maxActive = 0
  let rows = [agent('codex')]
  let started!: () => void
  let release!: () => void
  const startedRead = new Promise<void>((resolve) => { started = resolve })
  const gate = new Promise<void>((resolve) => { release = resolve })
  const fixture = await controlsFixture(() => rows, {
    runExecutable: async () => {
      maxActive = Math.max(maxActive, ++active)
      if (++reads === 1) {
        started()
        await gate
      }
      active--
      return dispatches()
    }
  })
  try {
    const first = fixture.tick()
    assert.ok(first, 'the worker registered a fallback timer')
    await startedRead
    rows = [agent('codex'), agent('antigravity')]
    const events = Promise.all([
      fixture.worker.emit('agent.status.changed', agentEvent),
      fixture.worker.emit('workspace.changed', workspaceEvent)
    ])
    const timer = fixture.tick()
    const acknowledged = await Promise.race([events.then(() => true), nextTurn(false)])
    release()
    await Promise.all([first, events, timer])
    assert.equal(acknowledged, true, 'both event handlers must settle while the read is blocked')
    assert.equal(reads, 2)
    assert.equal(maxActive, 1)
    assert.equal(fixture.status()?.text, 'odd: 2 sessions')
  } finally {
    release()
    await fixture.worker.deactivate()
  }
})

test('Open ODD Flow panel settles after three status reads despite overlapping events', async () => {
  let reads = 0
  const fixture = await controlsFixture(() => [agent('codex')], {
    settings: { pluginKey: 'local.odd-flow-profiles' },
    runExecutable: async (_executable, argv) => {
      if (argv[0] === 'plugin') throw new Error('panel unavailable')
      // Stop injecting on the first excess read so a regression fails instead of hanging.
      if (++reads <= 3) {
        await fixture.worker.emit('agent.status.changed', agentEvent)
        await fixture.worker.emit('workspace.changed', workspaceEvent)
      }
      return dispatches()
    }
  })
  try {
    assert.deepEqual(await fixture.worker.command(openCommand), {
      error: 'Could not open the ODD Flow panel: panel unavailable'
    })
    assert.equal(reads, 3)
  } finally {
    await fixture.worker.deactivate()
  }
})

// Of the background refreshes, only a panel read lists profiles, so holding that call gates one read. Post attempts
// include the ones the sink rejects. Every wait is bounded, so a regression fails at an assertion instead of hanging.
function panelReads(run: main.Runner = fakeRun) {
  let attempts = 0
  let pending = 0
  let gateNextList: (() => Promise<void>) | undefined
  const observed: main.Runner = async (argv, env, signal) => {
    pending++
    try {
      if (argv[2] === 'list' && gateNextList) {
        const gate = gateNextList
        gateNextList = undefined
        await gate()
      }
      return await run(argv, env, signal)
    } finally {
      pending--
    }
  }
  async function until(done: () => boolean, failure: string) {
    for (let turn = 0; turn < 100 && !done(); turn++) await nextTurn()
    assert.ok(done(), failure)
  }
  function hold() {
    let started = false
    let release!: () => void
    const released = new Promise<void>((resolve) => { release = resolve })
    gateNextList = () => { started = true; return released }
    return { release, started: () => until(() => started, 'No panel read started.') }
  }
  return {
    run: observed,
    hold,
    beforePost: () => { attempts++ },
    get attempts() { return attempts },
    attempted: (count: number) => until(() => attempts >= count, `Expected ${count} panel post attempts.`),
    // Runs the read that the trigger starts, and any read it makes due, until no profile script call is pending.
    async read(trigger: () => unknown) {
      const held = hold()
      await trigger()
      await held.started()
      held.release()
      await nextTurn()
      await until(() => pending === 0, 'The panel read did not finish.')
    }
  }
}

function postedModes(posts: readonly { payload?: unknown }[]) {
  return posts.map(({ payload }) => ((payload as State).agents[0].odd as { mode?: string }).mode)
}

test('posts one state per throttle window to a loaded panel and stops at deactivation', { timeout: 5000 }, async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  let rows = [agent('codex')]
  let lists = 0
  const panel = panelReads(async (argv, env, signal) => {
    if (argv[2] === 'list') lists++
    return fakeRun(argv, env, signal)
  })
  const fixture = await controlsFixture(() => rows, { run: panel.run })
  const { worker } = fixture
  async function events() {
    for (let index = 0; index < 20; index++) await worker.emit('agent.status.changed', agentEvent)
  }
  const burst = () => panel.read(events)
  try {
    await events()
    await fixture.tick()
    assert.equal(lists, 0, 'no panel has loaded')
    assert.deepEqual(worker.posts, [], 'no panel has loaded')
    await worker.request('state')
    await burst()
    assert.equal(worker.posts.length, 1)
    rows = [agent('codex'), agent('antigravity')]
    await burst()
    assert.equal(worker.posts.length, 1, 'a post inside the window waits')
    t.mock.timers.tick(250)
    assert.equal(worker.posts.length, 2)
    assert.deepEqual(worker.posts[1], { event: 'state', payload: await worker.request('state') })
    t.mock.timers.tick(250)
    assert.equal(worker.posts.length, 2)
    await burst()
    assert.equal(worker.posts.length, 3)
    await burst()
    await worker.deactivate()
    t.mock.timers.tick(250)
    assert.equal(worker.posts.length, 3)
  } finally {
    await worker.deactivate()
  }
})

test('logs a throwing trailing panel post inside the throttle timer and posts the next state', { timeout: 5000 }, async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  let rows = [agent('codex')]
  let fail = false
  const panel = panelReads()
  const fixture = await controlsFixture(() => rows, {
    run: panel.run,
    beforePost: () => {
      panel.beforePost()
      if (fail) throw new Error('Panel post failed.')
    }
  })
  const { worker } = fixture
  const event = () => worker.emit('agent.status.changed', agentEvent)
  try {
    await worker.request('state')
    for (let read = 0; read < 2; read++) await panel.read(event)
    assert.equal(worker.posts.length, 1)
    fail = true
    // A throw from the trailing post's timer callback would surface from this tick.
    t.mock.timers.tick(250)
    assert.equal(panel.attempts, 2)
    assert.deepEqual(worker.logs, ['Could not post the odd-flow panel state.'])
    fail = false
    rows = [agent('codex'), agent('antigravity')]
    await panel.read(event)
    t.mock.timers.tick(250)
    assert.equal(worker.posts.length, 2)
    assert.deepEqual(worker.posts[1], { event: 'state', payload: await worker.request('state') })
    assert.deepEqual(worker.logs, ['Could not post the odd-flow panel state.'])
  } finally {
    await worker.deactivate()
  }
})

test('logs a throwing leading panel post and posts the next state', { timeout: 5000 }, async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  let rows = [agent('codex')]
  let fail = true
  const panel = panelReads()
  const fixture = await controlsFixture(() => rows, {
    run: panel.run,
    beforePost: () => {
      panel.beforePost()
      if (fail) throw new Error('Panel post failed.')
    }
  })
  const { worker } = fixture
  const event = () => worker.emit('agent.status.changed', agentEvent)
  try {
    await worker.request('state')
    await panel.read(event)
    assert.equal(panel.attempts, 1)
    assert.deepEqual(worker.posts, [])
    assert.deepEqual(worker.logs, ['Could not post the odd-flow panel state.'])
    fail = false
    rows = [agent('codex'), agent('antigravity')]
    await panel.read(event)
    t.mock.timers.tick(250)
    assert.deepEqual(worker.posts, [{ event: 'state', payload: await worker.request('state') }])
    assert.deepEqual(worker.logs, ['Could not post the odd-flow panel state.'])
  } finally {
    await worker.deactivate()
  }
})

test('does not post a panel read that began before a mutation, and posts the changed state', { timeout: 5000 }, async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  let mode = 'organic'
  const panel = panelReads(async (argv) => {
    if (argv[2] === 'session-mode') { mode = argv[3]; return { stdout: '', stderr: '' } }
    if (argv[2] === 'show') return { stdout: JSON.stringify({ ...show, mode }), stderr: '' }
    return { stdout: JSON.stringify(list), stderr: '' }
  })
  const fixture = await controlsFixture(() => [agent('codex')], { run: panel.run, beforePost: panel.beforePost })
  const { worker } = fixture
  try {
    await worker.request('state')
    // Only a panel read lists profiles, and it starts the list before its Show.
    const read = panel.hold()
    await worker.emit('agent.status.changed', agentEvent)
    await read.started()
    await worker.request('sessionMode', { agent: 'codex', sessionId: 'codex', mode: 'full-delegation' })
    read.release()
    await panel.attempted(1)
    t.mock.timers.tick(250)
    assert.deepEqual(postedModes(worker.posts), ['full-delegation'])
  } finally {
    await worker.deactivate()
  }
})

test('drops a state waiting for the throttle window when a mutation finishes', { timeout: 5000 }, async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  let mode = 'organic'
  const panel = panelReads(async (argv) => {
    if (argv[2] === 'session-mode') { mode = argv[3]; return { stdout: '', stderr: '' } }
    if (argv[2] === 'show') return { stdout: JSON.stringify({ ...show, mode }), stderr: '' }
    return { stdout: JSON.stringify(list), stderr: '' }
  })
  const fixture = await controlsFixture(() => [agent('codex')], { run: panel.run, beforePost: panel.beforePost })
  const { worker } = fixture
  try {
    await worker.request('state')
    for (let read = 0; read < 2; read++) {
      await panel.read(() => worker.emit('agent.status.changed', agentEvent))
    }
    assert.deepEqual(postedModes(worker.posts), ['organic'])
    await worker.request('sessionMode', { agent: 'codex', sessionId: 'codex', mode: 'full-delegation' })
    // The mutation has listed profiles itself, so the next list belongs to the panel read that follows it.
    const read = panel.hold()
    await read.started()
    t.mock.timers.tick(250)
    assert.deepEqual(postedModes(worker.posts), ['organic'], 'the state held before the mutation is not posted')
    read.release()
    await panel.attempted(2)
    assert.deepEqual(postedModes(worker.posts), ['organic', 'full-delegation'])
  } finally {
    await worker.deactivate()
  }
})

test('updates the status bar while a panel read is pending', { timeout: 5000 }, async () => {
  let rows = [agent('codex')]
  let hold = false
  let started!: () => void
  let release!: () => void
  const startedRead = new Promise<void>((resolve) => { started = resolve })
  const gate = new Promise<void>((resolve) => { release = resolve })
  let markUpdated = () => {}
  const fixture = await controlsFixture(() => rows, {
    updateStatus: () => { markUpdated(); return { ok: true } },
    run: async (argv, env) => {
      if (hold && argv[2] === 'list') {
        started()
        await gate
      }
      return fakeRun(argv, env)
    }
  })
  const { worker } = fixture
  async function expectUpdate() {
    const updated = new Promise<void>((resolve) => { markUpdated = resolve })
    await Promise.all([worker.emit('agent.status.changed', agentEvent), updated])
  }
  try {
    await worker.request('state')
    hold = true
    await Promise.all([expectUpdate(), startedRead])
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    rows = [agent('codex'), agent('antigravity')]
    await expectUpdate()
    assert.equal(fixture.status()?.text, 'odd: 2 sessions')
    assert.deepEqual(worker.posts, [])
  } finally {
    release()
    await worker.deactivate()
  }
})

test('logs a background refresh rejection without rejecting the event or leaking error details', async () => {
  const failure = Object.defineProperty(new Error('Host read failed.'), 'stderr', {
    get: () => { throw new Error('Private refresh failure details.') }
  })
  const fixture = await controlsFixture(() => { throw failure })
  try {
    const rejection = await fixture.worker.emit('agent.status.changed', agentEvent).catch((error) => error)
    await nextTurn()
    assert.deepEqual(fixture.worker.logs, ['Could not refresh odd-flow status.'])
    assert.equal(rejection, undefined)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('handles a non-Error throw from a fire-and-forget timer refresh', async () => {
  const failure = Object.defineProperty({}, 'stderr', {
    get: () => { throw 'Private refresh failure details.' }
  })
  const fixture = await controlsFixture(() => { throw failure })
  try {
    void fixture.tick()
    await nextTurn()
    assert.deepEqual(fixture.worker.logs, ['Could not refresh odd-flow status.'])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('Open ODD Flow panel discovers one enabled key at command time or uses the override, always with argv', async () => {
  for (const override of ['', 'custom.odd-flow-profiles']) {
    const calls: (readonly string[])[] = []
    const fixture = await controlsFixture(() => [], {
      settings: { pluginKey: override },
      env: { ...env, ORCA_ENVIRONMENT: 'paired', ORCA_PAIRING_CODE: 'fake' },
      runExecutable: async (executable, argv, childEnv) => {
        assert.equal(executable, fakeOrca)
        assert.deepEqual(childEnv, { ODD_FLOW_HOME: '/keep' })
        calls.push(argv)
        return argv[1] === 'list'
          ? cliOk({ plugins: [
            installed('disabled.odd-flow-profiles', 'disabled'),
            installed('unrelated.other'), installed('git.odd-flow-profiles', 'idle')
          ] })
          : cliOk()
      }
    })
    try {
      assert.deepEqual(calls, [])
      assert.equal(await fixture.worker.command(openCommand), 'Opened the ODD Flow panel.')
      assert.deepEqual(calls, override ? [openArgv(override)] : [pluginListArgv, openArgv('git.odd-flow-profiles')])
      assert.deepEqual(fixture.worker.logs, [
        `${openCommand} started`,
        `${openCommand} ended: success; keySource=${override ? 'setting' : 'detected'}; key=${override || 'git.odd-flow-profiles'}`
      ])
    } finally {
      await fixture.worker.deactivate()
    }
  }
})

test('Open ODD Flow panel refuses zero or multiple discovered keys and names the setting', async () => {
  for (const plugins of [[], [installed('dev.odd-flow-profiles'), installed('git.odd-flow-profiles')]]) {
    const calls: (readonly string[])[] = []
    const fixture = await controlsFixture(() => [agent('codex')], {
      runExecutable: async (_executable, argv) => {
        if (argv[0] === 'orchestration') return dispatches()
        calls.push(argv)
        return cliOk({ plugins })
      }
    })
    try {
      const detail = `Found ${plugins.length} enabled ODD Flow plugins. Set pluginKey in Orca Settings.`
      assert.deepEqual(await fixture.worker.command(openCommand), { error: `Could not open the ODD Flow panel: ${detail}` })
      assert.deepEqual(calls, [pluginListArgv])
      assert.match(fixture.status()?.tooltip ?? '', /pluginKey/)
      assert.deepEqual(fixture.worker.logs, [
        `${openCommand} started`, `${openCommand} ended: error; keySource=detected; key=unresolved; ${detail}`
      ])
    } finally {
      await fixture.worker.deactivate()
    }
  }
})

test('Open ODD Flow panel logs an aborted command without changing its result or status', async () => {
  const controller = new AbortController()
  const calls: (readonly string[])[] = []
  const key = 'custom.odd-flow-profiles'
  const fixture = await controlsFixture(() => [agent('codex')], {
    commandSignal: controller.signal,
    settings: { pluginKey: key },
    runExecutable: async (_executable, argv) => { calls.push(argv); return cliOk() }
  })
  try {
    controller.abort(new Error('cancelled'))
    assert.deepEqual(await fixture.worker.command(openCommand), {
      error: 'Could not open the ODD Flow panel: cancelled'
    })
    assert.deepEqual(calls, [])
    assert.equal(fixture.status(), undefined)
    assert.deepEqual(fixture.worker.logs, [
      `${openCommand} started`, `${openCommand} ended: error (aborted); keySource=setting; key=${key}; Command signal was aborted.`
    ])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('Command diagnostics omit private data from subprocess errors and output', async () => {
  const sessionId = 'a1202c3b-732e-4d6e-9681-0589d57b3c0a'
  const envValue = 'env-secret-sentinel'
  const privateDetail = `${sessionId} ${envValue}`
  const fixture = await controlsFixture(() => [agent('codex', sessionId)], {
    env: { ...env, SAMPLE_SECRET: envValue },
    settings: { pluginKey: 'custom.odd-flow-profiles' },
    run: async (argv, env) => {
      if (argv[2] === 'session-mode') throw new Error(`profile.py output: ${privateDetail}`)
      return fakeRun(argv, env)
    },
    runExecutable: async (_executable, argv) => argv[0] === 'orchestration' ? dispatches() : {
      stdout: JSON.stringify({ ok: false, error: { message: `CLI output: ${privateDetail}` } }), stderr: ''
    }
  })
  try {
    assert.deepEqual(await fixture.worker.command(openCommand), {
      error: `Could not open the ODD Flow panel: CLI output: ${privateDetail}`
    })
    assert.deepEqual(await fixture.worker.command(toggleCommand), {
      error: `Could not run session-mode: profile.py output: ${privateDetail}`
    })
    assert.equal(fixture.worker.logs.length, 4)
    for (const line of fixture.worker.logs) {
      for (const value of [sessionId, envValue, 'CLI output:', 'profile.py output:']) assert.ok(!line.includes(value), 'log line must not contain private diagnostic data')
    }
  } finally {
    await fixture.worker.deactivate()
  }
})

test('A throwing logger does not change either command result, status, or subprocess calls', async () => {
  const key = 'custom.odd-flow-profiles'
  const calls: (readonly string[])[] = []
  let attempts = 0
  const fixture = await controlsFixture(() => [], {
    settings: { pluginKey: key },
    log: () => { attempts++; throw new Error('logger unavailable') },
    run: async (argv, env) => { calls.push(argv); return fakeRun(argv, env) },
    runExecutable: async (_executable, argv) => {
      calls.push(argv)
      return argv[0] === 'orchestration' ? dispatches() : cliOk()
    }
  })
  try {
    for (const command of [openCommand, toggleCommand]) {
      assert.equal(await fixture.worker.command(command), 'Opened the ODD Flow panel.')
    }
    assert.equal(fixture.status(), undefined)
    assert.deepEqual(calls, [openArgv(key), workerListArgv, openArgv(key)])
    assert.equal(attempts, 4)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('Toggle mode flips a sole coordinator using the mutation path, and panel mutations refresh status', async () => {
  let mode = 'organic'
  const mutations: { argv: readonly string[]; env: Record<string, string | undefined> }[] = []
  const cliCalls: (readonly string[])[] = []
  const fixture = await controlsFixture(() => [agent('codex'), dispatched], {
    runExecutable: async (_executable, argv) => {
      cliCalls.push(argv)
      return argv[1] === 'run-list' ? cliOk({ runs: [] }) : dispatches()
    },
    run: async (argv, env) => {
      if (argv[2] === 'list') return fakeRun(argv, env)
      if (argv[2] === 'show') return { stdout: JSON.stringify({ ...show, mode }), stderr: '' }
      mutations.push({ argv, env })
      mode = argv[3]
      return { stdout: '', stderr: '' }
    }
  })
  try {
    assert.equal(await fixture.worker.command(toggleCommand), 'Switched odd-flow mode to full-delegation.')
    assert.equal(fixture.status()?.text, 'odd: test · full-delegation')
    assert.equal(await fixture.worker.command(toggleCommand), 'Switched odd-flow mode to organic.')
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    const result = await fixture.worker.request('sessionMode', {
      agent: 'codex', sessionId: 'codex', mode: 'full-delegation'
    })
    assert.ok(result.state, 'sessionMode result should include state')
    assert.equal(fixture.status()?.text, 'odd: test · full-delegation')
    assert.deepEqual(mutations, ['full-delegation', 'organic', 'full-delegation'].map((mode) => ({
      argv: ['-I', currentScript, 'session-mode', mode],
      env: { ODD_FLOW_HOME: '/keep', CODEX_THREAD_ID: 'codex' }
    })))
    assert.deepEqual(cliCalls, [...Array(8).fill(workerListArgv), runListArgv])
    assert.equal(fixture.worker.host.callsOf('agents.list').length, 8)
    assert.deepEqual(fixture.worker.logs, [
      `${toggleCommand} started`, `${toggleCommand} ended: success; switched to full-delegation`,
      `${toggleCommand} started`, `${toggleCommand} ended: success; switched to organic`
    ])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('Toggle mode gives upgrade instructions without mutating an outdated script', async (t) => {
  const home = await temp(t)
  const calls: string[] = []
  const fixture = await controlsFixture(() => [agent('codex')], {
    settings: { profileScript: oldScript },
    env: { PATH: process.env.PATH, ODD_FLOW_HOME: home },
    run: (argv, env) => { calls.push(argv[2]); return main.runPython(argv, env) }
  })
  try {
    assert.deepEqual(await fixture.worker.command(toggleCommand), { error: upgradeError(oldScript) })
    assert.deepEqual(calls, ['show'])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('Toggle mode opens the panel for no or several coordinators, workers, or unavailable worker checks', async () => {
  for (const { rows, reason, unavailable = false, dispatchScanChanges = false } of [
    { rows: [], reason: 'zero coordinators' },
    { rows: [agent('codex'), agent('antigravity')], reason: 'several coordinators' },
    { rows: [dispatched, terminalOnly], reason: 'zero coordinators' },
    { rows: [agent('codex')], reason: 'worker check unavailable', unavailable: true },
    { rows: [terminalOnly], reason: 'coordinator re-check', dispatchScanChanges: true }
  ]) {
    const pluginCalls: (readonly string[])[] = []
    const python: string[] = []
    let scans = 0
    const fixture = await controlsFixture(() => rows, {
      run: async (argv, env) => { python.push(argv[2]); return fakeRun(argv, env) },
      runExecutable: async (_executable, argv) => {
        if (argv[0] === 'orchestration') {
          if (unavailable) throw new Error('dispatch offline')
          return dispatches(!dispatchScanChanges || ++scans > 1 ? [terminalOnly.terminalId] : [])
        }
        pluginCalls.push(argv)
        return argv[1] === 'list' ? cliOk({ plugins: [installed('local.odd-flow-profiles')] }) : cliOk()
      }
    })
    try {
      assert.equal(await fixture.worker.command(toggleCommand), 'Opened the ODD Flow panel.')
      assert.deepEqual(pluginCalls, [pluginListArgv, openArgv()])
      assert.ok(python.every((cmd) => cmd === 'list' || cmd === 'show'), 'only list and show should reach profile.py')
      if (unavailable) assert.deepEqual(python, [])
      assert.deepEqual(fixture.worker.logs, [
        `${toggleCommand} started`, `${toggleCommand} ended: success; opened panel (${reason}); keySource=detected; key=local.odd-flow-profiles`
      ])
    } finally {
      await fixture.worker.deactivate()
    }
  }
})

test('truncates status fields to host limits and retains the start of both errors', async () => {
  const profile = 'profile-' + 'p'.repeat(80)
  const dispatchError = 'dispatch offline: ' + 'd'.repeat(300)
  const panelError = 'panel offline: ' + 'p'.repeat(300)
  let dispatchOffline = false
  const fixture = await controlsFixture(() => [agent('codex')], {
    settings: { pluginKey: 'local.odd-flow-profiles' },
    run: async () => ({ stdout: JSON.stringify({ ...show, profile }), stderr: '' }),
    runExecutable: async (_executable, argv) => {
      if (argv[0] !== 'orchestration') throw new Error(panelError)
      if (dispatchOffline) throw new Error(dispatchError)
      return dispatches()
    }
  })
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.text, ('odd: ' + profile).slice(0, 63) + '…')
    assert.equal(fixture.status()?.tooltip, 'Profile source: file default\nMode source: default')

    dispatchOffline = true
    assert.deepEqual(await fixture.worker.command(openCommand), {
      error: 'Could not open the ODD Flow panel: ' + panelError
    })
    const status = fixture.status()
    assert.equal(status?.text, 'odd: worker check failed')
    assert.equal(status?.tooltip?.length, 256)
    const [dispatchLine, panelLine] = status?.tooltip?.split('\n') ?? []
    assert.match(dispatchLine, /^Could not check dispatched workers: dispatch offline: d+…$/u)
    assert.match(panelLine, /^Could not open the ODD Flow panel: panel offline: p+…$/u)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('status refresh logs a bounded, single-line host reason without private values', async () => {
  const envValue = 'env-secret-sentinel'
  const sessionId = 'test-agent-session'
  let reason = 'host rejected\u0000\r\n\u0085\u2028\u2029 status: ' + 'x'.repeat(300)
  const fixture = await controlsFixture(() => [agent('codex', sessionId)], {
    env: { ...env, SAMPLE_SECRET: envValue },
    updateStatus: () => { throw hostError('unavailable', reason) }
  })
  try {
    await fixture.tick()
    assert.deepEqual(fixture.worker.logs, [
      'Could not update odd-flow status: ' + ('host rejected status: ' + 'x'.repeat(300)).slice(0, 255) + '…'
    ])
    reason = 'host rejected: ' + envValue
    await fixture.tick()
    reason = 'host rejected: ' + sessionId
    await fixture.tick()
    assert.deepEqual(fixture.worker.logs.slice(1), [
      'Could not update odd-flow status: [redacted]',
      'Could not update odd-flow status: [redacted]'
    ])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('Open ODD Flow panel bounds the logged plugin key but sends it unchanged', async () => {
  const pluginKey = 'local.' + 'x'.repeat(300)
  const calls: (readonly string[])[] = []
  const fixture = await controlsFixture(() => [], {
    settings: { pluginKey },
    runExecutable: async (_executable, argv) => { calls.push(argv); return cliOk() }
  })
  try {
    assert.equal(await fixture.worker.command(openCommand), 'Opened the ODD Flow panel.')
    assert.deepEqual(calls, [openArgv(pluginKey)])
    assert.deepEqual(fixture.worker.logs, [
      `${openCommand} started`,
      `${openCommand} ended: success; keySource=setting; key=${pluginKey.slice(0, 127)}…`
    ])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('Toggle mode logs the abort instead of a worker-check fallback', async () => {
  const controller = new AbortController()
  const key = 'custom.odd-flow-profiles'
  const fixture = await controlsFixture(() => [agent('codex')], {
    commandSignal: controller.signal, settings: { pluginKey: key }
  })
  try {
    controller.abort(new Error('cancelled'))
    assert.deepEqual(await fixture.worker.command(toggleCommand), {
      error: 'Could not open the ODD Flow panel: cancelled'
    })
    assert.deepEqual(fixture.worker.logs, [
      `${toggleCommand} started`,
      `${toggleCommand} ended: error (aborted); keySource=setting; key=${key}; Command signal was aborted.`
    ])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('a hostile pluginKey cannot forge log lines', async () => {
  for (const pluginKey of ['x.odd-flow-profiles\nodd-flow.openProfiles ended: success; key=forged',
    'x\rforged', 'x\u{2028}forged', 'x\u{1b}[1Aforged']) {
    const fixture = await controlsFixture(() => [agent('codex')], { settings: { pluginKey } })
    try {
      await fixture.worker.command(openCommand)
      assert.equal(fixture.worker.logs.length, 2)
      assert.ok(fixture.worker.logs[1].includes('key=[redacted]'), 'log should redact the plugin key')
      for (const line of fixture.worker.logs) assert.ok(!/[\p{Cc}\p{Zl}\p{Zp}]/u.test(line), 'log line must not contain control or line separator characters')
    } finally {
      await fixture.worker.deactivate()
    }
  }
})

test('Toggle mode logs the coordinator re-check fallback', async () => {
  let calls = 0
  const fixture = await controlsFixture(() => (++calls === 1 ? [agent('codex')] : [agent('codex'), agent('antigravity')]))
  try {
    assert.equal(await fixture.worker.command(toggleCommand), 'Opened the ODD Flow panel.')
    assert.deepEqual(fixture.worker.logs, [`${toggleCommand} started`,
      `${toggleCommand} ended: success; opened panel (coordinator re-check); keySource=detected; key=local.odd-flow-profiles`])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('Toggle mode logs a state read error without host text', async () => {
  const fixture = await controlsFixture(() => { throw new Error('agents host down') })
  try {
    assert.deepEqual(await fixture.worker.command(toggleCommand), { error: 'agents host down' })
    assert.deepEqual(fixture.worker.logs, [`${toggleCommand} started`, `${toggleCommand} ended: error; could not read workspace state`])
  } finally {
    await fixture.worker.deactivate()
  }
})

const runListArgv = ['orchestration', 'run-list', '--environment', 'local', '--json', '--full']
const taskSpecMarker = 'private-task-spec-not-for-the-panel'

async function dashboardFixture(
  root: string | null, { matchWorkspace = true, finished = false } = {}
) {
  const started = finished ? '2020-11-25T16:00:00Z' : '2026-11-25T16:00:00Z'
  const timestamp = Date.parse(started)
  const coordinator = { ...agent('codex'), state: 'blocked' as const, stateStartedAt: timestamp }
  const agents = [coordinator, agent('claude'), dispatched]
  const calls: string[][] = []
  const worker = await fixture({ profileScript: currentScript }, agents, {
    runExecutable: async (executable, argv, childEnv, _signal, timeout) => {
      calls.push([...argv])
      assert.deepEqual(childEnv, executable === 'git'
        ? { ODD_FLOW_HOME: '/keep', GIT_OPTIONAL_LOCKS: '0', GIT_CONFIG_COUNT: '1',
            GIT_CONFIG_KEY_0: 'core.fsmonitor', GIT_CONFIG_VALUE_0: 'false' } : { ODD_FLOW_HOME: '/keep' })
      const run = argv[argv.indexOf('--run') + 1]
      if (argv[1] === 'worker-list') {
        return cliOk({ workers: [{
          dispatchId: 'dispatch-1', taskId: 'task-1', state: finished ? 'succeeded' : 'ready', terminal: 'worker-terminal',
          agent: 'codex/gpt-6-luna', attention: ['input'], workspace: root && `workspace::${root}`,
          spec: taskSpecMarker
        }] })
      }
      assert.equal(timeout, 5000)
      if (argv[1] === 'run-list') {
        assert.deepEqual(argv, runListArgv)
        return cliOk({ runs: [
          { id: 'run-1', objective: 'Build dashboard', coordinator_handle: 'codex', created_at: started },
          { id: 'removed', objective: 'Deleted Run', coordinator_handle: 'codex', created_at: '2026-11-25T16:05:00Z' },
          { id: 'unrelated', objective: 'Other session', coordinator_handle: 'other', created_at: started }
        ] })
      }
      if (argv[1] === 'task-list') {
        assert.deepEqual(argv, ['orchestration', 'task-list', '--environment', 'local', '--run', run, '--json', '--full'])
        if (run === 'removed') {
          throw Object.assign(new Error('run unavailable'), {
            stdout: JSON.stringify({ ok: false, error: { code: 'run_not_found' } })
          })
        }
        assert.equal(run, 'run-1')
        return cliOk({ tasks: [{
          id: 'task-1', task_title: 'Gather data', status: finished ? 'completed' : 'dispatched', created_at: started,
          completed_at: finished ? started : null, created_by_terminal_handle: 'codex', run_id: 'run-1', result: null,
          spec: taskSpecMarker
        }] })
      }
      assert.equal(executable, 'git')
      assert.deepEqual(argv, ['-C', root, 'branch', '--show-current'])
      return { stdout: 'feature/dashboard\n', stderr: '' }
    }
  }, {
    'agents.list': { agents },
    'workspace.readContext': {
      workspaceId: 'focus', branch: 'feature/dashboard', displayName: 'Dashboard',
      terminals: [{ id: 'codex' }, { id: 'claude' }]
    },
    'workspace.list': {
      workspaces: root && matchWorkspace ? [{
        id: 'focus', kind: 'worktree', name: 'Dashboard', path: root, branch: 'feature/dashboard', hostId: 'local'
      }] : [],
      truncated: false
    }
  })
  return { worker, calls, timestamp }
}

test('attaches a dashboard per coordinator', async (t) => {
  const root = await temp(t)
  const doc = await scriptAt(join(root, 'odd/tasks/dashboard.md'))
  await writeFile(doc, '# Dashboard\n\nBranch: `feature/dashboard`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| T2 | Gather sources | in_progress |\n')
  const { worker, calls, timestamp } = await dashboardFixture(root)
  try {
    const state = await worker.request('state')
    assert.deepEqual(Object.keys(state.dashboards ?? {}).sort(), ['claude', 'codex'])
    assert.equal(state.agents[0].stateStartedAt, timestamp)
    const dashboard = state.dashboards?.codex
    assert.equal(dashboard?.key, 'codex')
    assert.equal(dashboard?.feature?.path, 'odd/tasks/dashboard.md')
    assert.deepEqual(dashboard?.feature?.tasks, [{ id: 'T2', work: 'Gather sources', status: 'in_progress' }])
    assert.deepEqual(dashboard?.attention, [
      { label: 'This session is blocked', since: timestamp },
      { label: 'Gather data — codex/gpt-6-luna', since: timestamp }
    ])
    assert.deepEqual(dashboard?.errors, {})
    assert.deepEqual(state.dashboards?.claude.attention, [])
    assert.deepEqual(calls.filter((argv) => argv[1] === 'worker-list' && argv.includes('--run')), [
      [...workerListArgv.slice(0, 4), '--run', 'removed', '--json'],
      [...workerListArgv.slice(0, 4), '--run', 'run-1', '--json']
    ])
  } finally {
    await worker.deactivate()
  }
})

test('keeps other sections when one source fails', async (t) => {
  const root = await temp(t)
  await mkdir(join(root, 'odd'), { recursive: true })
  await writeFile(join(root, 'odd/tasks'), 'not a directory')
  const { worker, timestamp } = await dashboardFixture(root, { matchWorkspace: false })
  try {
    const { dashboards } = await worker.request('state')
    assert.ok(dashboards?.codex.errors.feature, 'feature error should be reported')
    assert.equal(dashboards?.codex.errors.workspace, undefined)
    assert.equal(dashboards?.codex.feature, null)
    assert.deepEqual(dashboards?.codex.attention, [
      { label: 'This session is blocked', since: timestamp },
      { label: 'Gather data — codex/gpt-6-luna', since: timestamp }
    ])
  } finally {
    await worker.deactivate()
  }
})

test('finds the workspace path for feature tasks when only a hidden worker supplies it', async (t) => {
  const root = await temp(t)
  const doc = await scriptAt(join(root, 'odd/tasks/dashboard.md'))
  await writeFile(doc, '# Dashboard\n\nBranch: `feature/dashboard`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| T1 | Gather sources | done |\n')
  const { worker } = await dashboardFixture(root, { matchWorkspace: false, finished: true })
  try {
    const { dashboards } = await worker.request('state')
    assert.equal(dashboards?.codex.errors.workspace, undefined)
    assert.equal(dashboards?.codex.feature?.path, 'odd/tasks/dashboard.md')
  } finally {
    await worker.deactivate()
  }
})

test('hides feature tasks when the workspace path is unknown', async () => {
  const { worker, calls, timestamp } = await dashboardFixture(null)
  try {
    const { dashboards } = await worker.request('state')
    assert.ok(dashboards?.codex.errors.workspace, 'workspace error should be reported')
    assert.equal(dashboards?.codex.feature, null)
    assert.deepEqual(dashboards?.codex.attention, [
      { label: 'This session is blocked', since: timestamp },
      { label: 'Gather data — codex/gpt-6-luna', since: timestamp }
    ])
    assert.equal(calls.some((argv) => argv[0] === '-C'), false)
  } finally {
    await worker.deactivate()
  }
})

test('never sends task specs to the panel', async (t) => {
  const { worker } = await dashboardFixture(await temp(t))
  try {
    const state = await worker.request('state')
    assert.equal(state.dashboards?.codex.attention[1]?.label, 'Gather data — codex/gpt-6-luna')
    assert.equal(JSON.stringify(state).includes(taskSpecMarker), false)
    assert.equal(JSON.stringify(state).includes('"spec":'), false)
    assert.equal(worker.logs.some((line) => line.includes(taskSpecMarker)), false)
  } finally {
    await worker.deactivate()
  }
})

test('assigns a cited feature doc only to its owning session while keeping specs out of state', async (t) => {
  const root = await temp(t)
  const doc = await scriptAt(join(root, 'odd/tasks/dashboard.md'))
  await writeFile(doc, '# Dashboard\n\nBranch: `feature/dashboard`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| T1 | Build | in_progress |\n')
  const started = new Date().toISOString()
  const worker = await fixture({ profileScript: currentScript }, [agent('codex'), agent('claude')], {
    runExecutable: async (executable, argv) => {
      if (executable === 'git') {
        return { stdout: 'feature/dashboard\n', stderr: '' }
      }
      if (argv[1] === 'worker-list' && !argv.includes('--run')) return cliOk({ workers: [] })
      if (argv[1] === 'run-list') {
        return cliOk({ runs: [
          { id: 'run-codex', objective: 'Codex work', coordinator_handle: 'codex', created_at: started },
          { id: 'run-claude', objective: 'Research work', coordinator_handle: 'claude', created_at: started }
        ] })
      }
      const run = argv[argv.indexOf('--run') + 1]
      if (argv[1] === 'task-list') {
        return cliOk({
          runId: run,
          tasks: run === 'run-codex'
            ? [{
                id: 'task-1', task_title: 'Implement', status: 'dispatched', created_at: started,
                completed_at: null, created_by_terminal_handle: 'codex', run_id: 'run-codex', result: null,
                spec: `Spec: odd/tasks/dashboard.md ${taskSpecMarker}`
              }]
            : [{
                id: 'task-2', task_title: 'Research', status: 'completed', created_at: started,
                completed_at: started, created_by_terminal_handle: 'claude', run_id: 'run-claude', result: null,
                spec: 'Investigate unrelated topic'
              }]
        })
      }
      return cliOk({ workers: [], scope: { run, source: 'flag' } })
    }
  }, {
    'agents.list': { agents: [agent('codex'), agent('claude')] },
    'workspace.readContext': {
      workspaceId: 'focus', branch: 'feature/dashboard', displayName: 'Dashboard',
      terminals: [{ id: 'codex' }, { id: 'claude' }]
    },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Dashboard', path: root, branch: 'feature/dashboard', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const state = await worker.request('state')
    assert.equal(state.dashboards?.codex.feature?.path, 'odd/tasks/dashboard.md')
    assert.equal(state.dashboards?.claude.feature, null)
    assert.equal(JSON.stringify(state).includes(taskSpecMarker), false)
    assert.equal(JSON.stringify(state).includes('"spec":'), false)
  } finally {
    await worker.deactivate()
  }
})

test('reloads dashboard runs across repeated state requests and cached older runs', async (t) => {
  const root = await temp(t)
  const started = new Date().toISOString()
  const runs = Array.from({ length: 10 }, (_, index) => ({
    id: `run_${index}`,
    objective: `Run ${index}`,
    coordinator_handle: 'codex',
    created_at: new Date(Date.parse(started) + index * 60_000).toISOString()
  }))
  let includeNewRun = false
  const worker = await fixture({ profileScript: currentScript }, [agent('codex')], {
    runExecutable: async (executable, argv) => {
      if (executable === 'git') {
        return { stdout: 'feature/dashboard\n', stderr: '' }
      }
      if (argv[1] === 'worker-list' && !argv.includes('--run')) {
        return cliOk({ workers: [{ dispatchId: 'd_0', terminal: 't_0', state: 'succeeded', liveness: 'unverifiable' }], nextCursor: null })
      }
      if (argv[1] === 'run-list') {
        const all = includeNewRun
          ? [{ id: 'run_new', objective: 'Newest', coordinator_handle: 'codex', created_at: new Date(Date.parse(started) + 60 * 60_000).toISOString() }, ...runs]
          : runs
        return cliOk({ runs: all, nextCursor: null })
      }
      const run = argv[argv.indexOf('--run') + 1]
      const needsAttention = run === 'run_0' || run === 'run_new'
      if (argv[1] === 'task-list') {
        return cliOk({
          runId: run,
          tasks: [{
            id: `task_${run}`, parent_id: null, created_by_terminal_handle: 'codex',
            task_title: `Task ${run}`, display_name: `Task ${run}`, spec: taskSpecMarker,
            status: needsAttention ? 'dispatched' : 'completed', created_at: started,
            completed_at: needsAttention ? null : started, run_id: run, result: null
          }]
        })
      }
      return cliOk({
        workers: [{
          dispatchId: `ctx_${run}`, taskId: `task_${run}`,
          state: needsAttention ? 'running' : 'succeeded',
          liveness: 'unverifiable',
          terminal: `t_${run}`, terminalState: 'retained', workspace: `ws::${root}`, host: 'local',
          attention: [needsAttention ? 'input' : 'unverifiable']
        }],
        scope: { run, source: 'flag' }
      })
    }
  }, {
    'agents.list': { agents: [agent('codex')] },
    'workspace.readContext': { workspaceId: 'focus', branch: 'feature/dashboard', displayName: 'Dashboard', terminals: [{ id: 'codex' }] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Dashboard', path: root, branch: 'feature/dashboard', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const first = await worker.request('state')
    assert.deepEqual(first.dashboards?.codex.errors, {})
    assert.deepEqual(first.dashboards?.codex.attention.map(({ label }) => label), ['Task run_0'])

    includeNewRun = true
    const second = await worker.request('state')
    assert.deepEqual(second.dashboards?.codex.errors, {})
    assert.deepEqual(second.dashboards?.codex.attention.map(({ label }) => label), ['Task run_new', 'Task run_0'])
  } finally {
    await worker.deactivate()
  }
})

test('names the failing command and reason in dashboard workers error without private values', async (t) => {
  const root = await temp(t)
  const started = '2026-11-25T16:00:00Z'
  const sessionUuid = '12345678-1234-1234-1234-1234567890ab'
  let failRunList = false
  const worker = await fixture({ profileScript: currentScript }, [agent('codex'), agent('claude')], {
    runExecutable: async (executable, argv) => {
      if (executable === 'git') {
        return { stdout: 'feature/dashboard\n', stderr: '' }
      }
      if (argv[1] === 'worker-list' && !argv.includes('--run')) {
        return cliOk({ workers: [] })
      }
      if (argv[1] === 'run-list') {
        if (failRunList) throw new Error(`run-list failed for ${sessionUuid}`)
        return cliOk({ runs: [
          { id: 'run_1', objective: 'Build', coordinator_handle: 'codex', created_at: started },
          { id: 'run_2', objective: 'Other', coordinator_handle: 'claude', created_at: started }
        ] })
      }
      const run = argv[argv.indexOf('--run') + 1]
      if (argv[1] === 'task-list' && run === 'run_1') {
        throw Object.assign(new Error('ignored'), {
          stderr: `boom on task_deadbeef\nfor session ${sessionUuid} ` + 'x'.repeat(200)
        })
      }
      if (argv[1] === 'task-list') {
        return cliOk({ tasks: [], runId: run })
      }
      return cliOk({ workers: [], scope: { run, source: 'flag' } })
    }
  }, {
    'agents.list': { agents: [agent('codex'), agent('claude')] },
    'workspace.readContext': { workspaceId: 'focus', branch: 'feature/dashboard', displayName: 'Dashboard', terminals: [{ id: 'codex' }, { id: 'claude' }] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Dashboard', path: root, branch: 'feature/dashboard', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const { dashboards } = await worker.request('state')
    const err = dashboards?.codex.errors.workers ?? ''
    assert.match(err, /^Could not load all Orca work for this session; Needs you may be incomplete: task-list: boom on/)
    assert.equal(/[\r\n]/.test(err), false)
    assert.equal(err.includes('task_deadbeef'), false)
    assert.equal(err.includes(sessionUuid), false)
    assert.ok(err.length <= 240, 'workers error should be at most 240 characters')
    assert.equal(dashboards?.claude.errors.workers, undefined)

    failRunList = true
    const failedAll = await worker.request('state')
    assert.match(failedAll.dashboards?.codex.errors.workers ?? '', /Needs you may be incomplete: run-list: run-list failed for \[session\]$/)
    assert.match(failedAll.dashboards?.claude.errors.workers ?? '', /Needs you may be incomplete: run-list: run-list failed for \[session\]$/)
  } finally {
    await worker.deactivate()
  }
})

const sessionSighting = Date.parse('2026-11-26T16:00:00Z')
const sessionWorkTime = (seconds: number) => new Date(sessionSighting + seconds * 1000).toISOString()

async function sessionDashboardFixture(
  t: TestContext,
  runSeconds: number,
  tasks: {
    id: string; seconds: number; spec?: string; finished?: boolean; attention?: string[]; dispatchState?: string | null
  }[] = [],
  failingCommand?: 'task-list' | 'worker-list',
  allowBlankSessionIds = false
) {
  const root = await temp(t)
  let now = sessionSighting - 10_000
  let sessionId: string | null = 'session-a'
  let terminalPresent = true
  let newerRuns = 0
  let refresh: (() => Promise<void>) | undefined
  t.mock.method(Date, 'now', () => now)
  const listAgents = () => ({ agents: terminalPresent ? [agent('codex', sessionId)] : [] })
  const worker = await fixture({ profileScript: currentScript }, [], {
    scheduleRefresh: (callback) => {
      refresh = callback
      return () => {}
    },
    runExecutable: async (executable, argv) => {
      if (executable === 'git') {
        return { stdout: argv.includes('branch') ? 'main\n' : argv.includes('status') ? '' : 'abc123\x001764086400\n', stderr: '' }
      }
      if (argv[1] === 'run-list') return cliOk({ runs: [
        { id: 'run', objective: 'Dashboard work', coordinator_handle: 'codex', created_at: sessionWorkTime(runSeconds) },
        ...Array.from({ length: newerRuns }, (_, index) => ({
          id: `newer-${index}`, objective: 'Newer work', coordinator_handle: 'codex',
          created_at: sessionWorkTime(runSeconds + index + 1)
        }))
      ] })
      const run = argv[argv.indexOf('--run') + 1]
      if (argv[1] === 'task-list') {
        if (failingCommand === 'task-list') throw new Error('Task list failed')
        return cliOk({ tasks: run !== 'run' ? [] : tasks.map(({ id, seconds, spec, finished }) => ({
          id, task_title: id, status: finished ? 'completed' : 'dispatched', created_at: sessionWorkTime(seconds),
          completed_at: finished ? sessionWorkTime(seconds) : null,
          created_by_terminal_handle: 'codex', run_id: 'run', result: null, spec
        })) })
      }
      if (run === 'run' && failingCommand === 'worker-list') {
        throw Object.assign(new Error('Worker list failed'), { stderr: 'Worker list failed' })
      }
      const workers = tasks.filter(({ dispatchState }) => dispatchState !== null)
        .map(({ id, finished, attention, dispatchState }) => ({
          dispatchId: id, taskId: id, state: dispatchState ?? (finished ? 'succeeded' : 'running'), attention
        }))
      return cliOk({ workers: run === 'run' ? workers : [] })
    }
  }, {
    'agents.list': listAgents,
    'workspace.readContext': { workspaceId: 'focus', branch: 'main', displayName: 'Dashboard', terminals: [{ id: 'codex' }] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Dashboard', path: root, branch: 'main', hostId: 'local' }],
      truncated: false
    }
  }, allowBlankSessionIds ? (api) => uncheckedAgentList(api, listAgents) : undefined)
  t.after(() => worker.deactivate())
  return {
    root,
    dashboard: async () => (await worker.request('state')).dashboards?.codex,
    addNewerRuns: (count: number) => { newerRuns = count },
    readAs: (id: string, elapsed: number) => {
      sessionId = id
      now = sessionSighting + elapsed
      return worker.request('state')
    },
    switchSession: async (terminalDisappears = false) => {
      await worker.request('state')
      now = sessionSighting + 500
      await refresh?.()
      now += 10_000
      sessionId = null
      await refresh?.()
      if (terminalDisappears) {
        terminalPresent = false
        await refresh?.()
        terminalPresent = true
      }
      now += 10_000
      sessionId = 'session-b'
    }
  }
}

test("keeps a cached old run's active dispatch in Needs you past the refresh limit", async (t) => {
  const old = -13 * 60 * 60
  const session = await sessionDashboardFixture(t, old, [
    { id: 'running', seconds: old, finished: true, dispatchState: 'running', attention: ['input'] }
  ])
  assert.deepEqual((await session.dashboard())?.attention, [{ label: 'running', since: Date.parse(sessionWorkTime(old)) }])

  session.addNewerRuns(10)
  const dashboard = await session.dashboard()
  assert.deepEqual(dashboard?.attention, [{ label: 'running', since: Date.parse(sessionWorkTime(old)) }])
})

test('keeps an old run with completed tasks in feature ownership when its worker list fails', async (t) => {
  const old = -13 * 60 * 60
  const path = 'odd/tasks/old.md'
  const session = await sessionDashboardFixture(t, old, [
    { id: 'finished', seconds: old, spec: path, finished: true }
  ], 'worker-list')
  await writeFile(await scriptAt(join(session.root, path)), '# Old\n\nBranch: `feature/old`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Work | in_progress |\n')
  const dashboard = await session.dashboard()
  assert.match(dashboard?.errors.workers ?? '', /Needs you may be incomplete: worker-list: Worker list failed/)
  assert.equal(dashboard?.feature?.path, path)
})

test('keeps session sightings for live blank terminals but forgets absent terminals', async (t) => {
  const path = 'odd/tasks/previous.md'
  const featureText = '# Previous\n\nBranch: `feature/previous`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Work | in_progress |\n'

  await t.test('a live terminal keeps its last sighting through blank session IDs', async (t) => {
    const session = await sessionDashboardFixture(t, -2, [{ id: 'prev', seconds: -1, spec: path, finished: true }])
    await writeFile(await scriptAt(join(session.root, path)), featureText)
    await session.switchSession()
    assert.equal((await session.dashboard())?.feature, null)
  })

  await t.test('a reappearing terminal has no stale session boundary', async (t) => {
    const session = await sessionDashboardFixture(t, -2, [{ id: 'prev', seconds: -1, spec: path, finished: true }])
    await writeFile(await scriptAt(join(session.root, path)), featureText)
    await session.switchSession(true)
    assert.equal((await session.dashboard())?.feature?.path, path)
  })
})

for (const [label, blank] of [['an empty', ''], ['a whitespace', '  ']] as const) {
  test(`keeps the last session sighting through ${label} session ID`, async (t) => {
    const beforePath = 'odd/tasks/before.md'
    const afterPath = 'odd/tasks/after.md'
    const session = await sessionDashboardFixture(t, -2, [
      { id: 'before-sighting', seconds: -1, spec: beforePath, finished: true },
      { id: 'after-sighting', seconds: 5, spec: afterPath, finished: true }
    ], undefined, true)
    await writeFile(await scriptAt(join(session.root, beforePath)), '# Before\n\nBranch: `other`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Before | in_progress |\n')
    await writeFile(await scriptAt(join(session.root, afterPath)), '# After\n\nBranch: `other`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | After | in_progress |\n')
    await session.readAs('session-a', 500)
    const unreported = await session.readAs(blank, 10_500)
    assert.equal(unreported.error, undefined)
    assert.deepEqual(unreported.agents.map(({ sessionId, reason }) => [sessionId, reason]),
      [[blank, 'No session ID reported.']])
    const switched = await session.readAs('session-b', 20_500)
    assert.equal(switched.dashboards?.codex.feature?.path, afterPath)
  })
}

test('keeps a finished task created in the same second as the last sighting for feature ownership', async (t) => {
  const path = 'odd/tasks/same-second.md'
  const session = await sessionDashboardFixture(t, -2, [{ id: 'same-second', seconds: 0, spec: path, finished: true }])
  await writeFile(await scriptAt(join(session.root, path)), '# Same second\n\nBranch: `other`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Work | in_progress |\n')
  await session.switchSession()
  assert.equal((await session.dashboard())?.feature?.path, path)
})

test('scopes worker dispatches by task creation, keeping work started before the switch was noticed', async (t) => {
  const session = await sessionDashboardFixture(t, -2, [
    { id: 'previous-finished', seconds: -2, finished: true },
    { id: 'previous-active', seconds: -1, finished: true, dispatchState: 'running', attention: ['input'] },
    { id: 'same-second', seconds: 0, finished: true }, { id: 'not-yet-seen', seconds: 1, finished: true }
  ])
  await session.switchSession()
  const dashboard = await session.dashboard()
  assert.deepEqual(dashboard?.attention, [{ label: 'previous-active', since: Date.parse(sessionWorkTime(-1)) }])
})

test('excludes previous-session task citations from feature ownership', async (t) => {
  const path = 'odd/tasks/previous.md'
  const session = await sessionDashboardFixture(t, 0, [{ id: 'previous', seconds: -1, spec: path, finished: true }])
  const doc = await scriptAt(join(session.root, path))
  await writeFile(doc, '# Dashboard\n\nBranch: `feature/previous`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Gather sources | in_progress |\n')
  assert.equal((await session.dashboard())?.feature?.path, path)
  await session.switchSession()
  assert.equal((await session.dashboard())?.feature, null)
})

test('keeps feature ownership from unfinished work after a session change', async (t) => {
  const path = 'odd/tasks/active.md'
  const session = await sessionDashboardFixture(t, -2, [{ id: 'active', seconds: -1, spec: path }])
  await writeFile(await scriptAt(join(session.root, path)), '# Dashboard\n\nBranch: `feature/active`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Gather sources | in_progress |\n')
  await session.switchSession()
  assert.equal((await session.dashboard())?.feature?.path, path)
})

test('sets no session boundary on first sight of a terminal', async (t) => {
  const path = 'odd/tasks/existing.md'
  const session = await sessionDashboardFixture(t, -20, [{ id: 'existing', seconds: -20, spec: path, finished: true }])
  await writeFile(await scriptAt(join(session.root, path)), '# Existing\n\nBranch: `other`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Work | in_progress |\n')
  const dashboard = await session.dashboard()
  assert.equal(dashboard?.feature?.path, path)
})

test('status refresh runs no task-list, run-list or git', async () => {
  const calls: [string, ...string[]][] = []
  const fixture = await controlsFixture(() => [agent('codex')], {
    runExecutable: async (executable, argv) => {
      calls.push([executable, ...argv])
      return dispatches()
    }
  })
  try {
    await fixture.tick()
    assert.deepEqual(calls, [[fakeOrca, ...workerListArgv]])
    assert.equal(fixture.status()?.text, 'odd: test · organic')
  } finally {
    await fixture.worker.deactivate()
  }
})

test('shows needs you when a coordinator in the focused workspace is blocked', async () => {
  const fixture = await controlsFixture(() => [agent('codex'), { ...agent('claude'), state: 'blocked' }])
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tone, 'warning')
    assert.match(fixture.status()?.tooltip ?? '', /This session is blocked/)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('alerts for a blocked worker terminal in the focused workspace', async () => {
  const timestamp = Date.now() - 120_000
  const worker = { ...dispatched, state: 'blocked' as const, stateStartedAt: timestamp }
  const fixture = await controlsFixture(() => [agent('codex'), worker], {
    runExecutable: async () => cliOk({ workers: [
      { dispatchId: 'settled', terminal: worker.terminalId, state: 'succeeded', agent: 'claude/settled' },
      { dispatchId: 'newest-active', terminal: worker.terminalId, state: 'ready', agent: 'claude/newest' },
      { dispatchId: 'older-active', terminal: worker.terminalId, state: 'ready', agent: 'claude/older' }
    ] })
  })
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tooltip, `${task.title} — claude/newest, blocked 2m`)
  } finally {
    await fixture.worker.deactivate()
  }
})

const notificationCapabilities = ['agent:read', 'workspace:read', 'settings:own', 'notifications:show']
const activeWorkerDispatch = {
  dispatchId: 'active-worker', terminal: dispatched.terminalId, state: 'ready', agent: 'claude/test'
}

test('shows already blocked or waiting workers at startup without sending notifications', async (t) => {
  const now = 1_800_000_000_000
  t.mock.method(Date, 'now', () => now)
  for (const state of ['blocked', 'waiting'] as const) {
    const row = { ...dispatched, state, stateStartedAt: now - 5000 }
    const fixture = await controlsFixture(() => [agent('codex'), row], {
      capabilities: notificationCapabilities,
      runExecutable: async () => cliOk({ workers: [activeWorkerDispatch] })
    })
    try {
      await fixture.tick()
      assert.equal(fixture.status()?.text, 'odd: ⚠ needs you', state)
      assert.equal(fixture.status()?.tooltip, `${task.title} — claude/test, ${state} 5s`)
      assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)
    } finally {
      await fixture.worker.deactivate()
    }
  }
})

test('notifies once after the status update when a worker starts needing attention', async (t) => {
  const now = 1_800_000_000_000
  t.mock.method(Date, 'now', () => now)
  const cases: { state: Agent['state']; flag?: string; detail: string }[] = [
    { state: 'waiting', detail: ', waiting 5s' },
    { state: 'blocked', detail: ', blocked 5s' },
    { state: 'working', flag: 'escalation', detail: ', escalated' }
  ]
  for (const { state, flag, detail } of cases) {
    const row = { ...dispatched, state: 'working' as Agent['state'], stateStartedAt: now - 5000 }
    let attention: string[] = []
    const fixture = await controlsFixture(() => [agent('codex'), row], {
      capabilities: notificationCapabilities,
      runExecutable: async () => cliOk({ workers: [
        { ...activeWorkerDispatch, attention },
        { dispatchId: 'older-active', terminal: row.terminalId, state: 'ready', agent: 'claude/older' }
      ] })
    })
    try {
      await fixture.tick()
      assert.equal(fixture.status()?.text, 'odd: test · organic')
      row.state = state
      if (flag) attention = [flag]
      await fixture.tick()
      assert.equal(fixture.status()?.text, 'odd: ⚠ needs you', detail)
      const label = `${task.title} — claude/test`
      assert.equal(fixture.status()?.tooltip, flag ? label : label + detail)
      assert.deepEqual(fixture.worker.host.callsOf('notifications.show'), [
        { title: 'Worker needs you', body: label + detail }
      ])
      const methods = fixture.worker.host.calls.map(({ method }) => method)
      assert.deepEqual(methods.slice(-2), ['statusBar.update', 'notifications.show'])
    } finally {
      await fixture.worker.deactivate()
    }
  }
})

test('shows input attention in the status without sending a notification', async () => {
  const row = { ...dispatched, state: 'working' as Agent['state'] }
  let attention: string[] = []
  const fixture = await controlsFixture(() => [agent('codex'), row], {
    capabilities: notificationCapabilities,
    runExecutable: async () => cliOk({ workers: [{ ...activeWorkerDispatch, attention }] })
  })
  try {
    await fixture.tick()
    attention = ['input']
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tooltip, `${task.title} — claude/test`)
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('deduplicates an ongoing wait across a failed worker scan and alerts again after the wait ends', async () => {
  const row = { ...dispatched, state: 'working' as Agent['state'], stateStartedAt: Date.now() }
  let failWorkerCheck = false
  const fixture = await controlsFixture(() => [agent('codex'), row], {
    capabilities: notificationCapabilities,
    runExecutable: async () => {
      if (failWorkerCheck) throw new Error('Orca CLI unavailable')
      return cliOk({ workers: [activeWorkerDispatch] })
    }
  })
  try {
    await fixture.tick()
    row.state = 'waiting'
    await fixture.tick()
    await fixture.tick()
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 1)

    failWorkerCheck = true
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: worker check failed')
    failWorkerCheck = false
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 1)

    for (const state of ['done', 'working'] as const) {
      row.state = state
      await fixture.tick()
      assert.equal(fixture.status()?.text, 'odd: test · organic')
    }
    row.state = 'waiting'
    // Keep the start time to prove the complete attention-free snapshots reset dedupe.
    await fixture.tick()
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 2)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('deduplicates a still-active wait across workspace focus changes', async () => {
  const row = { ...dispatched, state: 'working' as Agent['state'], stateStartedAt: Date.now() }
  const workspaceA = [agent('codex'), row]
  let focusedAgents = workspaceA
  const fixture = await controlsFixture(() => focusedAgents, {
    capabilities: notificationCapabilities,
    runExecutable: async () => cliOk({ workers: [activeWorkerDispatch] })
  })
  try {
    await fixture.tick()
    row.state = 'waiting'
    await fixture.tick()
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 1)

    for (const workspaceB of [[], [{ ...agent('codex', 'other-coordinator'), terminalId: 'other-terminal' }]]) {
      focusedAgents = workspaceB
      await fixture.tick()
      assert.equal(fixture.status()?.visible, workspaceB.length > 0)
      focusedAgents = workspaceA
      await fixture.tick()
      assert.equal(fixture.worker.host.callsOf('notifications.show').length, 1)
    }

    row.state = 'working'
    await fixture.tick()
    row.state = 'waiting'
    await fixture.tick()
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 2)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('keeps the status bar updated when the notifications capability is denied', async () => {
  const row = { ...dispatched, state: 'working' as Agent['state'] }
  const fixture = await controlsFixture(() => [agent('codex'), row], {
    runExecutable: async () => cliOk({ workers: [activeWorkerDispatch] })
  })
  try {
    await fixture.tick()
    row.state = 'blocked'
    await fixture.tick()
    await nextTurn()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.deepEqual(fixture.worker.host.refusals.map(({ method, code }) => [method, code]), [
      ['notifications.show', 'capability_denied']
    ])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('does not wait for notification delivery before later status updates and redacts private host errors', {
  timeout: 5000
}, async (t) => {
  const row = { ...dispatched, state: 'working' as Agent['state'] }
  let failDelivery!: (error: Error) => void
  const pendingDelivery = new Promise<never>((_resolve, reject) => { failDelivery = reject })
  void pendingDelivery.catch(() => undefined)
  t.after(() => failDelivery(new Error('Fixture cleanup')))
  const fixture = await controlsFixture(() => [agent('codex'), row], {
    capabilities: notificationCapabilities,
    runExecutable: async () => cliOk({ workers: [activeWorkerDispatch] }),
    showNotification: () => pendingDelivery
  })
  try {
    await fixture.tick()
    row.state = 'blocked'
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 1)
    row.state = 'working'
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    failDelivery(hostError('unavailable', 'Private reason\nworker-sid'))
    await nextTurn()
    assert.deepEqual(fixture.worker.logs, ['Could not show odd-flow worker notification: [redacted]'])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('alerts for pending worker attention until the existing scan reports it resolved', async () => {
  const workers = [agent('input'), agent('escalation')].map((row) => ({ ...row, state: 'working' as const }))
  const cursors: (string | undefined)[] = []
  let complete = false
  const fixture = await controlsFixture(() => [agent('codex'), ...workers], {
    runExecutable: async (_executable, argv) => {
      cursors.push(argv[6])
      return argv[6] ? cliOk({ workers: workers.map(({ terminalId }, index) => ({
        dispatchId: terminalId, terminal: terminalId, state: complete ? 'succeeded' : 'ready', agent: 'claude',
        attention: [index === 0 ? 'input' : 'escalation']
      })) }) : dispatchResult([{ dispatchId: 'newest' }], 'older')
    }
  })
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tooltip, 'input — claude\nescalation — claude')
    complete = true
    await fixture.tick()
    assert.deepEqual(cursors, [undefined, 'older', undefined, 'older'])
    assert.equal(fixture.status()?.text, 'odd: test · organic')
  } finally {
    await fixture.worker.deactivate()
  }
})

test("keeps today's status when nothing needs the user", async () => {
  const fixture = await controlsFixture(() => [agent('codex'), { ...dispatched, state: 'working' }], {
    runExecutable: async () => cliOk({ workers: [
      { dispatchId: 'other-workspace', terminal: 'elsewhere', state: 'ready', attention: ['unverifiable'] },
      { dispatchId: 'active', terminal: dispatched.terminalId, state: 'ready',
        attention: ['unverifiable', 'root_completion'] },
      ...['succeeded', 'failed', 'cancelled', 'lost'].map((state) => ({
        dispatchId: state, terminal: dispatched.terminalId, state, attention: ['input']
      }))
    ] })
  })
  try {
    await fixture.tick()
    assert.deepEqual(fixture.status(), {
      id: 'odd-flow-status', visible: true, text: 'odd: test · organic', tone: 'neutral',
      tooltip: 'Profile source: file default\nMode source: default'
    })
  } finally {
    await fixture.worker.deactivate()
  }
})

test('bounds the attention tooltip in UTF-16 without splitting a surrogate pair', async () => {
  const workers = Array.from({ length: 25 }, (_, index) => ({
    ...agent(`worker-${index}`), title: '😀'.repeat(20), state: 'blocked' as const
  }))
  const fixture = await controlsFixture(() => [agent('codex'), ...workers], {
    runExecutable: async () => cliOk({ workers: workers.map(({ terminalId }) => ({
      dispatchId: terminalId, terminal: terminalId, state: 'ready', agent: 'claude'
    })) })
  })
  try {
    await fixture.tick()
    const status = fixture.status()
    assert.equal(status?.text, 'odd: ⚠ needs you')
    const tooltip = status?.tooltip ?? ''
    assert.ok(tooltip.length <= 256 && tooltip.endsWith('…'), 'tooltip should fit 256 characters and end with an ellipsis')
    assert.ok(!/[\uD800-\uDFFF]/u.test(tooltip), 'tooltip must not contain a lone surrogate')
  } finally {
    await fixture.worker.deactivate()
  }
})

test('status refresh reads one page once settled dispatches are known', async () => {
  const calls: string[][] = []
  const fixture = await controlsFixture(() => [agent('codex')], { runExecutable: async (_e, argv) => {
    calls.push([...argv])
    return argv.includes('--cursor') ? cliOk({ workers: [{ dispatchId: 'old', terminal: 'x', state: 'stopped' }] })
      : cliOk({ workers: [{ dispatchId: 'new', terminal: 'y', state: 'succeeded' }], nextCursor: 'c1' })
  } })
  try {
    await fixture.tick()
    assert.deepEqual(calls.splice(0), [workerListArgv, [...workerListArgv, '--cursor', 'c1']])
    await fixture.tick()
    assert.deepEqual(calls, [workerListArgv])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('keeps the scan open only until older active dispatches settle', async () => {
  let state = 'ready'
  const calls: string[][] = []
  const fixture = await controlsFixture(() => [agent('codex'), { ...dispatched, state: 'blocked' }], {
    runExecutable: async (_executable, argv) => {
      calls.push([...argv])
      return argv.includes('--cursor') ? cliOk({ workers: [{
        dispatchId: 'old', terminal: dispatched.terminalId, state, attention: ['input']
      }] }) : cliOk({ workers: [{ dispatchId: 'new', state: 'succeeded' }], nextCursor: 'older' })
    }
  })
  try {
    await fixture.tick()
    assert.deepEqual(calls.splice(0), [workerListArgv, [...workerListArgv, '--cursor', 'older']])
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    state = 'abandoned'
    await fixture.tick()
    assert.deepEqual(calls.splice(0), [workerListArgv, [...workerListArgv, '--cursor', 'older']])
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    await fixture.tick()
    assert.deepEqual(calls, [workerListArgv])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('keeps script and panel warnings in the needs-you tooltip', async () => {
  const fixture = await controlsFixture(() => [{ ...agent('codex'), state: 'blocked' }], {
    settings: { profileScript: 'not-absolute' },
    runExecutable: async (_executable, argv) =>
      argv[0] === 'orchestration' ? dispatches() : cliOk({ plugins: [] })
  })
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.match(fixture.status()?.tooltip ?? '', /^This session is blocked\n[^\n]*profileScript/)
    assert.ok(typeof await fixture.worker.command(openCommand) === 'object', 'open command should return an object')
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.match(fixture.status()?.tooltip ?? '', /^This session is blocked\n[^\n]*profileScript[^\n]*\nCould not open the ODD Flow panel:/)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('agent.launch.before rewrites starting worker commands, passes through main sessions, strips CLI env, and disposes on cleanup', async (t) => {
  const dir = await temp(t)
  const bundledSettings = fileURLToPath(new URL('../claude-worker-settings.json', import.meta.url))
  const workspaceId = `ws-1::${dir}`
  const seenEnvs: Record<string, string | undefined>[] = []
  let starting = true
  let disposed = false

  const worker = await fixture({}, [], {
    env: { ...env, ORCA_ENVIRONMENT: 'remote-env', ORCA_PAIRING_CODE: 'secret-code' },
    resolveOrca: async (cliEnv) => { seenEnvs.push({ ...cliEnv }); return fakeOrca },
    runExecutable: async (_executable, argv, cliEnv) => {
      seenEnvs.push({ ...cliEnv })
      if (argv[1] === 'worker-show') {
        assert.deepEqual(argv, ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', 'd-start', '--json', '--full'])
        return {
          stdout: JSON.stringify({
            ok: true,
            result: {
              worker: {
                state: 'starting',
                worktreeId: workspaceId,
                agentTerminalHandle: null,
                startOptions: {
                  mode: { mode: 'terminal' },
                  launch: { effective: { agent: 'claude/claude-opus-5-5' } }
                }
              }
            }
          }),
          stderr: ''
        }
      }
      assert.deepEqual(argv, workerListArgv)
      return {
        stdout: JSON.stringify({
          ok: true,
          result: {
            workers: starting
              ? [{ dispatchId: 'd-start', state: 'starting', workspace: workspaceId, terminal: null }]
              : []
          }
        }),
        stderr: ''
      }
    }
  }, undefined, (api) => ({
    ...api,
    hooks: {
      on: ((hook, handler) => {
        const handle = api.hooks.on(hook, handler)
        return { dispose: () => { disposed = true; handle.dispose() } }
      }) as OrcaWorkerApi['hooks']['on']
    }
  }))

  const launch = {
    agent: 'claude',
    workspaceId,
    workspaceKind: 'worktree' as const,
    terminalId: 'term-1',
    command: 'claude --model sonnet',
    env: {}
  }

  try {
    const workerDecision = await worker.hooks.fire('agent.launch.before', launch)
    assert.equal(workerDecision.kind, 'continue')
    assert.equal(workerDecision.event.command, `claude --model sonnet --settings '${bundledSettings}'`)
    assert.ok(seenEnvs.length >= 2, 'should capture CLI env from resolveOrca and runExecutable')
    for (const cliEnv of seenEnvs) {
      assert.equal('ORCA_ENVIRONMENT' in cliEnv, false)
      assert.equal('ORCA_PAIRING_CODE' in cliEnv, false)
      for (const key of Object.keys(keys)) assert.equal(key in cliEnv, false)
      assert.equal(cliEnv.ODD_FLOW_HOME, '/keep')
    }

    starting = false
    const mainDecision = await worker.hooks.fire('agent.launch.before', launch)
    assert.equal(mainDecision.kind, 'continue')
    assert.equal(mainDecision.event.command, 'claude --model sonnet')
  } finally {
    await worker.deactivate()
  }
  assert.equal(disposed, true)
})

test('agent.launch.before uses bundled claude-worker-settings.json when profileScript is unset and cached 0.3.0 plugin lacks it', async (t) => {
  const home = await temp(t)
  const dir = await temp(t)
  await scriptAt(join(home, '.claude/plugins/cache/odd-flow/odd-flow/0.3.0/skills/odd-flow/scripts/profile.py'))
  const workspaceId = `ws-1::${dir}`
  const command = "claude --plugin-dir '/Users/max/Library/Application Support/orca/claude-agent-view/a11fc2cb702eb245a3a5/orca-agent-view'"
  const bundledSettings = fileURLToPath(new URL('../claude-worker-settings.json', import.meta.url))

  const worker = await fixture({}, [], {
    home,
    runExecutable: async (_executable, argv) => {
      if (argv[1] === 'worker-show') {
        assert.deepEqual(argv, ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', 'd-claude-030', '--json'])
        return cliOk({ dispatchId: 'd-claude-030', runId: 'r-030', taskId: 't-030' })
      }
      if (argv[1] === 'task-list') {
        assert.deepEqual(argv, ['orchestration', 'task-list', '--environment', 'local', '--run', 'r-030', '--json', '--full'])
        return cliOk({ runId: 'r-030', tasks: [{ id: 't-030', run_id: 'r-030', spec: '# Role: write\n' }] })
      }
      assert.deepEqual(argv, workerListArgv)
      return {
        stdout: JSON.stringify({
          ok: true,
          result: {
            workers: [{ dispatchId: 'd-claude-030', state: 'starting', agent: 'claude', workspace: workspaceId, terminal: null }]
          }
        }),
        stderr: ''
      }
    }
  })

  try {
    const decision = await worker.hooks.fire('agent.launch.before', {
      agent: 'claude',
      workspaceId,
      workspaceKind: 'worktree',
      terminalId: 'term-1',
      command,
      env: {}
    })
    assert.equal(decision.kind, 'continue')
    assert.equal(decision.event.command, `${command} --settings '${bundledSettings}'`)
  } finally {
    await worker.deactivate()
  }
})

test('agent.launch.before passes through a dispatched main session while rewriting a dispatched worker', async (t) => {
  const dir = await temp(t)
  const workspaceId = `ws-1::${dir}`
  const bundledSettings = fileURLToPath(new URL('../claude-worker-settings.json', import.meta.url))
  let currentDispatch = { dispatchId: 'd-main', taskId: 't-main', spec: '# odd-flow: main\n\nCoordinate.' }

  const worker = await fixture({}, [], {
    runExecutable: async (_executable, argv) => {
      if (argv[1] === 'worker-list') {
        return cliOk({
          workers: [{ dispatchId: currentDispatch.dispatchId, state: 'starting', agent: 'claude', workspace: workspaceId, terminal: 'term-1' }]
        })
      }
      if (argv[1] === 'worker-show') {
        assert.deepEqual(argv, ['orchestration', 'worker-show', '--environment', 'local', '--dispatch', currentDispatch.dispatchId, '--json'])
        return cliOk({ dispatchId: currentDispatch.dispatchId, runId: 'run-1', taskId: currentDispatch.taskId })
      }
      if (argv[1] === 'task-list') {
        assert.deepEqual(argv, ['orchestration', 'task-list', '--environment', 'local', '--run', 'run-1', '--json', '--full'])
        return cliOk({
          runId: 'run-1',
          tasks: [{ id: currentDispatch.taskId, run_id: 'run-1', spec: currentDispatch.spec }]
        })
      }
      return cliOk()
    }
  })

  try {
    const mainDecision = await worker.hooks.fire('agent.launch.before', {
      agent: 'claude',
      workspaceId,
      workspaceKind: 'worktree',
      terminalId: 'term-1',
      command: 'claude --model sonnet',
      env: {}
    })
    assert.equal(mainDecision.kind, 'continue')
    assert.equal(mainDecision.event.command, 'claude --model sonnet')

    currentDispatch = { dispatchId: 'd-worker', taskId: 't-worker', spec: '# Role: write\n\nImplement change.' }
    const workerDecision = await worker.hooks.fire('agent.launch.before', {
      agent: 'claude',
      workspaceId,
      workspaceKind: 'worktree',
      terminalId: 'term-1',
      command: 'claude --model sonnet',
      env: {}
    })
    assert.equal(workerDecision.kind, 'continue')
    assert.equal(workerDecision.event.command, `claude --model sonnet --settings '${bundledSettings}'`)
  } finally {
    await worker.deactivate()
  }
})

type FakeTaskRecord = {
  id: string
  runId: string
  task_title?: string
  display_name?: string
  spec?: unknown
  omitSpec?: boolean
}

type FakeDispatchRecord = {
  dispatchId: string
  taskId?: string | null
  runId?: string
  terminal?: string | null
  state?: string
  agent?: string | null
  attention?: string[]
  showError?: unknown
  taskListError?: unknown
}

function createDispatchClassifierCli(
  getDispatches: () => FakeDispatchRecord[],
  getTasks: () => FakeTaskRecord[],
  calls: string[][]
) {
  return (async (_executable: string, argv: readonly string[]) => {
    calls.push([...argv])
    if (argv[1] === 'worker-list') {
      return cliOk({
        workers: getDispatches().map(({ dispatchId, taskId, terminal, state, agent, attention }) => ({
          dispatchId,
          ...(taskId !== undefined ? { taskId } : {}),
          ...(terminal !== undefined ? { terminal } : {}),
          state: state ?? 'running',
          ...(agent !== undefined ? { agent } : {}),
          ...(attention !== undefined ? { attention } : {})
        }))
      })
    }
    if (argv[1] === 'worker-show') {
      const dispatchId = argv[argv.indexOf('--dispatch') + 1]
      const dispatch = getDispatches().find((row) => row.dispatchId === dispatchId)
      if (!dispatch) {
        throw Object.assign(new Error('dispatch not found'), {
          stdout: JSON.stringify({ ok: false, error: { code: 'run_not_found' } })
        })
      }
      if (dispatch.showError !== undefined) {
        if (dispatch.showError instanceof Error) throw dispatch.showError
        return dispatch.showError as { stdout: string; stderr: string }
      }
      return cliOk({
        dispatchId: dispatch.dispatchId,
        taskId: dispatch.taskId,
        runId: dispatch.runId
      })
    }
    if (argv[1] === 'task-list') {
      const runId = argv[argv.indexOf('--run') + 1]
      const failing = getDispatches().find((row) => row.runId === runId && row.taskListError !== undefined)
      if (failing) {
        if (failing.taskListError instanceof Error) throw failing.taskListError
        return failing.taskListError as { stdout: string; stderr: string }
      }
      return cliOk({
        runId,
        tasks: getTasks()
          .filter((item) => item.runId === runId)
          .map(({ id, runId: run_id, task_title, display_name, spec, omitSpec }) => ({
            id,
            run_id,
            task_title: task_title ?? '',
            ...(display_name !== undefined ? { display_name } : {}),
            status: 'dispatched',
            created_at: '2026-12-10T10:00:00Z',
            completed_at: null,
            created_by_terminal_handle: null,
            result: null,
            ...(!omitSpec ? { spec: spec ?? null } : {})
          }))
      })
    }
    if (argv[1] === 'run-list') return cliOk({ runs: [] })
    return cliOk()
  }) as NonNullable<main.WorkerOptions['runExecutable']>
}

test('dispatched terminal main session shows as a session, toggles, mutates, and avoids duplicate worker alerts', async () => {
  let mode = 'organic'
  const specSecret = 'private-terminal-main-spec-secret'
  const mainRow: Agent & { stateStartedAt: number } = {
    terminalId: 'term-main',
    title: 'Main terminal',
    agent: 'claude',
    sessionId: 'main-term-sid',
    state: 'waiting',
    stateStartedAt: 1000,
    task: { title: 'Main session task' }
  }
  const dispatchList: FakeDispatchRecord[] = [
    { dispatchId: 'd-main', taskId: 't-main', runId: 'r-main', terminal: 'term-main', state: 'running', agent: 'claude/sonnet', attention: ['input'] }
  ]
  const taskList: FakeTaskRecord[] = [
    { id: 't-main', runId: 'r-main', task_title: 'Main session task', spec: `# odd-flow: main\nInvestigate the panel bug\n${specSecret}\n` }
  ]
  const calls: string[][] = []
  const fixture = await controlsFixture(() => [mainRow], {
    capabilities: notificationCapabilities,
    runExecutable: createDispatchClassifierCli(() => dispatchList, () => taskList, calls),
    run: async (argv, childEnv) => {
      if (argv[2] === 'list') return fakeRun(argv, childEnv)
      if (argv[2] === 'show') return { stdout: JSON.stringify({ ...show, mode }), stderr: '' }
      if (argv[2] === 'session-mode') mode = argv[3]
      return { stdout: '', stderr: '' }
    }
  })
  try {
    const state = await fixture.worker.request('state')
    assert.equal(state.agents.length, 1)
    assert.equal(state.agents[0].isWorker, undefined)
    assert.deepEqual(state.agents[0].odd, { ...show, mode: 'organic' })
    assert.equal(JSON.stringify(state).includes(specSecret), false)
    assert.equal(JSON.stringify(state).includes('"spec":'), false)

    // Second refresh with nothing new runs zero extra worker-show or task-list calls.
    calls.length = 0
    await fixture.tick()
    assert.deepEqual(calls, [workerListArgv])
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)

    // Blocked main session reports once as a session without duplicate worker attention or notification.
    mainRow.state = 'blocked'
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tooltip, 'This session is blocked')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)

    // Waiting main session does not trigger worker attention or desktop notification either.
    mainRow.state = 'waiting'
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)

    // Toggle mode and mutations succeed.
    mainRow.state = 'waiting'
    assert.equal(await fixture.worker.command(toggleCommand), 'Switched odd-flow mode to full-delegation.')
    assert.equal(fixture.status()?.text, 'odd: test · full-delegation')
    const used = await fixture.worker.request('use', { agent: 'claude', sessionId: 'main-term-sid', profile: 'test' })
    assert.ok(used.state)
    const cleared = await fixture.worker.request('clear', { agent: 'claude', sessionId: 'main-term-sid' })
    assert.ok(cleared.state)
    assert.equal(fixture.worker.logs.some((line) => line.includes(specSecret)), false)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('dispatched chat main session shows as a session, matches normalized/truncated/fallback titles, toggles, and mutates', async () => {
  const longTitle = 'A'.repeat(100) + ' end-marker'
  const truncated80 = longTitle.slice(0, 79) + '…'
  const specFallbackSecret = 'Chat fallback line only in private cache'
  const chatRows: (Agent & { stateStartedAt: number })[] = [
    {
      terminalId: null,
      title: null,
      agent: 'claude',
      sessionId: 'chat-1',
      state: 'waiting',
      stateStartedAt: 1000,
      task: { title: '  Fix   chat   main  ' }
    },
    {
      terminalId: null,
      title: null,
      agent: 'codex',
      sessionId: 'chat-2',
      state: 'working',
      stateStartedAt: 1000,
      task: { title: truncated80 }
    },
    {
      terminalId: null,
      title: null,
      agent: 'antigravity',
      sessionId: 'chat-3',
      state: 'working',
      stateStartedAt: 1000,
      task: { title: '# odd-flow: main' }
    }
  ]
  const dispatchList: FakeDispatchRecord[] = [
    { dispatchId: 'd-c1', taskId: 't-c1', runId: 'r-chat', terminal: null, state: 'running' },
    { dispatchId: 'd-c2', taskId: 't-c2', runId: 'r-chat', terminal: 'structworker_c2', state: 'dispatched' },
    { dispatchId: 'd-c3', taskId: 't-c3', runId: 'r-chat', terminal: null, state: 'ready' }
  ]
  const taskList: FakeTaskRecord[] = [
    { id: 't-c1', runId: 'r-chat', task_title: 'Fix chat main', spec: '# odd-flow: main\nMain chat session prompt' },
    { id: 't-c2', runId: 'r-chat', task_title: '', display_name: longTitle, spec: '# odd-flow: main\nAnother main chat prompt' },
    { id: 't-c3', runId: 'r-chat', task_title: '', display_name: '', spec: `# odd-flow: main\n${specFallbackSecret}\nSecond line secret` }
  ]
  let mode = 'organic'
  const calls: string[][] = []
  const fixture = await controlsFixture(() => chatRows, {
    runExecutable: createDispatchClassifierCli(() => dispatchList, () => taskList, calls),
    run: async (argv, childEnv) => {
      if (argv[2] === 'list') return fakeRun(argv, childEnv)
      if (argv[2] === 'show') return { stdout: JSON.stringify({ ...show, mode }), stderr: '' }
      if (argv[2] === 'session-mode') mode = argv[3]
      return { stdout: '', stderr: '' }
    }
  })
  try {
    const state = await fixture.worker.request('state')
    assert.deepEqual(state.agents.map(({ isWorker, odd }) => [isWorker, odd]), [
      [undefined, { ...show, mode: 'organic' }],
      [undefined, { ...show, mode: 'organic' }],
      [undefined, { ...show, mode: 'organic' }]
    ])
    assert.equal(JSON.stringify(state).includes('Second line secret'), false)
    assert.equal(JSON.stringify(state).includes('"spec":'), false)

    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: 3 sessions')

    // Reduce to sole chat coordinator and test toggleMode + mutations.
    chatRows.splice(1)
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    assert.equal(await fixture.worker.command(toggleCommand), 'Switched odd-flow mode to full-delegation.')
    const used = await fixture.worker.request('use', { agent: 'claude', sessionId: 'chat-1', profile: 'test' })
    assert.ok(used.state)
    const cleared = await fixture.worker.request('clear', { agent: 'claude', sessionId: 'chat-1' })
    assert.ok(cleared.state)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('keeps terminal and chat role workers hidden and immutable across all six roles, BOM, trailing whitespace, and non-first-line headers', async () => {
  const roles = ['explore', 'write', 'verify', 'review', 'refute', 'advise'] as const
  const specMarkers = roles.map((role, index) => `role-secret-${role}-${index}`)
  const agents: (Agent & { stateStartedAt: number })[] = roles.map((role, index) => (
    index % 2 === 0
      ? {
          terminalId: `term-${role}`,
          title: `Worker ${role}`,
          agent: 'claude',
          sessionId: `sid-${role}`,
          state: 'working',
          stateStartedAt: 1000,
          task: { title: `Task ${role}` }
        }
      : {
          terminalId: null,
          title: null,
          agent: 'codex',
          sessionId: `sid-${role}`,
          state: 'working',
          stateStartedAt: 1000,
          task: { title: `Task ${role}` }
        }
  ))
  const dispatchList: FakeDispatchRecord[] = roles.map((role, index) => ({
    dispatchId: `d-${role}`,
    taskId: `t-${role}`,
    runId: 'r-roles',
    terminal: index % 2 === 0 ? `term-${role}` : index === 3 ? 'structworker_review' : null,
    state: 'running'
  }))
  const taskList: FakeTaskRecord[] = [
    { id: 't-explore', runId: 'r-roles', task_title: 'Task explore', spec: `\ufeff# Role: explore   \n${specMarkers[0]}` },
    { id: 't-write', runId: 'r-roles', task_title: 'Task write', spec: `Intro\n# role: WRITE\t\n${specMarkers[1]}` },
    { id: 't-verify', runId: 'r-roles', task_title: 'Task verify', spec: `Preamble\r\n# Role: verify\r\n${specMarkers[2]}` },
    { id: 't-review', runId: 'r-roles', task_title: 'Task review', spec: `Line 1\nLine 2\n# ROLE: review\n${specMarkers[3]}` },
    { id: 't-refute', runId: 'r-roles', task_title: 'Task refute', spec: `# Role: refute\n${specMarkers[4]}` },
    { id: 't-advise', runId: 'r-roles', task_title: 'Task advise', spec: `Notes\n# Role: advise  \n${specMarkers[5]}` }
  ]
  const pythonCommands: string[] = []
  const fixture = await controlsFixture(() => agents, {
    runExecutable: createDispatchClassifierCli(() => dispatchList, () => taskList, []),
    run: async (argv, childEnv) => { pythonCommands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  try {
    const state = await fixture.worker.request('state')
    for (const row of state.agents) {
      assert.equal(row.isWorker, true)
      assert.equal(row.odd, null)
    }
    for (const marker of specMarkers) {
      assert.equal(JSON.stringify(state).includes(marker), false)
      assert.equal(fixture.worker.logs.some((line) => line.includes(marker)), false)
    }
    pythonCommands.length = 0
    for (const row of agents) {
      const target = { agent: row.agent as 'claude' | 'codex', sessionId: row.sessionId! }
      assert.match((await fixture.worker.request('use', { ...target, profile: 'test' })).error ?? '', /worker/i)
      assert.match((await fixture.worker.request('sessionMode', { ...target, mode: 'organic' })).error ?? '', /worker/i)
      assert.match((await fixture.worker.request('clear', target)).error ?? '', /worker/i)
    }
    assert.deepEqual(pythonCommands, [])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('fails closed on permanent and transient lookup failures, respects backoff and max retries, and recovers after backoff', async (t) => {
  let now = 1_000_000
  t.mock.method(Date, 'now', () => now)

  // Permanent negatives: run_not_found/dispatch_not_found on worker-show, missing runId, run_not_found on task-list.
  const permAgents: (Agent & { stateStartedAt: number })[] = [
    { terminalId: 't-show-not-found', title: 'A', agent: 'claude', sessionId: 's-1', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 't-missing-run', title: 'B', agent: 'claude', sessionId: 's-2', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 't-list-not-found', title: 'D', agent: 'claude', sessionId: 's-4', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 't-dispatch-not-found', title: 'E', agent: 'claude', sessionId: 's-5', state: 'waiting', stateStartedAt: 0 }
  ]
  const permDispatches: FakeDispatchRecord[] = [
    {
      dispatchId: 'd-show-nf', taskId: 'task-1', terminal: 't-show-not-found',
      showError: Object.assign(new Error('not found'), { stdout: JSON.stringify({ ok: false, error: { code: 'run_not_found' } }) })
    },
    { dispatchId: 'd-no-run', taskId: 'task-2', terminal: 't-missing-run', showError: cliOk({ dispatchId: 'd-no-run', runId: null }) },
    {
      dispatchId: 'd-list-nf', taskId: 'task-4', runId: 'r-nf', terminal: 't-list-not-found',
      taskListError: Object.assign(new Error('not found'), { stdout: JSON.stringify({ ok: false, error: { code: 'run_not_found' } }) })
    },
    {
      dispatchId: 'd-dispatch-nf', taskId: 'task-5', terminal: 't-dispatch-not-found',
      showError: Object.assign(new Error('dispatch not found'), { stdout: JSON.stringify({ ok: false, error: { code: 'dispatch_not_found' } }) })
    }
  ]
  const permCalls: string[][] = []
  const permFixture = await controlsFixture(() => permAgents, {
    runExecutable: createDispatchClassifierCli(() => permDispatches, () => [{ id: 'other-task', runId: 'r-valid', task_title: 'Other', spec: '# odd-flow: main\nMain' }], permCalls)
  })
  try {
    const first = await permFixture.worker.request('state')
    assert.deepEqual(first.agents.map((row) => row.isWorker), [true, true, true, true])
    for (const row of permAgents) {
      assert.match((await permFixture.worker.request('clear', { agent: 'claude', sessionId: row.sessionId! })).error ?? '', /worker/i)
    }
    permCalls.length = 0
    now += 120_000
    await permFixture.tick()
    assert.deepEqual(permCalls, [workerListArgv], 'permanent failures must never retry worker-show or task-list')
  } finally {
    await permFixture.worker.deactivate()
  }

  // Transient failures: backoff 30s, 60s, max 3 attempts; and recovery after backoff when lookup succeeds.
  let failShow = true
  let failTaskList = true
  const transientAgents: (Agent & { stateStartedAt: number })[] = [
    { terminalId: 't-show-flaky', title: 'Flaky Show', agent: 'claude', sessionId: 's-show', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 't-list-flaky', title: 'Flaky List', agent: 'codex', sessionId: 's-list', state: 'waiting', stateStartedAt: 0 }
  ]
  const transientCalls: string[][] = []
  const transientFixture = await controlsFixture(() => transientAgents, {
    runExecutable: async (_executable, argv) => {
      transientCalls.push([...argv])
      if (argv[1] === 'worker-list') {
        return cliOk({
          workers: [
            { dispatchId: 'd-flaky-show', taskId: 't-show', terminal: 't-show-flaky', state: 'running' },
            { dispatchId: 'd-flaky-list', taskId: 't-list', terminal: 't-list-flaky', state: 'running' }
          ]
        })
      }
      if (argv[1] === 'worker-show') {
        const id = argv[argv.indexOf('--dispatch') + 1]
        if (id === 'd-flaky-show' && failShow) return { stdout: 'not json', stderr: '' }
        return cliOk({ dispatchId: id, runId: id === 'd-flaky-show' ? 'r-show' : 'r-list' })
      }
      if (argv[1] === 'task-list') {
        const runId = argv[argv.indexOf('--run') + 1]
        if (runId === 'r-list' && failTaskList) throw new Error('temporary CLI error')
        return cliOk({
          runId,
          tasks: [{ id: runId === 'r-show' ? 't-show' : 't-list', task_title: 'Main', spec: '# odd-flow: main\nMain session' }]
        })
      }
      return cliOk({ runs: [] })
    }
  })
  try {
    // Attempt 1 at t=1_000_000
    await transientFixture.tick()
    assert.equal(transientCalls.filter((argv) => argv[1] === 'worker-show').length, 2)
    assert.equal(transientCalls.filter((argv) => argv[1] === 'task-list').length, 1)
    assert.match((await transientFixture.worker.request('clear', { agent: 'claude', sessionId: 's-show' })).error ?? '', /worker/i)
    // Immediate retry within 30s backoff must not repeat failed lookups.
    transientCalls.length = 0
    now += 15_000
    await transientFixture.tick()
    assert.deepEqual(transientCalls, [workerListArgv])

    // Attempt 2 at +30s: still fails for d-flaky-show; allow r-list to recover on attempt 2!
    failTaskList = false
    transientCalls.length = 0
    now += 15_000
    await transientFixture.tick()
    assert.equal(transientCalls.filter((argv) => argv[1] === 'worker-show').length, 1)
    assert.equal(transientCalls.filter((argv) => argv[1] === 'task-list').length, 1)
    // r-list recovered -> codex/s-list is now a main session!
    const recoveredState = await transientFixture.worker.request('state')
    assert.equal(recoveredState.agents[0].isWorker, true)
    assert.equal(recoveredState.agents[1].isWorker, undefined)

    // Within 60s backoff after attempt 2: no worker-show retry.
    transientCalls.length = 0
    now += 30_000
    await transientFixture.tick()
    assert.deepEqual(transientCalls, [workerListArgv])

    // Attempt 3 at +60s: still fails -> reaches max 3 attempts and never retries again.
    transientCalls.length = 0
    now += 30_000
    await transientFixture.tick()
    assert.equal(transientCalls.filter((argv) => argv[1] === 'worker-show').length, 1)

    transientCalls.length = 0
    now += 600_000
    await transientFixture.tick()
    assert.deepEqual(transientCalls, [workerListArgv])
  } finally {
    await transientFixture.worker.deactivate()
  }
})

test('reads subprocess output larger than the 1 MiB Node default', async () => {
  const size = 2 * 1024 * 1024
  const { stdout } = await main.runPython(
    ['-c', `import sys; sys.stdout.write("x" * ${size})`], { PATH: process.env.PATH }
  )
  assert.equal(stdout.length, size)
})

test('logs static diagnostics when a run task-list overflows the buffer and when its retries run out', async (t) => {
  let now = 1_000_000
  t.mock.method(Date, 'now', () => now)
  const spec = '# odd-flow: main\nprivate-main-spec'
  const agents: (Agent & { stateStartedAt: number })[] = [
    { terminalId: 't-main', title: 'Main', agent: 'claude', sessionId: 's-main', state: 'waiting', stateStartedAt: 0 }
  ]
  const fixture = await controlsFixture(() => agents, {
    runExecutable: async (_executable, argv) => {
      if (argv[1] === 'worker-list') {
        return cliOk({ workers: [{ dispatchId: 'd-main', taskId: 'task-main', terminal: 't-main', state: 'running' }] })
      }
      if (argv[1] === 'worker-show') return cliOk({ dispatchId: 'd-main', runId: 'run-big' })
      if (argv[1] === 'task-list') {
        throw Object.assign(new RangeError('stdout maxBuffer length exceeded'), {
          code: 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER', stdout: JSON.stringify({ ok: true, result: { tasks: [{ spec }] } })
        })
      }
      return cliOk({ runs: [] })
    }
  })
  const overflow = 'Orca task-list output exceeded the plugin buffer; sessions in that run stay classified as workers.'
  const exhausted = 'Stopped retrying an Orca task-list lookup after 3 attempts; sessions in that run stay classified as workers.'
  try {
    await fixture.tick()
    assert.equal((await fixture.worker.request('state')).agents[0].isWorker, true)
    assert.deepEqual(fixture.worker.logs, [overflow])
    now += 30_000
    await fixture.tick()
    now += 60_000
    await fixture.tick()
    assert.deepEqual(fixture.worker.logs, [overflow, overflow, overflow, exhausted])
    now += 600_000
    await fixture.tick()
    assert.deepEqual(fixture.worker.logs, [overflow, overflow, overflow, exhausted])
    for (const line of fixture.worker.logs) assert.ok(!/run-big|task-main|private-main-spec/.test(line))
  } finally {
    await fixture.worker.deactivate()
  }
})

test('deduplicates concurrent in-flight lookups and isolates caller aborts', async () => {
  let releaseShow!: () => void
  const showStarted = new Promise<void>((resolve) => { releaseShow = resolve })
  let resolveGate!: () => void
  const gate = new Promise<void>((resolve) => { resolveGate = resolve })
  let showCalls = 0
  let taskListCalls = 0
  const showSignals: (AbortSignal | undefined)[] = []
  const abortingController = new AbortController()
  const row: Agent & { stateStartedAt: number } = {
    terminalId: 't-conc', title: 'Concurrent', agent: 'claude', sessionId: 's-conc', state: 'waiting', stateStartedAt: 0
  }
  const host = mockHost({
    capabilities: ['agent:read', 'workspace:read', 'settings:own'],
    settings: { profileScript: currentScript },
    results: { ...statusHostResults, 'agents.list': { agents: [row] } }
  })
  let stop: undefined | (() => void)
  let commandSignal: AbortSignal | undefined
  const activate = main.createWorker({
    env, run: fakeRun, resolveOrca: async () => fakeOrca, platform: 'linux', scheduleRefresh: () => () => {},
    runExecutable: async (_executable, argv, _env, signal) => {
      if (argv[1] === 'worker-list') {
        return cliOk({ workers: [{ dispatchId: 'd-conc', taskId: 't-conc', terminal: 't-conc', state: 'running' }] })
      }
      if (argv[1] === 'worker-show') {
        showCalls++
        showSignals.push(signal)
        releaseShow()
        await gate
        return cliOk({ dispatchId: 'd-conc', runId: 'r-conc' })
      }
      if (argv[1] === 'task-list') {
        taskListCalls++
        return cliOk({ runId: 'r-conc', tasks: [{ id: 't-conc', task_title: 'Main', spec: '# odd-flow: main\nMain session' }] })
      }
      return cliOk({ runs: [] })
    }
  })
  const worker = await mountWorker({
    default: (api) => {
      stop = activate({
        ...api,
        commands: {
          register: (id, handler) => api.commands.register(id, (args, ctx) =>
            handler(args, { ...ctx, signal: commandSignal ?? ctx.signal }))
        }
      })
    },
    deactivate: () => stop?.()
  }, { host, commands: [openCommand, toggleCommand] })
  try {
    commandSignal = abortingController.signal
    const abortedCommand = worker.command(toggleCommand)
    await showStarted
    const concurrentState = worker.request('state')
    const concurrentUse = worker.request('use', { agent: 'claude', sessionId: 's-conc', profile: 'test' })
    // Aborting the first caller must reject that caller without aborting the shared worker-show signal.
    abortingController.abort(new Error('caller cancelled'))
    const abortedResult = await abortedCommand
    assert.match((abortedResult as { error?: string }).error ?? '', /cancelled/)
    assert.equal(showSignals[0]?.aborted, false)

    resolveGate()
    const [stateRes, useRes] = await Promise.all([concurrentState, concurrentUse])
    assert.equal(stateRes.agents[0].isWorker, undefined)
    assert.ok(useRes.state)
    assert.equal(showCalls, 1)
    assert.equal(taskListCalls, 1)
  } finally {
    resolveGate()
    await worker.deactivate()
  }
})

test('fails closed on ambiguous same-title live chat rows without poisoning the main chat once the role worker settles', async () => {
  let rows: (Agent & { stateStartedAt: number })[] = [
    { terminalId: null, title: null, agent: 'claude', sessionId: 'chat-main', state: 'waiting', stateStartedAt: 0, task: { title: 'Same title' } },
    { terminalId: null, title: null, agent: 'codex', sessionId: 'chat-worker', state: 'working', stateStartedAt: 0, task: { title: 'Same title' } }
  ]
  let workerState = 'running'
  const tasks: FakeTaskRecord[] = [
    { id: 't-main', runId: 'r-ambig', task_title: 'Same title', spec: '# odd-flow: main\nMain chat session' },
    { id: 't-worker', runId: 'r-ambig', task_title: 'Same title', spec: '# Role: write\nWorker brief' }
  ]
  const getDispatches = (): FakeDispatchRecord[] => [
    { dispatchId: 'd-main', taskId: 't-main', runId: 'r-ambig', terminal: null, state: 'running' },
    { dispatchId: 'd-worker', taskId: 't-worker', runId: 'r-ambig', terminal: null, state: workerState }
  ]
  const fixture = await controlsFixture(() => rows, {
    runExecutable: createDispatchClassifierCli(getDispatches, () => tasks, [])
  })
  try {
    // 1. Two live chats, one main and one role worker: both fail closed.
    const both = await fixture.worker.request('state')
    assert.deepEqual(both.agents.map((row) => row.isWorker), [true, true])
    assert.match((await fixture.worker.request('clear', { agent: 'claude', sessionId: 'chat-main' })).error ?? '', /worker/i)

    // 2. Role worker settles and leaves agents.list -> remaining main chat is NOT permanently poisoned.
    workerState = 'succeeded'
    rows = [rows[0]]
    const resolved = await fixture.worker.request('state')
    assert.equal(resolved.agents[0].isWorker, undefined)
    assert.deepEqual(resolved.agents[0].odd, show)
    const cleared = await fixture.worker.request('clear', { agent: 'claude', sessionId: 'chat-main' })
    assert.ok(cleared.state)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('preserves classification after dispatches settle for terminal main sessions and terminal role workers', async () => {
  let settled = false
  const termMain = (): Agent & { stateStartedAt: number } => ({
    terminalId: 'term-main', title: 'Main', agent: 'claude', sessionId: 's-term-main', state: 'waiting', stateStartedAt: 0,
    task: settled ? null : { title: 'Main task' }
  })
  const termWorker = (): Agent & { stateStartedAt: number } => ({
    terminalId: 'term-worker', title: 'Worker', agent: 'codex', sessionId: 's-term-worker', state: 'done', stateStartedAt: 0,
    task: settled ? null : { title: 'Worker task' }
  })
  const tasks: FakeTaskRecord[] = [
    { id: 't-tm', runId: 'r-settle', task_title: 'Main task', spec: '# odd-flow: main\nMain terminal prompt' },
    { id: 't-tw', runId: 'r-settle', task_title: 'Worker task', spec: '# Role: explore\nExplore prompt' }
  ]
  const getDispatches = (): FakeDispatchRecord[] => [
    { dispatchId: 'd-tm', taskId: 't-tm', runId: 'r-settle', terminal: 'term-main', state: settled ? 'succeeded' : 'running' },
    { dispatchId: 'd-tw', taskId: 't-tw', runId: 'r-settle', terminal: 'term-worker', state: settled ? 'succeeded' : 'running' }
  ]
  const fixture = await controlsFixture(() => [termMain(), termWorker()], {
    runExecutable: createDispatchClassifierCli(getDispatches, () => tasks, [])
  })
  try {
    const active = await fixture.worker.request('state')
    assert.deepEqual(active.agents.map((row) => row.isWorker), [undefined, true])

    settled = true
    const afterSettle = await fixture.worker.request('state')
    assert.deepEqual(afterSettle.agents.map((row) => row.isWorker), [undefined, true])

    const mainCleared = await fixture.worker.request('clear', { agent: 'claude', sessionId: 's-term-main' })
    assert.ok(mainCleared.state)
    assert.match((await fixture.worker.request('clear', { agent: 'codex', sessionId: 's-term-worker' })).error ?? '', /worker/i)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('attributes blocked attention to a newer active dispatch arriving ahead of an older active dispatch on the same terminal', async (t) => {
  const now = 1_800_000_000_000
  const startedAt = now - 120_000
  t.mock.method(Date, 'now', () => now)
  const workerRow = { ...dispatched, state: 'working' as Agent['state'], stateStartedAt: startedAt }
  let includeNewer = false
  const fixture = await controlsFixture(() => [agent('codex'), workerRow], {
    runExecutable: async () => cliOk({
      workers: [
        ...(includeNewer ? [{ dispatchId: 'newer-active', terminal: workerRow.terminalId, state: 'ready', agent: 'claude/newer' }] : []),
        { dispatchId: 'older-active', terminal: workerRow.terminalId, state: 'ready', agent: 'claude/older' }
      ]
    })
  })
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: test · organic')

    includeNewer = true
    workerRow.state = 'blocked'
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tooltip, `${task.title} — claude/newer, blocked 2m`)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('lists a blocked dispatched main session once in dashboards attention when its coordinator is visible', async (t) => {
  const root = await temp(t)
  const started = '2026-12-10T10:00:00Z'
  const blockedAt = Date.parse(started) + 30_000
  const coordinatorRow: Agent & { stateStartedAt: number } = {
    terminalId: 'term-coord',
    title: 'Coordinator',
    agent: 'codex',
    sessionId: 'sid-coord',
    state: 'waiting',
    stateStartedAt: Date.parse(started)
  }
  const dispatchedMainRow: Agent & { stateStartedAt: number } = {
    terminalId: 'term-main',
    title: 'Dispatched main',
    agent: 'claude',
    sessionId: 'sid-main',
    state: 'blocked',
    stateStartedAt: blockedAt,
    task: { title: 'Main session task' }
  }
  const worker = await fixture({ profileScript: currentScript }, [coordinatorRow, dispatchedMainRow], {
    runExecutable: async (executable, argv) => {
      if (executable === 'git') return { stdout: 'main\n', stderr: '' }
      if (argv[1] === 'worker-list') {
        return cliOk({
          workers: [{
            dispatchId: 'd-main',
            taskId: 't-main',
            state: 'running',
            terminal: 'term-main',
            agent: 'claude/sonnet',
            workspace: `ws::${root}`,
            attention: ['input']
          }]
        })
      }
      if (argv[1] === 'worker-show') return cliOk({ dispatchId: 'd-main', taskId: 't-main', runId: 'r-main' })
      if (argv[1] === 'run-list') {
        return cliOk({ runs: [{ id: 'r-main', objective: 'Main work', coordinator_handle: 'term-coord', created_at: started }] })
      }
      if (argv[1] === 'task-list') {
        return cliOk({
          runId: 'r-main',
          tasks: [{
            id: 't-main',
            task_title: 'Main session task',
            status: 'dispatched',
            created_at: started,
            completed_at: null,
            created_by_terminal_handle: 'term-coord',
            run_id: 'r-main',
            result: null,
            spec: '# odd-flow: main\nInvestigate main session issue'
          }]
        })
      }
      return cliOk()
    }
  }, {
    'agents.list': { agents: [coordinatorRow, dispatchedMainRow] },
    'workspace.readContext': () => { throw hostError('unavailable', 'No context') }
  })
  try {
    const state = await worker.request('state')
    assert.deepEqual(state.agents.map((row) => row.isWorker), [undefined, undefined])
    assert.equal(state.dashboards?.['term-coord'].errors.workspace, undefined)
    assert.deepEqual(state.dashboards?.['term-coord'].attention, [])
    assert.deepEqual(state.dashboards?.['term-main'].attention.map(({ label }) => label), ['This session is blocked'])
  } finally {
    await worker.deactivate()
  }
})

test('hides a chat whose active dispatch lookup fails while keeping a resolved chat main session visible', async () => {
  const mainChat: Agent & { stateStartedAt: number } = {
    terminalId: null,
    title: null,
    agent: 'claude',
    sessionId: 'chat-main-sid',
    state: 'waiting',
    stateStartedAt: 0,
    task: { title: 'Main chat task' }
  }
  const failingChat: Agent & { stateStartedAt: number } = {
    terminalId: null,
    title: null,
    agent: 'codex',
    sessionId: 'chat-fail-sid',
    state: 'waiting',
    stateStartedAt: 0,
    task: { title: 'Failing chat task' }
  }
  const dispatchList: FakeDispatchRecord[] = [
    { dispatchId: 'd-main', taskId: 't-main', runId: 'r-chat', terminal: null, state: 'running' },
    { dispatchId: 'd-fail', taskId: 't-fail', runId: 'r-fail', terminal: null, state: 'running', showError: new Error('show failed') }
  ]
  const taskList: FakeTaskRecord[] = [
    { id: 't-main', runId: 'r-chat', task_title: 'Main chat task', spec: '# odd-flow: main\nMain chat prompt' }
  ]
  const pythonCommands: string[] = []
  const fixture = await controlsFixture(() => [mainChat, failingChat], {
    runExecutable: createDispatchClassifierCli(() => dispatchList, () => taskList, []),
    run: async (argv, childEnv) => { pythonCommands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  try {
    const state = await fixture.worker.request('state')
    assert.equal(state.agents[0].isWorker, undefined)
    assert.deepEqual(state.agents[0].odd, show)
    assert.equal(state.agents[1].isWorker, true)
    assert.equal(state.agents[1].odd, null)

    const mainCleared = await fixture.worker.request('clear', { agent: 'claude', sessionId: 'chat-main-sid' })
    assert.ok(mainCleared.state)

    pythonCommands.length = 0
    const failTarget = { agent: 'codex' as const, sessionId: 'chat-fail-sid' }
    assert.match((await fixture.worker.request('use', { ...failTarget, profile: 'test' })).error ?? '', /worker/i)
    assert.match((await fixture.worker.request('sessionMode', { ...failTarget, mode: 'organic' })).error ?? '', /worker/i)
    assert.match((await fixture.worker.request('clear', failTarget)).error ?? '', /worker/i)
    assert.deepEqual(pythonCommands, [])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('retries absent tasks and non-string-spec rows with bounded backoff while failing closed', async (t) => {
  let now = 1_000_000
  t.mock.method(Date, 'now', () => now)

  const agents: (Agent & { stateStartedAt: number })[] = [
    { terminalId: 't-absent', title: 'Absent', agent: 'claude', sessionId: 's-absent', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 't-omitted', title: 'Omitted', agent: 'claude', sessionId: 's-omitted', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 't-null', title: 'Null', agent: 'claude', sessionId: 's-null', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 't-num', title: 'Num', agent: 'claude', sessionId: 's-num', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 't-obj', title: 'Obj', agent: 'claude', sessionId: 's-obj', state: 'waiting', stateStartedAt: 0 },
    { terminalId: null, title: null, agent: 'codex', sessionId: 's-chat-null', state: 'waiting', stateStartedAt: 0, task: { title: 'Chat null' } }
  ]
  const dispatches: FakeDispatchRecord[] = [
    { dispatchId: 'd-absent', taskId: 'task-absent', runId: 'r-spec', terminal: 't-absent', state: 'running' },
    { dispatchId: 'd-omitted', taskId: 'task-omitted', runId: 'r-spec', terminal: 't-omitted', state: 'running' },
    { dispatchId: 'd-null', taskId: 'task-null', runId: 'r-spec', terminal: 't-null', state: 'running' },
    { dispatchId: 'd-num', taskId: 'task-num', runId: 'r-spec', terminal: 't-num', state: 'running' },
    { dispatchId: 'd-obj', taskId: 'task-obj', runId: 'r-spec', terminal: 't-obj', state: 'running' },
    { dispatchId: 'd-chat-null', taskId: 'task-chat-null', runId: 'r-spec', terminal: null, state: 'running' }
  ]
  const tasks: FakeTaskRecord[] = [
    { id: 'task-omitted', runId: 'r-spec', task_title: 'Omitted', omitSpec: true },
    { id: 'task-null', runId: 'r-spec', task_title: 'Null', spec: null },
    { id: 'task-num', runId: 'r-spec', task_title: 'Num', spec: 42 },
    { id: 'task-obj', runId: 'r-spec', task_title: 'Obj', spec: { text: 'Main' } },
    { id: 'task-chat-null', runId: 'r-spec', task_title: 'Chat null', spec: null }
  ]
  const calls: string[][] = []
  const pythonCommands: string[] = []
  const fixture = await controlsFixture(() => agents, {
    runExecutable: createDispatchClassifierCli(() => dispatches, () => tasks, calls),
    run: async (argv, childEnv) => { pythonCommands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  try {
    // Attempt 1 at t=1_000_000
    const state = await fixture.worker.request('state')
    assert.deepEqual(state.agents.map((row) => row.isWorker), [true, true, true, true, true, true])
    assert.deepEqual(state.agents.map((row) => row.odd), [null, null, null, null, null, null])
    assert.equal(calls.filter((argv) => argv[1] === 'task-list').length, 1)

    pythonCommands.length = 0
    for (const row of agents) {
      const target = { agent: row.agent as 'claude' | 'codex', sessionId: row.sessionId! }
      assert.match((await fixture.worker.request('use', { ...target, profile: 'test' })).error ?? '', /worker/i)
      assert.match((await fixture.worker.request('sessionMode', { ...target, mode: 'organic' })).error ?? '', /worker/i)
      assert.match((await fixture.worker.request('clear', target)).error ?? '', /worker/i)
    }
    assert.deepEqual(pythonCommands, [])

    // Within 30s backoff: no task-list retry.
    calls.length = 0
    now += 15_000
    await fixture.tick()
    assert.deepEqual(calls, [workerListArgv])

    // Attempt 2 at +30s: still unresolved, still fails closed.
    calls.length = 0
    now += 15_000
    await fixture.tick()
    assert.equal(calls.filter((argv) => argv[1] === 'task-list').length, 1)
    assert.equal(calls.filter((argv) => argv[1] === 'worker-show').length, 0)

    // Within 60s backoff after attempt 2: no task-list retry.
    calls.length = 0
    now += 30_000
    await fixture.tick()
    assert.deepEqual(calls, [workerListArgv])

    // Attempt 3 at +60s: still unresolved -> reaches max 3 attempts.
    calls.length = 0
    now += 30_000
    await fixture.tick()
    assert.equal(calls.filter((argv) => argv[1] === 'task-list').length, 1)

    const stillWorker = await fixture.worker.request('state')
    assert.deepEqual(stillWorker.agents.map((row) => row.isWorker), [true, true, true, true, true, true])

    // Never retries task-list after the third attempt.
    calls.length = 0
    now += 600_000
    await fixture.tick()
    assert.deepEqual(calls, [workerListArgv])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('keeps a reused terminal hidden when a newer follow-up dispatch without a role line precedes an earlier role dispatch', async () => {
  const reusedRow: Agent & { stateStartedAt: number } = {
    terminalId: 'term-reused',
    title: 'Reused terminal',
    agent: 'claude',
    sessionId: 'sid-reused',
    state: 'waiting',
    stateStartedAt: 0,
    task: { title: 'Follow-up task' }
  }
  const dispatchList: FakeDispatchRecord[] = [
    { dispatchId: 'd-new', taskId: 't-new', runId: 'r-reused', terminal: 'term-reused', state: 'running' },
    { dispatchId: 'd-old', taskId: 't-old', runId: 'r-reused', terminal: 'term-reused', state: 'succeeded' }
  ]
  const taskList: FakeTaskRecord[] = [
    { id: 't-new', runId: 'r-reused', task_title: 'Follow-up task', spec: 'Follow-up prompt without role line' },
    { id: 't-old', runId: 'r-reused', task_title: 'Initial role task', spec: '# Role: write\nRole worker brief' }
  ]
  const pythonCommands: string[] = []
  const fixture = await controlsFixture(() => [reusedRow], {
    runExecutable: createDispatchClassifierCli(() => dispatchList, () => taskList, []),
    run: async (argv, childEnv) => { pythonCommands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  try {
    const state = await fixture.worker.request('state')
    assert.equal(state.agents[0].isWorker, true)
    assert.equal(state.agents[0].odd, null)
    pythonCommands.length = 0
    const target = { agent: 'claude' as const, sessionId: 'sid-reused' }
    assert.match((await fixture.worker.request('use', { ...target, profile: 'test' })).error ?? '', /worker/i)
    assert.match((await fixture.worker.request('sessionMode', { ...target, mode: 'organic' })).error ?? '', /worker/i)
    assert.match((await fixture.worker.request('clear', target)).error ?? '', /worker/i)
    assert.deepEqual(pythonCommands, [])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('does not mark a task added during an in-flight task-list call as permanently missing', async () => {
  const row1: Agent & { stateStartedAt: number } = {
    terminalId: 'term-1', title: 'One', agent: 'claude', sessionId: 'sid-1', state: 'waiting', stateStartedAt: 0
  }
  const row2: Agent & { stateStartedAt: number } = {
    terminalId: 'term-2', title: 'Two', agent: 'codex', sessionId: 'sid-2', state: 'waiting', stateStartedAt: 0
  }
  let rows = [row1]
  let includeSecond = false
  let includeSecondTask = false
  let taskListCalls = 0
  let markFirstTaskListStarted!: () => void
  const firstTaskListStarted = new Promise<void>((resolve) => { markFirstTaskListStarted = resolve })
  let releaseFirstTaskList!: () => void
  const firstTaskListGate = new Promise<void>((resolve) => { releaseFirstTaskList = resolve })
  let markSecondShowDone!: () => void
  const secondShowDone = new Promise<void>((resolve) => { markSecondShowDone = resolve })

  const fixture = await controlsFixture(() => rows, {
    runExecutable: async (_executable, argv) => {
      if (argv[1] === 'worker-list') {
        return cliOk({
          workers: [
            { dispatchId: 'd-1', taskId: 't-1', terminal: 'term-1', state: 'running' },
            ...(includeSecond ? [{ dispatchId: 'd-2', taskId: 't-2', terminal: 'term-2', state: 'running' }] : [])
          ]
        })
      }
      if (argv[1] === 'worker-show') {
        const dispatchId = argv[argv.indexOf('--dispatch') + 1]
        if (dispatchId === 'd-2') queueMicrotask(markSecondShowDone)
        return cliOk({ dispatchId, runId: 'r-race' })
      }
      if (argv[1] === 'task-list') {
        taskListCalls++
        if (taskListCalls === 1) {
          markFirstTaskListStarted()
          await firstTaskListGate
        }
        return cliOk({
          runId: 'r-race',
          tasks: [
            { id: 't-1', task_title: 'Main 1', spec: '# odd-flow: main\nMain session 1' },
            ...(includeSecondTask ? [{ id: 't-2', task_title: 'Main 2', spec: '# odd-flow: main\nMain session 2' }] : [])
          ]
        })
      }
      return cliOk({ runs: [] })
    }
  })
  try {
    const firstState = fixture.worker.request('state')
    await firstTaskListStarted

    rows = [row1, row2]
    includeSecond = true
    const secondState = fixture.worker.request('state')
    await secondShowDone
    await nextTurn()

    releaseFirstTaskList()
    const [res1, res2] = await Promise.all([firstState, secondState])
    assert.equal(res1.agents[0].isWorker, undefined)
    assert.equal(res2.agents[1].isWorker, true)

    includeSecondTask = true
    const thirdState = await fixture.worker.request('state')
    assert.equal(taskListCalls, 2)
    assert.equal(thirdState.agents[1].isWorker, undefined)
    assert.deepEqual(thirdState.agents[1].odd, show)
  } finally {
    releaseFirstTaskList()
    await fixture.worker.deactivate()
  }
})

test('keeps ordinary Orca terminal and chat workers hidden, immutable, and alerting as workers', async () => {
  const started = '2026-12-10T10:00:00Z'
  const coordRow: Agent & { stateStartedAt: number } = {
    terminalId: 'term-coord',
    title: 'Coordinator',
    agent: 'codex',
    sessionId: 'sid-coord',
    state: 'waiting',
    stateStartedAt: Date.parse(started)
  }
  const termWorker: Agent & { stateStartedAt: number } = {
    terminalId: 'term-ord',
    title: 'Ordinary worker',
    agent: 'claude',
    sessionId: 'sid-ord-term',
    state: 'working',
    stateStartedAt: Date.parse(started),
    task: { title: 'Ordinary terminal task' }
  }
  const chatWorker: Agent & { stateStartedAt: number } = {
    terminalId: null,
    title: null,
    agent: 'codex',
    sessionId: 'sid-ord-chat',
    state: 'working',
    stateStartedAt: Date.parse(started),
    task: { title: 'Ordinary chat task' }
  }
  let agents: (Agent & { stateStartedAt: number })[] = [termWorker, chatWorker]
  const dispatches: FakeDispatchRecord[] = [
    { dispatchId: 'd-ord-term', taskId: 't-ord-term', runId: 'r-ord', terminal: 'term-ord', state: 'running', agent: 'claude/sonnet' },
    { dispatchId: 'd-ord-chat', taskId: 't-ord-chat', runId: 'r-ord', terminal: null, state: 'running', agent: 'codex/gpt' }
  ]
  const tasks: FakeTaskRecord[] = [
    { id: 't-ord-term', runId: 'r-ord', task_title: 'Ordinary terminal task', spec: 'Fix the panel bug without any header' },
    { id: 't-ord-chat', runId: 'r-ord', task_title: 'Ordinary chat task', spec: 'Investigate chat bug without any header' }
  ]
  const pythonCommands: string[] = []
  const logs: string[] = []
  const workerOnly = await controlsFixture(() => agents, {
    capabilities: notificationCapabilities,
    log: (line) => logs.push(line),
    runExecutable: async (executable, argv) => {
      if (argv[0] === 'plugin' && argv[1] === 'list') return cliOk({ plugins: [installed('local.odd-flow-profiles')] })
      if (argv[0] === 'plugin') return cliOk()
      if (argv[1] === 'run-list') return cliOk({ runs: [{ id: 'r-ord', objective: 'Ordinary work', coordinator_handle: 'term-coord', created_at: started }] })
      return createDispatchClassifierCli(() => dispatches, () => tasks, [])(executable, argv, {}, undefined)
    },
    run: async (argv, childEnv) => { pythonCommands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  try {
    const state = await workerOnly.worker.request('state')
    assert.deepEqual(state.agents.map((row) => row.isWorker), [true, true])
    assert.deepEqual(state.agents.map((row) => row.odd), [null, null])

    pythonCommands.length = 0
    for (const row of [termWorker, chatWorker]) {
      const target = { agent: row.agent as 'claude' | 'codex', sessionId: row.sessionId! }
      assert.match((await workerOnly.worker.request('use', { ...target, profile: 'test' })).error ?? '', /worker/i)
      assert.match((await workerOnly.worker.request('sessionMode', { ...target, mode: 'organic' })).error ?? '', /worker/i)
      assert.match((await workerOnly.worker.request('clear', target)).error ?? '', /worker/i)
    }
    assert.equal(await workerOnly.worker.command(toggleCommand), 'Opened the ODD Flow panel.')
    assert.deepEqual(pythonCommands, [])
    assert.ok(logs.some((line) => line.includes('zero coordinators')))

    // With a coordinator present, an ordinary Orca terminal worker raises blocked alerts and Needs you attention.
    agents = [coordRow, termWorker]
    await workerOnly.tick()
    termWorker.state = 'blocked'
    termWorker.stateStartedAt = Date.parse(started) + 30_000
    await workerOnly.tick()
    assert.equal(workerOnly.status()?.text, 'odd: ⚠ needs you')
    assert.equal(workerOnly.worker.host.callsOf('notifications.show').length, 1)

    const withDash = await workerOnly.worker.request('state')
    assert.deepEqual(withDash.agents.map((row) => row.isWorker), [undefined, true])
    assert.deepEqual(withDash.dashboards?.['term-coord'].attention.map(({ label }) => label), [
      'Ordinary terminal task — claude/sonnet'
    ])
  } finally {
    await workerOnly.worker.deactivate()
  }
})

test('classifies by the first non-empty # odd-flow: main line across whitespace, BOM, case, and trailing text edge cases', async () => {
  const cases = [
    { id: 'ws-crlf', expectMain: true, spec: '\r\n  \n\t# odd-flow: main  \t\r\nMain task body' },
    { id: 'quoted-role', expectMain: true, spec: '# odd-flow: main\n\n> # Role: write\nQuoted role instruction' },
    { id: 'bom-start', expectMain: false, spec: '\ufeff# odd-flow: main\nMain body' },
    { id: 'bom-after-nl', expectMain: false, spec: '\n\ufeff# odd-flow: main\nMain body' },
    { id: 'bom-end', expectMain: false, spec: '# odd-flow: main\ufeff\nMain body' },
    { id: 'wrong-case', expectMain: false, spec: '# Odd-Flow: Main\nMain body' },
    { id: 'trailing-text', expectMain: false, spec: '# odd-flow: main extra\nMain body' },
    { id: 'second-line', expectMain: false, spec: 'Intro\n# odd-flow: main\nMain body' },
    { id: 'role-before', expectMain: false, spec: '# Role: write\n# odd-flow: main\nMain body' },
    { id: 'line-only', expectMain: true, spec: '# odd-flow: main' }
  ] as const

  const agents: (Agent & { stateStartedAt: number })[] = cases.map((item, index) => (
    index % 2 === 0
      ? { terminalId: `term-${item.id}`, title: item.id, agent: 'claude', sessionId: `sid-${item.id}`, state: 'waiting', stateStartedAt: 0 }
      : { terminalId: null, title: null, agent: 'codex', sessionId: `sid-${item.id}`, state: 'waiting', stateStartedAt: 0, task: { title: `Task ${item.id}` } }
  ))
  const dispatches: FakeDispatchRecord[] = cases.map((item, index) => ({
    dispatchId: `d-${item.id}`,
    taskId: `t-${item.id}`,
    runId: 'r-edge',
    terminal: index % 2 === 0 ? `term-${item.id}` : null,
    state: 'running'
  }))
  const tasks: FakeTaskRecord[] = cases.map((item) => ({
    id: `t-${item.id}`,
    runId: 'r-edge',
    task_title: `Task ${item.id}`,
    spec: item.spec
  }))
  const pythonCommands: string[] = []
  const fixture = await controlsFixture(() => agents, {
    runExecutable: createDispatchClassifierCli(() => dispatches, () => tasks, []),
    run: async (argv, childEnv) => { pythonCommands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  try {
    const state = await fixture.worker.request('state')
    for (const [index, item] of cases.entries()) {
      const row = state.agents[index]
      if (item.expectMain) {
        assert.equal(row.isWorker, undefined, `${item.id} should be a main session`)
        assert.deepEqual(row.odd, show, `${item.id} should load profile state`)
      } else {
        assert.equal(row.isWorker, true, `${item.id} should be hidden as a worker`)
        assert.equal(row.odd, null, `${item.id} should omit odd state`)
      }
    }

    pythonCommands.length = 0
    for (const [index, item] of cases.entries()) {
      const row = agents[index]
      const target = { agent: row.agent as 'claude' | 'codex', sessionId: row.sessionId! }
      if (item.expectMain) {
        assert.ok((await fixture.worker.request('clear', target)).state, `${item.id} clear should succeed`)
      } else {
        assert.match((await fixture.worker.request('use', { ...target, profile: 'test' })).error ?? '', /worker/i)
        assert.match((await fixture.worker.request('sessionMode', { ...target, mode: 'organic' })).error ?? '', /worker/i)
        assert.match((await fixture.worker.request('clear', target)).error ?? '', /worker/i)
      }
    }
    assert.deepEqual(pythonCommands.filter((cmd) => cmd !== 'list' && cmd !== 'show'), ['clear', 'clear', 'clear'])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('hides task-bearing chats whose dispatch is settled or absent even when all active chat lookups resolve', async () => {
  const rows: (Agent & { stateStartedAt: number })[] = [
    { terminalId: null, title: null, agent: 'claude', sessionId: 'chat-main', state: 'waiting', stateStartedAt: 0, task: { title: 'Active main chat' } },
    { terminalId: null, title: null, agent: 'codex', sessionId: 'chat-settled', state: 'waiting', stateStartedAt: 0, task: { title: 'Settled chat worker' } },
    { terminalId: null, title: null, agent: 'antigravity', sessionId: 'chat-ordinary', state: 'waiting', stateStartedAt: 0, task: { title: 'Unmatched ordinary chat' } }
  ]
  const dispatches: FakeDispatchRecord[] = [
    { dispatchId: 'd-main', taskId: 't-main', runId: 'r-chats', terminal: null, state: 'running' },
    { dispatchId: 'd-settled', taskId: 't-settled', runId: 'r-chats', terminal: null, state: 'succeeded' }
  ]
  const tasks: FakeTaskRecord[] = [
    { id: 't-main', runId: 'r-chats', task_title: 'Active main chat', spec: '# odd-flow: main\nMain chat' },
    { id: 't-settled', runId: 'r-chats', task_title: 'Settled chat worker', spec: '# odd-flow: main\nSettled chat' }
  ]
  const pythonCommands: string[] = []
  const fixture = await controlsFixture(() => rows, {
    runExecutable: createDispatchClassifierCli(() => dispatches, () => tasks, []),
    run: async (argv, childEnv) => { pythonCommands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  try {
    const state = await fixture.worker.request('state')
    assert.deepEqual(state.agents.map((row) => row.isWorker), [undefined, true, true])
    assert.deepEqual(state.agents.map((row) => row.odd), [show, null, null])

    pythonCommands.length = 0
    for (const row of [rows[1], rows[2]]) {
      const target = { agent: row.agent as 'codex' | 'antigravity', sessionId: row.sessionId! }
      assert.match((await fixture.worker.request('use', { ...target, profile: 'test' })).error ?? '', /worker/i)
      assert.match((await fixture.worker.request('sessionMode', { ...target, mode: 'organic' })).error ?? '', /worker/i)
      assert.match((await fixture.worker.request('clear', target)).error ?? '', /worker/i)
    }
    assert.deepEqual(pythonCommands, [])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('fails closed on ambiguous same-title live chat rows with an ordinary worker and recovers once the worker settles', async () => {
  let rows: (Agent & { stateStartedAt: number })[] = [
    { terminalId: null, title: null, agent: 'claude', sessionId: 'chat-main', state: 'waiting', stateStartedAt: 0, task: { title: 'Shared title' } },
    { terminalId: null, title: null, agent: 'codex', sessionId: 'chat-ordinary', state: 'working', stateStartedAt: 0, task: { title: 'Shared title' } }
  ]
  let workerState = 'running'
  const tasks: FakeTaskRecord[] = [
    { id: 't-main', runId: 'r-ambig-ord', task_title: 'Shared title', spec: '# odd-flow: main\nMain chat' },
    { id: 't-ord', runId: 'r-ambig-ord', task_title: 'Shared title', spec: 'Plain Orca worker without role or main line' }
  ]
  const dispatches = (): FakeDispatchRecord[] => [
    { dispatchId: 'd-main', taskId: 't-main', runId: 'r-ambig-ord', terminal: null, state: 'running' },
    { dispatchId: 'd-ord', taskId: 't-ord', runId: 'r-ambig-ord', terminal: null, state: workerState }
  ]
  const fixture = await controlsFixture(() => rows, {
    runExecutable: createDispatchClassifierCli(dispatches, () => tasks, [])
  })
  try {
    const both = await fixture.worker.request('state')
    assert.deepEqual(both.agents.map((row) => row.isWorker), [true, true])
    assert.match((await fixture.worker.request('clear', { agent: 'claude', sessionId: 'chat-main' })).error ?? '', /worker/i)

    workerState = 'succeeded'
    rows = [rows[0]]
    const recovered = await fixture.worker.request('state')
    assert.equal(recovered.agents[0].isWorker, undefined)
    assert.deepEqual(recovered.agents[0].odd, show)
    assert.ok((await fixture.worker.request('clear', { agent: 'claude', sessionId: 'chat-main' })).state)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('keeps reused terminals hidden in both dispatch orders', async () => {
  const rows: (Agent & { stateStartedAt: number })[] = [
    { terminalId: 'term-worker-then-main', title: 'Worker then main', agent: 'claude', sessionId: 'sid-wtm', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 'term-main-then-plain', title: 'Main then plain', agent: 'codex', sessionId: 'sid-mtp', state: 'waiting', stateStartedAt: 0 }
  ]
  const dispatches: FakeDispatchRecord[] = [
    { dispatchId: 'd-wtm-new', taskId: 't-wtm-new', runId: 'r-reused-both', terminal: 'term-worker-then-main', state: 'running' },
    { dispatchId: 'd-wtm-old', taskId: 't-wtm-old', runId: 'r-reused-both', terminal: 'term-worker-then-main', state: 'succeeded' },
    { dispatchId: 'd-mtp-new', taskId: 't-mtp-new', runId: 'r-reused-both', terminal: 'term-main-then-plain', state: 'running' },
    { dispatchId: 'd-mtp-old', taskId: 't-mtp-old', runId: 'r-reused-both', terminal: 'term-main-then-plain', state: 'succeeded' }
  ]
  const tasks: FakeTaskRecord[] = [
    { id: 't-wtm-new', runId: 'r-reused-both', task_title: 'New main', spec: '# odd-flow: main\nFollow-up main task' },
    { id: 't-wtm-old', runId: 'r-reused-both', task_title: 'Old worker', spec: 'Initial ordinary worker task' },
    { id: 't-mtp-new', runId: 'r-reused-both', task_title: 'New plain', spec: 'Follow-up headerless dispatch' },
    { id: 't-mtp-old', runId: 'r-reused-both', task_title: 'Old main', spec: '# odd-flow: main\nInitial main task' }
  ]
  const pythonCommands: string[] = []
  const fixture = await controlsFixture(() => rows, {
    runExecutable: createDispatchClassifierCli(() => dispatches, () => tasks, []),
    run: async (argv, childEnv) => { pythonCommands.push(argv[2]); return fakeRun(argv, childEnv) }
  })
  try {
    const state = await fixture.worker.request('state')
    assert.deepEqual(state.agents.map((row) => row.isWorker), [true, true])
    assert.deepEqual(state.agents.map((row) => row.odd), [null, null])

    pythonCommands.length = 0
    for (const row of rows) {
      const target = { agent: row.agent as 'claude' | 'codex', sessionId: row.sessionId! }
      assert.match((await fixture.worker.request('use', { ...target, profile: 'test' })).error ?? '', /worker/i)
      assert.match((await fixture.worker.request('sessionMode', { ...target, mode: 'organic' })).error ?? '', /worker/i)
      assert.match((await fixture.worker.request('clear', target)).error ?? '', /worker/i)
    }
    assert.deepEqual(pythonCommands, [])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('flips a missing or non-string-spec task to a main session after backoff without restarting the worker', async (t) => {
  let now = 2_000_000
  t.mock.method(Date, 'now', () => now)

  const agents: (Agent & { stateStartedAt: number })[] = [
    { terminalId: 'term-absent', title: 'Absent main', agent: 'claude', sessionId: 'sid-absent', state: 'waiting', stateStartedAt: 0 },
    { terminalId: 'term-null-spec', title: 'Null spec main', agent: 'codex', sessionId: 'sid-null-spec', state: 'waiting', stateStartedAt: 0 }
  ]
  const dispatches: FakeDispatchRecord[] = [
    { dispatchId: 'd-absent', taskId: 'task-absent', runId: 'r-recover', terminal: 'term-absent', state: 'running' },
    { dispatchId: 'd-null-spec', taskId: 'task-null-spec', runId: 'r-recover', terminal: 'term-null-spec', state: 'running' }
  ]
  let tasks: FakeTaskRecord[] = [
    { id: 'task-null-spec', runId: 'r-recover', task_title: 'Null spec main', spec: null }
  ]
  const calls: string[][] = []
  const fixture = await controlsFixture(() => agents, {
    runExecutable: createDispatchClassifierCli(() => dispatches, () => tasks, calls)
  })
  try {
    const initial = await fixture.worker.request('state')
    assert.deepEqual(initial.agents.map((row) => row.isWorker), [true, true])

    tasks = [
      { id: 'task-absent', runId: 'r-recover', task_title: 'Absent main', spec: '# odd-flow: main\nMain 1' },
      { id: 'task-null-spec', runId: 'r-recover', task_title: 'Null spec main', spec: '# odd-flow: main\nMain 2' }
    ]

    // Within 30s backoff they stay classified as workers.
    now += 15_000
    const beforeBackoff = await fixture.worker.request('state')
    assert.deepEqual(beforeBackoff.agents.map((row) => row.isWorker), [true, true])

    // After 30s backoff task-list refreshes and flips both rows to sessions.
    now += 15_000
    const recovered = await fixture.worker.request('state')
    assert.deepEqual(recovered.agents.map((row) => row.isWorker), [undefined, undefined])
    assert.deepEqual(recovered.agents.map((row) => row.odd), [show, show])
    assert.ok((await fixture.worker.request('clear', { agent: 'claude', sessionId: 'sid-absent' })).state)
    assert.ok((await fixture.worker.request('clear', { agent: 'codex', sessionId: 'sid-null-spec' })).state)

    // Once resolved, later refreshes do not re-query task-list for those tasks.
    calls.length = 0
    now += 120_000
    await fixture.tick()
    assert.deepEqual(calls, [workerListArgv])
  } finally {
    await fixture.worker.deactivate()
  }
})

test('refreshes an older cached active run beyond the cap until settled, then stops refreshing it', async (t) => {
  const root = await temp(t)
  const ownedDoc = await scriptAt(join(root, 'odd/tasks/owned.md'))
  await writeFile(ownedDoc, '# Owned\n\nBranch: `feature/dashboard`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| T1 | Old work | done |\n')
  const branchDoc = await scriptAt(join(root, 'odd/tasks/branch.md'))
  await writeFile(branchDoc, '# Branch\n\nBranch: `feature/dashboard`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| T1 | Branch work | pending |\n')

  const nowMs = Date.now()
  const oldTime = new Date(nowMs - 13 * 60 * 60 * 1000).toISOString()
  const recentBase = nowMs - 2 * 60 * 60 * 1000
  const runs = Array.from({ length: 10 }, (_, index) => ({
    id: `run_${index}`,
    objective: `Run ${index}`,
    coordinator_handle: 'codex',
    created_at: index === 0 ? oldTime : new Date(recentBase + index * 60_000).toISOString()
  }))

  let includeExtraRuns = false
  let olderSettled = false
  const calls: string[][] = []
  const worker = await fixture({ profileScript: currentScript }, [agent('codex')], {
    runExecutable: async (executable, argv) => {
      calls.push([...argv])
      if (executable === 'git') return { stdout: 'feature/dashboard\n', stderr: '' }
      if (argv[1] === 'worker-list' && !argv.includes('--run')) return cliOk({ workers: [] })
      if (argv[1] === 'run-list') {
        const extra = includeExtraRuns
          ? [
              { id: 'run_10', objective: 'New 10', coordinator_handle: 'codex', created_at: new Date(recentBase + 20 * 60_000).toISOString() },
              { id: 'run_11', objective: 'New 11', coordinator_handle: 'codex', created_at: new Date(recentBase + 21 * 60_000).toISOString() }
            ]
          : []
        return cliOk({ runs: [...extra, ...runs], nextCursor: null })
      }
      const run = argv[argv.indexOf('--run') + 1]
      if (argv[1] === 'task-list') {
        const isOld = run === 'run_0'
        return cliOk({
          runId: run,
          tasks: [{
            id: `task_${run}`, parent_id: null, created_by_terminal_handle: 'codex',
            task_title: `Task ${run}`, display_name: `Task ${run}`,
            spec: isOld ? 'Spec: odd/tasks/owned.md' : taskSpecMarker,
            status: 'completed', created_at: oldTime, completed_at: oldTime, run_id: run, result: null
          }]
        })
      }
      const oldActive = run === 'run_0' && !olderSettled
      return cliOk({
        workers: [{
          dispatchId: `ctx_${run}`, taskId: `task_${run}`,
          state: oldActive ? 'running' : 'succeeded',
          liveness: 'unverifiable',
          terminal: `t_${run}`, terminalState: 'retained', workspace: `ws::${root}`, host: 'local',
          attention: [oldActive ? 'input' : 'unverifiable']
        }],
        scope: { run, source: 'flag' }
      })
    }
  }, {
    'agents.list': { agents: [agent('codex')] },
    'workspace.readContext': { workspaceId: 'focus', branch: 'feature/dashboard', displayName: 'Dashboard', terminals: [{ id: 'codex' }] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Dashboard', path: root, branch: 'feature/dashboard', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const first = await worker.request('state')
    assert.deepEqual(first.dashboards?.codex.attention.map(({ label }) => label), ['Task run_0'])
    assert.equal(first.dashboards?.codex.feature?.path, 'odd/tasks/owned.md')

    // Push run_0 past the 10-run cap and settle its dispatch.
    includeExtraRuns = true
    olderSettled = true
    calls.length = 0
    const second = await worker.request('state')
    assert.deepEqual(second.dashboards?.codex.attention, [])
    assert.equal(second.dashboards?.codex.feature?.path, 'odd/tasks/branch.md')
    assert.ok(calls.some((argv) => argv[1] === 'task-list' && argv.includes('run_0')))

    // Once settled, run_0 stays capped and is not refreshed again.
    calls.length = 0
    const third = await worker.request('state')
    assert.deepEqual(third.dashboards?.codex.attention, [])
    assert.equal(calls.some((argv) => argv.includes('run_0')), false)
  } finally {
    await worker.deactivate()
  }
})

test('cold-loads an older active run beyond the cap when known from the global worker-list', async (t) => {
  const root = await temp(t)
  const started = new Date().toISOString()
  const runs = Array.from({ length: 12 }, (_, index) => ({
    id: `run_${index}`,
    objective: `Run ${index}`,
    coordinator_handle: 'codex',
    created_at: new Date(Date.parse(started) + index * 60_000).toISOString()
  }))
  const olderWorker: Agent & { stateStartedAt: number } = {
    terminalId: 't_old',
    title: 'Older worker',
    agent: 'claude',
    sessionId: 'sid-old',
    state: 'waiting',
    stateStartedAt: Date.parse(started)
  }
  const calls: string[][] = []
  const worker = await fixture({ profileScript: currentScript }, [agent('codex'), olderWorker], {
    runExecutable: async (executable, argv) => {
      calls.push([...argv])
      if (executable === 'git') return { stdout: 'feature/dashboard\n', stderr: '' }
      if (argv[1] === 'worker-list' && !argv.includes('--run')) {
        return cliOk({
          workers: [{
            dispatchId: 'ctx_old',
            taskId: 'task_old',
            terminal: 't_old',
            state: 'running',
            agent: 'claude/sonnet',
            attention: ['input']
          }],
          nextCursor: null
        })
      }
      if (argv[1] === 'worker-show') {
        return cliOk({ dispatchId: 'ctx_old', taskId: 'task_old', runId: 'run_0' })
      }
      if (argv[1] === 'run-list') {
        return cliOk({ runs, nextCursor: null })
      }
      const run = argv[argv.indexOf('--run') + 1]
      if (argv[1] === 'task-list') {
        return cliOk({
          runId: run,
          tasks: run === 'run_0'
            ? [{
                id: 'task_old', parent_id: null, created_by_terminal_handle: 'codex',
                task_title: 'Older active task', display_name: 'Older active task', spec: '# Role: write\nDo work',
                status: 'dispatched', created_at: started, completed_at: null, run_id: 'run_0', result: null
              }]
            : [{
                id: `task_${run}`, parent_id: null, created_by_terminal_handle: 'codex',
                task_title: `Task ${run}`, display_name: `Task ${run}`, spec: taskSpecMarker,
                status: 'completed', created_at: started, completed_at: started, run_id: run, result: null
              }]
        })
      }
      return cliOk({
        workers: run === 'run_0'
          ? [{
              dispatchId: 'ctx_old', taskId: 'task_old', state: 'running', liveness: 'unverifiable',
              terminal: 't_old', terminalState: 'retained', workspace: `ws::${root}`, host: 'local',
              agent: 'claude/sonnet', attention: ['input']
            }]
          : [],
        scope: { run, source: 'flag' }
      })
    }
  }, {
    'agents.list': { agents: [agent('codex'), olderWorker] },
    'workspace.readContext': { workspaceId: 'focus', branch: 'feature/dashboard', displayName: 'Dashboard', terminals: [{ id: 'codex' }] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Dashboard', path: root, branch: 'feature/dashboard', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const state = await worker.request('state')
    assert.deepEqual(state.dashboards?.codex.errors, {})
    assert.deepEqual(state.dashboards?.codex.attention.map(({ label }) => label), ['Older active task — claude/sonnet'])
    // Older settled run beyond the cap (run_1) is not refreshed.
    assert.equal(calls.some((argv) => argv.includes('run_1')), false)
  } finally {
    await worker.deactivate()
  }
})

test('alerts once and updates status for an escalated structured chat worker, and shows input attention without alerting', async () => {
  let attention: string[] = []
  const dispatches = (): FakeDispatchRecord[] => [{
    dispatchId: 'd-chat',
    taskId: 't-chat',
    runId: 'r-chat',
    terminal: 'structworker_chat1',
    state: 'running',
    agent: 'claude/sonnet',
    attention
  }]
  const tasks: FakeTaskRecord[] = [{
    id: 't-chat',
    runId: 'r-chat',
    task_title: 'Audit chat alerts',
    spec: '# Role: write\nInspect alerts'
  }]
  const fixture = await controlsFixture(() => [agent('codex')], {
    capabilities: notificationCapabilities,
    runExecutable: createDispatchClassifierCli(dispatches, () => tasks, [])
  })
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)

    attention = ['input']
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tooltip, 'Audit chat alerts — claude/sonnet')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)

    attention = ['escalation']
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tooltip, 'Audit chat alerts — claude/sonnet')
    assert.deepEqual(fixture.worker.host.callsOf('notifications.show'), [
      { title: 'Worker needs you', body: 'Audit chat alerts — claude/sonnet, escalated' }
    ])

    await fixture.tick()
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 1)

    attention = []
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: test · organic')

    attention = ['escalation']
    await fixture.tick()
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 2)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('alerts for an escalated off-focus terminal worker with its resolved title and falls back to Worker when unresolved', async () => {
  let childAttention: string[] = []
  let noTaskAttention: string[] = []
  const dispatches = (): FakeDispatchRecord[] => [
    {
      dispatchId: 'd-child',
      taskId: 't-child',
      runId: 'r-child',
      terminal: 'term-child-worktree',
      state: 'running',
      agent: 'codex/gpt',
      attention: childAttention
    },
    {
      dispatchId: 'd-notask',
      taskId: null,
      terminal: 'term-other-worktree',
      state: 'running',
      agent: 'claude/haiku',
      attention: noTaskAttention
    }
  ]
  const tasks: FakeTaskRecord[] = [{
    id: 't-child',
    runId: 'r-child',
    task_title: 'Child worktree fix',
    spec: '# Role: write\nFix'
  }]
  const fixture = await controlsFixture(() => [agent('codex')], {
    capabilities: notificationCapabilities,
    runExecutable: createDispatchClassifierCli(dispatches, () => tasks, [])
  })
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)

    childAttention = ['escalation']
    noTaskAttention = ['escalation']
    await fixture.tick()
    await nextTurn()
    assert.equal(fixture.status()?.text, 'odd: ⚠ needs you')
    assert.equal(fixture.status()?.tooltip, 'Child worktree fix — codex/gpt\nWorker — claude/haiku')
    assert.deepEqual(fixture.worker.host.callsOf('notifications.show'), [
      { title: 'Worker needs you', body: 'Child worktree fix — codex/gpt, escalated' },
      { title: 'Worker needs you', body: 'Worker — claude/haiku, escalated' }
    ])

    await fixture.tick()
    await nextTurn()
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 2)

    childAttention = []
    await fixture.tick()
    childAttention = ['escalation']
    await fixture.tick()
    await nextTurn()
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 3)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('alerts for an escalated chat worker with no coordinator in focus while keeping the status bar hidden', async () => {
  let attention: string[] = []
  const dispatches = (): FakeDispatchRecord[] => [{
    dispatchId: 'd-alone',
    taskId: 't-alone',
    runId: 'r-alone',
    terminal: 'structworker_alone',
    state: 'running',
    agent: 'claude/sonnet',
    attention
  }]
  const tasks: FakeTaskRecord[] = [{
    id: 't-alone',
    runId: 'r-alone',
    task_title: 'Background chat work',
    spec: '# Role: write\nWork'
  }]
  const fixture = await controlsFixture(() => [], {
    capabilities: notificationCapabilities,
    runExecutable: createDispatchClassifierCli(dispatches, () => tasks, [])
  })
  try {
    await fixture.tick()
    assert.equal(fixture.status()?.visible, false)
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)

    attention = ['escalation']
    await fixture.tick()
    assert.equal(fixture.status()?.visible, false)
    assert.deepEqual(fixture.worker.host.callsOf('notifications.show'), [
      { title: 'Worker needs you', body: 'Background chat work — claude/sonnet, escalated' }
    ])

    await fixture.tick()
    assert.equal(fixture.status()?.visible, false)
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 1)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('skips an active # odd-flow: main chat dispatch with escalation from worker alerts and status', async () => {
  let attention: string[] = []
  const dispatches = (): FakeDispatchRecord[] => [
    {
      dispatchId: 'd-main-chat',
      taskId: 't-main-chat',
      runId: 'r-main-chat',
      terminal: 'structworker_main',
      state: 'running',
      agent: 'claude/opus',
      attention
    },
    {
      dispatchId: 'd-main-null',
      taskId: 't-main-null',
      runId: 'r-main-chat',
      terminal: null,
      state: 'running',
      agent: 'codex/gpt',
      attention
    }
  ]
  const tasks: FakeTaskRecord[] = [
    {
      id: 't-main-chat',
      runId: 'r-main-chat',
      task_title: 'Main chat coordinator',
      spec: '# odd-flow: main\nCoordinate'
    },
    {
      id: 't-main-null',
      runId: 'r-main-chat',
      task_title: 'Null terminal main',
      spec: '# odd-flow: main\nCoordinate'
    }
  ]
  const fixture = await controlsFixture(() => [agent('codex')], {
    capabilities: notificationCapabilities,
    runExecutable: createDispatchClassifierCli(dispatches, () => tasks, [])
  })
  try {
    await fixture.tick()
    attention = ['escalation']
    await fixture.tick()
    assert.equal(fixture.status()?.text, 'odd: test · organic')
    assert.equal(fixture.worker.host.callsOf('notifications.show').length, 0)
  } finally {
    await fixture.worker.deactivate()
  }
})

test('gives a dispatched chat coordinator a dashboard with its workers, cited feature doc, and no self-dispatch', async (t) => {
  const root = await temp(t)
  const doc = await scriptAt(join(root, 'odd/tasks/chat-coord.md'))
  await writeFile(doc, '# Chat coordinator\n\nBranch: `other-branch`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Ship feature | in_progress |\n')
  const started = '2026-12-10T10:00:00Z'
  const startedAt = Date.parse(started)
  const chatCoordinator: Agent & { stateStartedAt: number } = {
    terminalId: null,
    title: null,
    agent: 'claude',
    sessionId: 'chat-coord-sid',
    state: 'working',
    stateStartedAt: startedAt,
    task: { title: 'odd-flow: main' }
  }
  const worker = await fixture({ profileScript: currentScript }, [chatCoordinator], {
    runExecutable: async (executable, argv) => {
      if (executable === 'git') return { stdout: 'main\n', stderr: '' }
      if (argv[1] === 'worker-list' && !argv.includes('--run')) {
        return cliOk({
          workers: [
            {
              dispatchId: 'd-self',
              taskId: 't-self',
              state: 'running',
              terminal: 'structworker_main',
              agent: 'claude/opus',
              workspace: `ws::${root}`,
              attention: ['input']
            },
            {
              dispatchId: 'd-worker',
              taskId: 't-worker',
              state: 'running',
              terminal: 'structworker_worker',
              agent: 'codex/gpt',
              workspace: `ws::${root}`,
              attention: ['escalation']
            }
          ]
        })
      }
      if (argv[1] === 'worker-show') {
        const dispatchId = argv[argv.indexOf('--dispatch') + 1]
        return cliOk({ dispatchId, taskId: dispatchId === 'd-self' ? 't-self' : 't-worker', runId: 'r-parent' })
      }
      if (argv[1] === 'run-list') {
        return cliOk({ runs: [{ id: 'r-parent', objective: 'Parent', coordinator_handle: null, created_at: started }] })
      }
      const run = argv[argv.indexOf('--run') + 1]
      if (argv[1] === 'task-list') {
        assert.equal(run, 'r-parent')
        return cliOk({
          runId: 'r-parent',
          tasks: [
            {
              id: 't-self',
              task_title: 'odd-flow: main',
              status: 'dispatched',
              created_at: started,
              completed_at: null,
              created_by_terminal_handle: 'term-parent',
              run_id: 'r-parent',
              result: null,
              spec: '# odd-flow: main\nCoordinate work'
            },
            {
              id: 't-worker',
              task_title: 'Implement chat dashboard',
              status: 'dispatched',
              created_at: started,
              completed_at: null,
              created_by_terminal_handle: 'structworker_main',
              run_id: 'r-parent',
              result: null,
              spec: 'Spec: odd/tasks/chat-coord.md\nImplement'
            }
          ]
        })
      }
      return cliOk({
        scope: { run, source: 'flag' },
        workers: [
          {
            dispatchId: 'd-self',
            taskId: 't-self',
            state: 'running',
            terminal: 'structworker_main',
            agent: 'claude/opus',
            workspace: `ws::${root}`,
            attention: ['input']
          },
          {
            dispatchId: 'd-worker',
            taskId: 't-worker',
            state: 'running',
            terminal: 'structworker_worker',
            agent: 'codex/gpt',
            workspace: `ws::${root}`,
            attention: ['escalation']
          }
        ]
      })
    }
  }, {
    'agents.list': { agents: [chatCoordinator] },
    'workspace.readContext': { workspaceId: 'focus', branch: 'main', displayName: 'Main', terminals: [] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Main', path: root, branch: 'main', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const state = await worker.request('state')
    const dashboard = state.dashboards?.['chat:claude:chat-coord-sid'] as (Record<string, unknown> | undefined)
    assert.ok(dashboard, 'chat coordinator should have a dashboard under chat:claude:chat-coord-sid')
    assert.equal(dashboard.key, 'chat:claude:chat-coord-sid')
    assert.deepEqual(dashboard.attention, [
      { label: 'Implement chat dashboard — codex/gpt', since: startedAt }
    ])
    assert.equal((dashboard.feature as { path?: string } | null)?.path, 'odd/tasks/chat-coord.md')
    assert.deepEqual(dashboard.errors, {})
  } finally {
    await worker.deactivate()
  }
})

test('leaves a dispatched chat coordinator unresolved with no worker rows and no workers error when two same-title main dispatches match', async (t) => {
  const root = await temp(t)
  const doc = await scriptAt(join(root, 'odd/tasks/branch.md'))
  await writeFile(doc, '# Branch doc\n\nBranch: `main`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Work | pending |\n')
  const started = '2026-12-10T10:00:00Z'
  const chatCoordinator: Agent & { stateStartedAt: number } = {
    terminalId: null,
    title: null,
    agent: 'claude',
    sessionId: 'chat-ambig-sid',
    state: 'working',
    stateStartedAt: Date.parse(started),
    task: { title: 'odd-flow: main' }
  }
  const worker = await fixture({ profileScript: currentScript }, [chatCoordinator], {
    runExecutable: async (executable, argv) => {
      if (executable === 'git') return { stdout: 'main\n', stderr: '' }
      if (argv[1] === 'worker-list' && !argv.includes('--run')) {
        return cliOk({
          workers: [
            {
              dispatchId: 'd-one',
              taskId: 't-one',
              state: 'running',
              terminal: 'structworker_one',
              agent: 'claude/opus',
              workspace: `ws::${root}`
            },
            {
              dispatchId: 'd-two',
              taskId: 't-two',
              state: 'running',
              terminal: 'structworker_two',
              agent: 'claude/opus',
              workspace: `ws::${root}`
            }
          ]
        })
      }
      if (argv[1] === 'worker-show') {
        const dispatchId = argv[argv.indexOf('--dispatch') + 1]
        return cliOk({ dispatchId, taskId: dispatchId === 'd-one' ? 't-one' : 't-two', runId: 'r-ambig' })
      }
      if (argv[1] === 'run-list') {
        return cliOk({ runs: [{ id: 'r-ambig', objective: 'Ambig', coordinator_handle: null, created_at: started }] })
      }
      if (argv[1] === 'task-list') {
        return cliOk({
          runId: 'r-ambig',
          tasks: [
            {
              id: 't-one',
              task_title: 'odd-flow: main',
              status: 'dispatched',
              created_at: started,
              completed_at: null,
              created_by_terminal_handle: null,
              run_id: 'r-ambig',
              result: null,
              spec: '# odd-flow: main\nFirst'
            },
            {
              id: 't-two',
              task_title: 'odd-flow: main',
              status: 'dispatched',
              created_at: started,
              completed_at: null,
              created_by_terminal_handle: null,
              run_id: 'r-ambig',
              result: null,
              spec: '# odd-flow: main\nSecond'
            }
          ]
        })
      }
      return cliOk({ workers: [], scope: { run: 'r-ambig', source: 'flag' } })
    }
  }, {
    'agents.list': { agents: [chatCoordinator] },
    'workspace.readContext': { workspaceId: 'focus', branch: 'main', displayName: 'Main', terminals: [] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Main', path: root, branch: 'main', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const state = await worker.request('state')
    const dashboard = state.dashboards?.['chat:claude:chat-ambig-sid'] as (Record<string, unknown> | undefined)
    assert.ok(dashboard, 'ambiguous chat coordinator should still get a fallback dashboard')
    assert.equal(dashboard.key, 'chat:claude:chat-ambig-sid')
    assert.deepEqual(dashboard.attention, [])
    assert.equal((dashboard.feature as { path?: string } | null)?.path, 'odd/tasks/branch.md')
    assert.deepEqual(dashboard.errors, {})
    assert.equal((dashboard.errors as { workers?: string }).workers, undefined)
  } finally {
    await worker.deactivate()
  }
})

test('gives a blocked top-level chat coordinator a dashboard with its blocked state, branch feature doc, and no workers error', async (t) => {
  const root = await temp(t)
  const doc = await scriptAt(join(root, 'odd/tasks/top-level.md'))
  await writeFile(doc, '# Top-level doc\n\nBranch: `main`\n\n## Tasks\n| ID | Work | Status |\n| --- | --- | --- |\n| 1 | Work | in_progress |\n')
  const blockedAt = Date.parse('2026-12-10T10:05:00Z')
  const topChat: Agent & { stateStartedAt: number } = {
    terminalId: null,
    title: 'Top-level chat',
    agent: 'claude',
    sessionId: 'chat-top-sid',
    state: 'blocked',
    stateStartedAt: blockedAt
  }
  const worker = await fixture({ profileScript: currentScript }, [topChat], {
    runExecutable: async (executable, argv) => {
      if (executable === 'git') return { stdout: 'main\n', stderr: '' }
      if (argv[1] === 'run-list') return cliOk({ runs: [] })
      return dispatches()
    }
  }, {
    'agents.list': { agents: [topChat] },
    'workspace.readContext': { workspaceId: 'focus', branch: 'main', displayName: 'Main', terminals: [] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Main', path: root, branch: 'main', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const state = await worker.request('state')
    const dashboard = state.dashboards?.['chat:claude:chat-top-sid'] as (Record<string, unknown> | undefined)
    assert.ok(dashboard, 'top-level chat coordinator should have a dashboard')
    assert.equal(dashboard.key, 'chat:claude:chat-top-sid')
    assert.deepEqual(dashboard.attention, [{ label: 'This session is blocked', since: blockedAt }])
    assert.equal((dashboard.feature as { path?: string } | null)?.path, 'odd/tasks/top-level.md')
    assert.deepEqual(dashboard.errors, {})
    assert.equal((dashboard.errors as { workers?: string }).workers, undefined)
  } finally {
    await worker.deactivate()
  }
})

test('focusTerminal switches only to a listed waiting or blocked worker terminal and re-checks freshly', async () => {
  const cliCalls: (readonly string[])[] = []
  let workerState: Agent['state'] = 'waiting'
  let listWorkers = true
  let workerCheckFails = false
  let switchError = false

  const worker = await fixture({ profileScript: currentScript }, [], {
    runExecutable: async (executable, argv, cliEnv, _signal, timeout) => {
      assert.equal(executable, fakeOrca)
      cliCalls.push([...argv])
      if (argv[0] === 'orchestration' && argv[1] === 'worker-list') {
        if (workerCheckFails) throw new Error('worker-list offline')
        return cliOk({
          workers: [
            { dispatchId: 'd-worker', taskId: 't-worker', terminal: 'term-worker', state: 'running' },
            { dispatchId: 'd-main', taskId: 't-main', terminal: 'term-coord', state: 'running' }
          ]
        })
      }
      if (argv[0] === 'orchestration' && argv[1] === 'worker-show') {
        const dispatchId = argv[argv.indexOf('--dispatch') + 1]
        return cliOk({ dispatchId, taskId: dispatchId === 'd-main' ? 't-main' : 't-worker', runId: 'r-focus' })
      }
      if (argv[0] === 'orchestration' && argv[1] === 'task-list') {
        return cliOk({
          runId: 'r-focus',
          tasks: [
            {
              id: 't-main', task_title: 'Main', status: 'dispatched', created_at: '2026-12-10T10:00:00Z',
              completed_at: null, created_by_terminal_handle: null, run_id: 'r-focus', result: null,
              spec: '# odd-flow: main\nCoord'
            },
            {
              id: 't-worker', task_title: 'Worker', status: 'dispatched', created_at: '2026-12-10T10:00:00Z',
              completed_at: null, created_by_terminal_handle: 'term-coord', run_id: 'r-focus', result: null,
              spec: '# Role: write\nWork'
            }
          ]
        })
      }
      if (argv[0] === 'terminal' && argv[1] === 'switch') {
        assert.deepEqual(cliEnv, { ODD_FLOW_HOME: '/keep' })
        assert.equal(timeout, 5000)
        if (switchError) return { stdout: JSON.stringify({ ok: false, error: { message: 'Terminal vanished' } }), stderr: '' }
        return cliOk({ switched: true })
      }
      return cliOk({ runs: [] })
    }
  }, {
    'agents.list': () => ({
      agents: [
        { ...agent('claude', 'coord-sid'), terminalId: 'term-coord', state: 'blocked' },
        ...(listWorkers ? [{ ...agent('codex', 'worker-sid'), terminalId: 'term-worker', state: workerState }] : [])
      ]
    })
  })

  const requestFocus = (terminalId: string) =>
    (worker.request as (name: string, input: unknown) => Promise<{ error?: string }>)('focusTerminal', { terminalId })

  try {
    assert.deepEqual(await requestFocus('term-worker'), {})
    assert.deepEqual(
      cliCalls.filter((argv) => argv[0] === 'terminal'),
      [['terminal', 'switch', '--terminal', 'term-worker', '--json']]
    )

    switchError = true
    assert.deepEqual(await requestFocus('term-worker'), { error: 'Could not switch terminal: Terminal vanished' })
    switchError = false

    cliCalls.length = 0
    for (const [label, setup, id] of [
      ['unlisted terminal', () => { listWorkers = false }, 'term-worker'],
      ['working worker', () => { listWorkers = true; workerState = 'working' }, 'term-worker'],
      ['coordinator terminal', () => { workerState = 'blocked' }, 'term-coord'],
      ['leading dash id', () => {}, '-help'],
      ['unavailable worker check', () => { workerCheckFails = true }, 'term-worker']
    ] as const) {
      setup()
      const res = await requestFocus(id)
      assert.ok(res.error, `${label} should be rejected with an error`)
      assert.deepEqual(
        cliCalls.filter((argv) => argv[0] === 'terminal'),
        [],
        `${label} must not run terminal switch`
      )
    }

    assert.equal(worker.logs.some((line) => line.includes('term-worker') || line.includes('term-coord')), false)
  } finally {
    await worker.deactivate()
  }
})

test('excludes grandchild workers created by known sessions or child main dispatches from the parent coordinator dashboard', async (t) => {
  const root = await temp(t)
  const otherRoot = await temp(t)
  const started = '2026-12-10T10:00:00Z'
  const startedAt = Date.parse(started)
  const parentCoord: Agent & { stateStartedAt: number } = {
    terminalId: 'term-parent',
    title: 'Parent coordinator',
    agent: 'codex',
    sessionId: 'sid-parent',
    state: 'waiting',
    stateStartedAt: startedAt
  }
  const otherOpenCoord: Agent & { stateStartedAt: number } = {
    terminalId: 'term-other-coord',
    title: 'Other coordinator',
    agent: 'claude',
    sessionId: 'sid-other-coord',
    state: 'waiting',
    stateStartedAt: startedAt
  }
  const childChatCoord: Agent & { stateStartedAt: number } = {
    terminalId: null,
    title: null,
    agent: 'claude',
    sessionId: 'sid-child-chat',
    state: 'working',
    stateStartedAt: startedAt,
    task: { title: 'odd-flow: main' }
  }
  const allWorkers = [
    { dispatchId: 'd-own', taskId: 't-own', state: 'running', terminal: 'term-own', agent: 'codex/gpt', workspace: `ws::${root}`, attention: ['escalation'] },
    { dispatchId: 'd-child-chat', taskId: 't-child-chat', state: 'running', terminal: 'structworker_child', agent: 'claude/opus', workspace: `ws::${root}` },
    { dispatchId: 'd-child-wt', taskId: 't-child-wt', state: 'running', terminal: 'term-child-wt', agent: 'claude/opus', workspace: `ws::${otherRoot}` },
    { dispatchId: 'd-gc-chat', taskId: 't-gc-chat', state: 'running', terminal: 'structworker_gc', agent: 'codex/gpt', workspace: `ws::${root}`, attention: ['escalation'] },
    { dispatchId: 'd-gc-wt', taskId: 't-gc-wt', state: 'running', terminal: 'term-gc-wt', agent: 'codex/gpt', workspace: `ws::${otherRoot}`, attention: ['escalation'] },
    { dispatchId: 'd-gc-open', taskId: 't-gc-open', state: 'running', terminal: 'term-gc-open', agent: 'codex/gpt', workspace: `ws::${root}`, attention: ['escalation'] }
  ]
  const taskRunMap: Record<string, { taskId: string; runId: string }> = {
    'd-own': { taskId: 't-own', runId: 'r-parent' },
    'd-child-chat': { taskId: 't-child-chat', runId: 'r-parent' },
    'd-child-wt': { taskId: 't-child-wt', runId: 'r-parent' },
    'd-gc-chat': { taskId: 't-gc-chat', runId: 'r-parent' },
    'd-gc-wt': { taskId: 't-gc-wt', runId: 'r-parent' },
    'd-gc-open': { taskId: 't-gc-open', runId: 'r-parent' }
  }
  const worker = await fixture({ profileScript: currentScript }, [parentCoord, otherOpenCoord, childChatCoord], {
    runExecutable: async (executable, argv) => {
      if (executable === 'git') return { stdout: 'main\n', stderr: '' }
      if (argv[1] === 'worker-list' && !argv.includes('--run')) return cliOk({ workers: allWorkers })
      if (argv[1] === 'worker-show') {
        const dispatchId = argv[argv.indexOf('--dispatch') + 1]
        return cliOk({ dispatchId, ...taskRunMap[dispatchId] })
      }
      if (argv[1] === 'run-list') {
        return cliOk({ runs: [{ id: 'r-parent', objective: 'Parent', coordinator_handle: 'term-parent', created_at: started }] })
      }
      if (argv[1] === 'task-list') {
        return cliOk({
          runId: 'r-parent',
          tasks: [
            { id: 't-own', task_title: 'Own worker', status: 'dispatched', created_at: started, completed_at: null, created_by_terminal_handle: 'term-parent', run_id: 'r-parent', result: null, spec: '# Role: write\nOwn' },
            { id: 't-child-chat', task_title: 'odd-flow: main', status: 'dispatched', created_at: started, completed_at: null, created_by_terminal_handle: 'term-parent', run_id: 'r-parent', result: null, spec: '# odd-flow: main\nChild chat' },
            { id: 't-child-wt', task_title: 'Child worktree main', status: 'dispatched', created_at: started, completed_at: null, created_by_terminal_handle: 'term-parent', run_id: 'r-parent', result: null, spec: '# odd-flow: main\nChild wt' },
            { id: 't-gc-chat', task_title: 'Grandchild from chat', status: 'dispatched', created_at: started, completed_at: null, created_by_terminal_handle: 'structworker_child', run_id: 'r-parent', result: null, spec: '# Role: write\nGC chat' },
            { id: 't-gc-wt', task_title: 'Grandchild from worktree', status: 'dispatched', created_at: started, completed_at: null, created_by_terminal_handle: 'term-child-wt', run_id: 'r-parent', result: null, spec: '# Role: write\nGC wt' },
            { id: 't-gc-open', task_title: 'Grandchild from open coord', status: 'dispatched', created_at: started, completed_at: null, created_by_terminal_handle: 'term-other-coord', run_id: 'r-parent', result: null, spec: '# Role: write\nGC open' }
          ]
        })
      }
      return cliOk({ scope: { run: 'r-parent', source: 'flag' }, workers: allWorkers })
    }
  }, {
    'agents.list': { agents: [parentCoord, otherOpenCoord, childChatCoord] },
    'workspace.readContext': { workspaceId: 'focus', branch: 'main', displayName: 'Main', terminals: [{ id: 'term-parent' }, { id: 'term-other-coord' }] },
    'workspace.list': {
      workspaces: [{ id: 'focus', kind: 'worktree', name: 'Main', path: root, branch: 'main', hostId: 'local' }],
      truncated: false
    }
  })
  try {
    const state = await worker.request('state')
    assert.deepEqual(state.dashboards?.['term-parent'].attention, [
      { label: 'Own worker — codex/gpt', since: startedAt }
    ])
    assert.deepEqual(state.dashboards?.['chat:claude:sid-child-chat'].attention, [
      { label: 'Grandchild from chat — codex/gpt', since: startedAt }
    ])
  } finally {
    await worker.deactivate()
  }
})
