import { assert, test } from 'orca/testing'
import { attentionItems, workerRows } from '../dashboard'
import type { Agent, Dashboard, State } from '../protocol'
import { render, type RenderUi } from './render'

const started = Date.UTC(2026, 10, 25, 15, 56)
const now = started + 120_000

function ui(overrides: Partial<RenderUi> = {}): RenderUi {
  return {
    pending: false,
    feedback: null,
    error: null,
    now,
    ...overrides
  }
}

function dashboardFixture(overrides: Partial<Dashboard> = {}, state: Agent['state'] = 'working'): State {
  return {
    script: { path: '/installed/profile.py', source: 'setting' },
    profiles: {
      path: null,
      default: 'team',
      profiles: [
        {
          name: 'team',
          default: true,
          mode: 'organic',
          roles: {
            explore: { agent: 'codex', model: 'gpt-6-luna', effort: 'medium' },
            write: { agent: 'codex', model: 'gpt-6.2-sol', effort: 'medium' },
            verify: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            review: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            refute: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' }
          }
        },
        {
          name: 'solo',
          default: false,
          mode: 'full-delegation',
          roles: {}
        }
      ]
    },
    agents: [
      {
        terminalId: 'coordinator',
        title: 'Coordinator',
        agent: 'codex',
        sessionId: 'session',
        state,
        stateStartedAt: started,
        odd: {
          profile: 'team',
          source: 'file default',
          session_key: 'CODEX_THREAD_ID',
          agent: 'codex',
          mode: 'organic',
          mode_source: 'profile team',
          rules: 'references/mode-organic.md',
          roles: {
            explore: { agent: 'codex', model: 'gpt-6-luna', effort: 'medium' },
            write: { agent: 'codex', model: 'gpt-6.2-sol', effort: 'medium' },
            verify: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            review: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            refute: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' }
          },
          orca_terminal: null
        }
      }
    ],
    dashboards: {
      coordinator: {
        key: 'coordinator',
        attention: [],
        feature: null,
        errors: {},
        ...overrides
      }
    }
  }
}

test('renders loading, state request failure messages, and icon-only refresh button', () => {
  const loading = render(null, ui())
  assert.match(loading, /Loading workspace state…/)
  assert.match(loading, /<button[^>]*class="btn-refresh"[^>]*aria-label="Refresh"[^>]*title="Refresh"[^>]*><svg/)
  assert.ok(!/>Refresh<\/button>/.test(loading), 'refresh button must not show a text label')

  const failed = render(null, ui({ error: 'worker offline' }))
  assert.match(failed, /Could not load workspace state: worker offline/)
  assert.match(failed, /data-tone="danger"/)
})

test('renders focused agents, collapsed source line, empty state, and per-row/script/profile errors', () => {
  const emptyHtml = render(
    { script: { path: '/p.py', source: 'setting' }, profiles: null, agents: [] },
    ui()
  )
  assert.match(emptyHtml, /No agents in the focused workspace/)

  const state: State = {
    script: { error: 'No installed profile.py was found. Set profileScript in Orca Settings.' },
    profiles: 'profile.py list failed: boom',
    agents: [
      {
        terminalId: 'one',
        title: 'Runner',
        agent: 'codex',
        state: 'working',
        sessionId: 'sid',
        odd: {
          profile: 'team',
          source: 'session (CODEX_THREAD_ID)',
          mode: 'full-delegation',
          mode_source: 'profile team',
          session_key: 'CODEX_THREAD_ID',
          agent: 'codex',
          orca_terminal: null,
          roles: {
            explore: { agent: 'codex', model: 'gpt-6-luna', effort: 'medium' },
            write: { agent: 'codex', model: 'gpt-6.2-sol', effort: 'medium' },
            verify: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            review: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            refute: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' }
          },
          rules: 'references/mode-full-delegation.md'
        }
      },
      {
        terminalId: 'two',
        title: 'Other runner',
        agent: 'claude',
        state: 'waiting',
        sessionId: null,
        odd: null,
        reason: 'No session ID reported.'
      },
      {
        terminalId: 'three',
        title: 'Broken',
        agent: 'pi',
        state: 'done',
        sessionId: 's3',
        odd: 'profile.py show failed: boom'
      }
    ]
  }
  const htmlOne = render(state, ui({ selectedSession: 'one' }))
  const htmlTwo = render(state, ui({ selectedSession: 'two' }))
  const htmlThree = render(state, ui({ selectedSession: 'three' }))
  assert.ok(!/settings\/profile\.py/.test(htmlOne), 'settings profile.py path must not be shown')
  assert.match(htmlOne, /No installed profile\.py.*profileScript/)
  assert.match(htmlOne, /list failed: boom/)
  assert.match(htmlThree, /show failed: boom/)
  assert.match(htmlTwo, /No session ID reported\./)
  assert.match(htmlOne, /Profile: Session choice · Mode: Profile setting/)
  assert.match(htmlOne, /badge-accent[^>]*>working</)
  assert.match(htmlOne, /badge-neutral[^>]*>codex</)
})

test('shows the upgrade instructions without disabling Mode or Reset to defaults', () => {
  const path = '/installed/profile.py'
  const upgrade = `odd-flow 0.3.0 or newer is required (found ${path}). Update the odd-flow plugin, or set profileScript to a newer profile.py.`
  const html = render(
    {
      script: { path, source: 'Claude cache' },
      profiles: upgrade,
      agents: [{ terminalId: 'a', title: 'Alpha', agent: 'claude', state: 'working', sessionId: 's', odd: upgrade }]
    },
    ui()
  )
  assert.match(html, new RegExp(upgrade.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')))
  assert.match(html, /<select[^>]*disabled/)
  assert.ok(!/data-action="sessionMode"[^>]*disabled/.test(html), 'mode buttons should stay enabled')
  assert.ok(!/data-action="clear"[^>]*disabled/.test(html), 'reset button should stay enabled')
})

test('renders worker fallback rows without controls', () => {
  const workerOnly = render(
    {
      script: { path: '/settings/profile.py', source: 'profileScript setting' },
      profiles: null,
      agents: [
        {
          terminalId: 'one',
          title: 'Generic terminal title',
          agent: 'claude',
          state: 'working',
          sessionId: 'sid',
          task: { title: 'T5 verify: panel session switching' },
          isWorker: true,
          odd: null,
          reason: 'Dispatched worker.'
        }
      ]
    },
    ui()
  )
  assert.match(workerOnly, /T5 verify: panel session switching — claude — working/)
  assert.ok(!/<select/.test(workerOnly), 'worker-only view must not show a select')
  assert.ok(!/Reset to defaults/.test(workerOnly), 'worker-only view must not show the reset button')

  const workerCheckError = 'Could not check dispatched workers: Orca executable not found.'
  const withError = render(
    {
      script: { path: '/settings/profile.py', source: 'profileScript setting' },
      profiles: null,
      workerCheckError,
      agents: [
        {
          terminalId: 'one',
          title: 'First',
          agent: 'claude',
          state: 'working',
          sessionId: 's1',
          odd: null,
          reason: 'Worker check unavailable.'
        }
      ]
    },
    ui()
  )
  assert.match(withError, /Could not check dispatched workers: Orca executable not found\./)
  assert.match(withError, /First — claude — working/)
  assert.ok(!/<select/.test(withError), 'failed worker check view must not show a select')
})

test('renders a dispatched chat main session card with title and enabled controls while keeping a chat role worker in fallback', () => {
  const base = dashboardFixture()
  const odd = base.agents[0].odd
  assert.ok(odd && typeof odd === 'object')
  const chatMainHtml = render(
    {
      script: base.script,
      profiles: base.profiles,
      agents: [
        {
          terminalId: null,
          title: null,
          agent: 'claude',
          state: 'working',
          sessionId: 'chat-main-sid',
          task: { title: 'Investigate dispatched chat session' },
          odd
        }
      ]
    },
    ui()
  )
  assert.match(chatMainHtml, /<h4>Session<\/h4>/)
  assert.match(chatMainHtml, /class="session-title">Investigate dispatched chat session<\/strong>/)
  assert.match(chatMainHtml, /<select[^>]*data-action="use"/)
  assert.ok(!/<select[^>]*data-action="use"[^>]*disabled/.test(chatMainHtml), 'profile select should be enabled')
  assert.ok(!/data-action="sessionMode"[^>]*disabled/.test(chatMainHtml), 'mode buttons should be enabled')
  assert.ok(!/data-action="clear"[^>]*disabled/.test(chatMainHtml), 'reset button should be enabled')

  const chatWorkerHtml = render(
    {
      script: base.script,
      profiles: base.profiles,
      agents: [
        {
          terminalId: null,
          title: null,
          agent: 'claude',
          state: 'working',
          sessionId: 'chat-worker-sid',
          task: { title: 'Explore widget layout' },
          isWorker: true,
          odd: null,
          reason: 'Dispatched worker.'
        }
      ]
    },
    ui()
  )
  assert.match(chatWorkerHtml, /class="worker-fallback">Explore widget layout — claude — working<\/div>/)
  assert.ok(!/<h4>Session<\/h4>/.test(chatWorkerHtml), 'chat role worker must not render a session card')
  assert.ok(!/<select/.test(chatWorkerHtml), 'chat role worker must not render controls')
})

test('renders the attention callout only when needed', () => {
  const clean = render(dashboardFixture(), ui())
  assert.ok(!/class="callout"/.test(clean), 'clean state must not show a callout')

  const alerted = render(
    dashboardFixture(
      {
        attention: [
          { label: 'This session is blocked', since: started },
          { label: 'Review task — claude/opus', since: started + 60_000 }
        ]
      },
      'blocked'
    ),
    ui()
  )
  assert.match(alerted, /class="callout"/)
  assert.match(alerted, /Needs you/)
  assert.match(alerted, /This session is blocked · <span[^>]*>2m<\/span>/)
  assert.match(alerted, /Review task — claude\/opus · <span[^>]*>1m<\/span>/)
})

test('shows the session state badges (waiting/done -> waiting for you, blocked -> needs you), trimmed role routes, segmented mode with tooltips, source line, and feedback', () => {
  const waitingHtml = render(dashboardFixture({}, 'waiting'), ui({ feedback: { row: 'coordinator:codex:session', text: 'Profile switched.', failed: false } }))
  assert.match(waitingHtml, /<div class="row-inline"><span class="bd badge-neutral">codex<\/span><span class="bd badge-neutral">waiting for you<\/span><span class="mu"[^>]*>2m<\/span><\/div>/)
  assert.match(waitingHtml, /badge-neutral[^>]*>waiting for you</)
  assert.match(waitingHtml, /2m/)
  assert.match(waitingHtml, /explore → codex · gpt-6-luna · medium/)
  assert.match(waitingHtml, /write → codex · gpt-6\.2-sol · medium/)
  assert.match(waitingHtml, /verify → claude · claude-opus-5-5 · high/)
  assert.match(waitingHtml, /2 more roles/)
  assert.match(waitingHtml, /Profile: Default profile · Mode: Profile setting/)
  assert.match(waitingHtml, /class="seg-btn active"[^>]*data-mode="organic"/)
  assert.ok(!/class="seg-btn active"[^>]*data-mode="full-delegation"/.test(waitingHtml), 'full-delegation button must not be active')
  assert.match(waitingHtml, /<select[^>]*title="Applies to the next worker launch"/)
  assert.match(waitingHtml, /class="seg"[^>]*title="Reaches the agent on its next prompt"/)
  assert.match(waitingHtml, /data-action="clear"[^>]*title="Removes this session&#39;s profile and mode choice"/)
  assert.match(waitingHtml, /Reset to defaults/)
  assert.ok(!/The default profile and its mode apply again/.test(waitingHtml), 'profile help text must not render inline')
  assert.ok(!/drops the session mode override/.test(waitingHtml), 'reset help text must not render inline')
  assert.ok(!/A mode switch reaches the agent on its next prompt/.test(waitingHtml), 'mode help text must not render inline')
  assert.match(waitingHtml, /Profile switched\./)

  const doneHtml = render(dashboardFixture({}, 'done'), ui())
  assert.match(doneHtml, /badge-neutral[^>]*>waiting for you</)
  assert.ok(!/badge-success[^>]*>done</.test(doneHtml), 'done state must not show a success done badge')

  const blockedHtml = render(dashboardFixture({}, 'blocked'), ui())
  assert.match(blockedHtml, /badge-warning[^>]*>needs you</)
})

test('disables all controls while pending', () => {
  const html = render(dashboardFixture(), ui({ pending: true }))
  assert.match(html, /class="btn-refresh"[^>]*disabled/)
  assert.match(html, /<select[^>]*disabled/)
  assert.match(html, /data-mode="organic"[^>]*disabled/)
  assert.match(html, /data-mode="full-delegation"[^>]*disabled/)
  assert.match(html, /data-action="clear"[^>]*disabled/)
})

test('renders feature tasks with progress bar and folded done tasks', () => {
  const html = render(
    dashboardFixture({
      feature: {
        title: 'Build a dashboard',
        path: 'odd/tasks/dashboard.md',
        branch: 'feat/dashboard',
        tasks: [
          { id: 'T1', status: 'done', work: 'Land the data layer' },
          { id: 'T2', status: 'in_progress', work: 'Build the panel' },
          { id: 'T3', status: 'blocked', work: 'Verify with approval' },
          { id: 'T4', status: 'pending', work: 'Update the guide' }
        ]
      }
    }),
    ui()
  )
  assert.match(html, /Feature tasks/)
  assert.match(html, /Build a dashboard/)
  assert.match(html, /odd\/tasks\/dashboard\.md · feat\/dashboard/)
  assert.match(html, /style="width:25%"/)
  assert.match(html, /1 of 4 done · 1 working · 1 blocked · 1 pending/)
  assert.match(html, /badge-danger[^>]*>blocked</)
  assert.match(html, /badge-accent[^>]*>working</)
  assert.match(html, /1 done/)
  assert.match(html, /Land the data layer/)
})

test('lists a waiting worker but not working or done workers in Needs you', () => {
  const states = ['waiting', 'working', 'done'] as const
  const { workers } = workerRows({
    dispatches: states.map((state) => ({ dispatchId: state, taskId: state, state: 'running', terminal: state, workspace: 'workspace' })),
    tasks: states.map((state) => ({
      id: state, task_title: `Worker ${state}`, status: 'dispatched', created_at: new Date(started).toISOString(),
      completed_at: null, created_by_terminal_handle: 'coordinator', run_id: null, result: null
    })),
    agents: states.map((state) => ({
      state, terminalId: state, title: null, agent: null, sessionId: null, stateStartedAt: now - 5000
    })),
    coordinator: 'coordinator',
    runs: [],
    hidden: { runs: new Set() }
  })
  const state = dashboardFixture()
  state.dashboards!.coordinator.attention = attentionItems(state.agents[0], workers)

  const html = render(state, ui())
  assert.match(html, /Needs you<\/div><button type="button" class="callout-item callout-link" data-action="focusTerminal" data-terminal="waiting"[^>]*>Worker waiting · <span[^>]*>5s<\/span><\/button><\/div>/)
  assert.ok(!/Worker working/.test(html), 'working worker must not be listed')
  assert.ok(!/Worker done/.test(html), 'done worker must not be listed')
})

test('renders Needs you for a waiting worker without Current work, Workers, or Git summary', () => {
  const { workers } = workerRows({
    dispatches: [{ dispatchId: 'w1', taskId: 'w1', state: 'running', terminal: 'w1', workspace: 'workspace' }],
    tasks: [{
      id: 'w1', task_title: 'Worker waiting', status: 'dispatched', created_at: new Date(started).toISOString(),
      completed_at: null, created_by_terminal_handle: 'coordinator', run_id: null, result: null
    }],
    agents: [{ state: 'waiting', terminalId: 'w1', title: null, agent: null, sessionId: null, stateStartedAt: now - 5000 }],
    coordinator: 'coordinator',
    runs: [],
    hidden: { runs: new Set() }
  })
  const state = dashboardFixture()
  state.dashboards!.coordinator.attention = attentionItems(state.agents[0], workers)
  const html = render(state, ui())
  assert.match(html, /Needs you<\/div><button type="button" class="callout-item callout-link" data-action="focusTerminal" data-terminal="w1"[^>]*>Worker waiting · <span[^>]*>5s<\/span><\/button><\/div>/)
  assert.ok(!/<h4>Feature tasks<\/h4>/.test(html), 'empty space must be left when there is no feature document')
  assert.ok(!/Current work/.test(html), 'panel must not render a Current work section')
  assert.ok(!/Workers/.test(html), 'panel must not render a Workers section')
  assert.ok(!/git-line|changed file|No feature document/.test(html), 'panel must not render a Git line or No feature document placeholder')
})

test('shows section errors without hiding other sections', () => {
  const html = render(
    dashboardFixture({
      attention: [{ label: 'Worker blocked', since: started }],
      errors: {
        feature: 'Could not read feature documents.'
      }
    }),
    ui()
  )
  assert.match(html, /Needs you<\/div><div class="callout-item">Worker blocked/)
  assert.match(html, /<h4>Session<\/h4>/)
  assert.match(html, /data-tone="danger">Could not read feature documents\.</)
})

test('renders a dispatch read error in the Needs you area and nothing when reads succeed', () => {
  const error = 'Could not load all Orca work for this session; Needs you may be incomplete: task-list: boom'
  const failed = render(dashboardFixture({ errors: { workers: error } }), ui())
  const sessionHeading = failed.indexOf('<h4>Session</h4>')
  assert.ok(sessionHeading > 0, 'session card should render')
  assert.match(
    failed.slice(0, sessionHeading),
    /<div class="callout" role="alert"><div class="callout-title">⚠ Needs you<\/div><div class="error-text" data-tone="danger">Could not load all Orca work for this session; Needs you may be incomplete: task-list: boom<\/div><\/div>/
  )

  const clean = render(dashboardFixture({ errors: {} }), ui())
  assert.ok(!/class="callout"/.test(clean), 'successful read without attention must not render Needs you')
  assert.ok(!/Needs you may be incomplete/.test(clean), 'successful read must not render dispatch error')
})

test('escapes untrusted strings from State before inserting into HTML', () => {
  const xss = '<img src=x onerror="alert(1)">'
  const html = render(
    dashboardFixture({
      attention: [{ label: xss, since: started }],
      feature: {
        title: xss,
        path: 'odd/tasks/x.md',
        branch: xss,
        tasks: [{ id: 'T1', status: 'pending', work: xss }]
      }
    }),
    ui({ error: null })
  )
  assert.ok(!/<img src=x/.test(html), 'raw img tag must be escaped')
  assert.match(html, /&lt;img src=x onerror=&quot;alert\(1\)&quot;&gt;/)
})

test('A3: renders a selected disabled option when session profile is missing from profiles list', () => {
  const state = dashboardFixture()
  const odd = state.agents[0].odd
  assert.ok(odd && typeof odd === 'object', 'agent odd status should be an object')
  odd.profile = 'missing<profile>'
  const html = render(state, ui())
  assert.match(
    html,
    /<option value="missing&lt;profile&gt;" selected disabled>missing&lt;profile&gt; \(not found\)<\/option>/
  )
  assert.ok(!/<option value=""[^>]*selected/.test(html), 'empty profile option must not be selected')
  assert.ok(!/<option value="team"[^>]*selected/.test(html), 'team option must not be selected')
})

function multiSessionState(): State {
  return {
    script: { path: '/installed/profile.py', source: 'setting' },
    profiles: {
      path: null,
      default: 'team',
      profiles: [{ name: 'team', default: true, mode: 'organic', roles: {} }]
    },
    agents: [
      {
        terminalId: 't1',
        title: 'Alpha',
        agent: 'claude',
        sessionId: 's1',
        state: 'waiting',
        stateStartedAt: started + 90_000,
        odd: {
          profile: 'team',
          source: 'file default',
          session_key: 'CLAUDE_CODE_SESSION_ID',
          agent: 'claude',
          mode: 'organic',
          mode_source: 'profile team',
          rules: 'references/mode-organic.md',
          roles: {
            explore: { agent: 'codex', model: 'gpt-6-luna', effort: 'medium' },
            write: { agent: 'codex', model: 'gpt-6.2-sol', effort: 'medium' },
            verify: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            review: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            refute: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' }
          },
          orca_terminal: null
        }
      },
      {
        terminalId: 't2',
        title: 'Beta',
        agent: 'codex',
        sessionId: 's2',
        state: 'working',
        stateStartedAt: started + 30_000,
        odd: {
          profile: 'team',
          source: 'file default',
          session_key: 'CODEX_THREAD_ID',
          agent: 'codex',
          mode: 'full-delegation',
          mode_source: 'profile team',
          rules: 'references/mode-full-delegation.md',
          roles: {
            explore: { agent: 'codex', model: 'gpt-6-luna', effort: 'medium' },
            write: { agent: 'codex', model: 'gpt-6.2-sol', effort: 'medium' },
            verify: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            review: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            refute: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' }
          },
          orca_terminal: null
        }
      },
      {
        terminalId: 't3',
        title: 'Gamma',
        agent: 'codex',
        sessionId: 's3',
        state: 'working',
        stateStartedAt: started + 60_000,
        odd: {
          profile: 'team',
          source: 'file default',
          session_key: 'CODEX_THREAD_ID',
          agent: 'codex',
          mode: 'organic',
          mode_source: 'profile team',
          rules: 'references/mode-organic.md',
          roles: {
            explore: { agent: 'codex', model: 'gpt-6-luna', effort: 'medium' },
            write: { agent: 'codex', model: 'gpt-6.2-sol', effort: 'medium' },
            verify: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            review: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
            refute: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' }
          },
          orca_terminal: null
        }
      }
    ],
    dashboards: {
      t1: {
        key: 't1',
        attention: [{ label: 'Session one blocked', since: started }],
        feature: { title: 'Feature Alpha', path: 'odd/tasks/a.md', branch: 'feat/a', tasks: [] },
        errors: {}
      },
      t2: {
        key: 't2',
        attention: [{ label: 'Worker Beta needs you', since: started + 10_000 }],
        feature: { title: 'Feature Beta', path: 'odd/tasks/b.md', branch: 'feat/b', tasks: [] },
        errors: {}
      },
      t3: {
        key: 't3',
        attention: [],
        feature: { title: 'Feature Gamma', path: 'odd/tasks/g.md', branch: 'feat/g', tasks: [] },
        errors: {}
      }
    }
  }
}

test('S15: single-session hides the selector and multi-session shows it with Follow active session first', () => {
  const single = render(dashboardFixture(), ui())
  assert.ok(!/data-action="selectSession"/.test(single), 'single session must hide session selector')

  const multi = render(multiSessionState(), ui())
  assert.match(multi, /<select[^>]*data-action="selectSession"/)
  assert.match(multi, /<option value="" selected>Follow active session<\/option>/)
  assert.match(multi, /<option value="t1">Alpha · claude · waiting<\/option>/)
  assert.match(multi, /<option value="t2">Beta · codex · working<\/option>/)
  assert.match(multi, /<option value="t3">Gamma · codex · working<\/option>/)
})

test('S15: follow selection from State picks newest working, else newest stateStartedAt, else first row', () => {
  const workingHtml = render(multiSessionState(), ui())
  assert.match(workingHtml, /class="session-title">Gamma<\/strong>/)

  const noWorking = multiSessionState()
  noWorking.agents[1].state = 'waiting'
  noWorking.agents[2].state = 'done'
  const newestHtml = render(noWorking, ui())
  assert.match(newestHtml, /class="session-title">Alpha<\/strong>/)

  const noTimes = multiSessionState()
  for (const agent of noTimes.agents) {
    agent.state = 'waiting'
    delete agent.stateStartedAt
  }
  const firstHtml = render(noTimes, ui())
  assert.match(firstHtml, /class="session-title">Alpha<\/strong>/)
})

test('S15: renders only the chosen session content while keeping attention for all sessions', () => {
  const html = render(multiSessionState(), ui())
  assert.match(html, /class="session-title">Gamma<\/strong>/)
  assert.match(html, /Feature Gamma/)

  assert.ok(!/class="session-title">Alpha<\/strong>/.test(html), 'Alpha session title must be hidden')
  assert.ok(!/class="session-title">Beta<\/strong>/.test(html), 'Beta session title must be hidden')
  assert.ok(!/Feature Alpha/.test(html), 'Alpha feature must be hidden')
  assert.ok(!/Feature Beta/.test(html), 'Beta feature must be hidden')

  assert.match(html, /class="callout"/)
  assert.match(html, /Alpha: Session one blocked/)
  assert.match(html, /Beta: Worker Beta needs you/)
})

test('renders Needs you and Feature tasks for a chat row from state.dashboards[key]', () => {
  const base = dashboardFixture()
  const odd = base.agents[0].odd
  assert.ok(odd && typeof odd === 'object')
  const html = render(
    {
      script: base.script,
      profiles: base.profiles,
      agents: [
        {
          terminalId: null,
          title: null,
          agent: 'claude',
          state: 'working',
          sessionId: 'chat-sid',
          task: { title: 'odd-flow: main' },
          odd
        }
      ],
      dashboards: {
        'chat:claude:chat-sid': {
          key: 'chat:claude:chat-sid',
          attention: [{ label: 'Review diff — codex', since: started }],
          feature: {
            title: 'Chat feature',
            path: 'odd/tasks/chat.md',
            branch: 'feat/chat',
            tasks: [{ id: '1', status: 'in_progress', work: 'Implement chat dashboard' }]
          },
          errors: {}
        }
      }
    },
    ui()
  )
  assert.match(html, /class="callout"/)
  assert.match(html, /Review diff — codex/)
  assert.match(html, /<h4>Feature tasks<\/h4>/)
  assert.match(html, /Chat feature/)
  assert.match(html, /odd\/tasks\/chat\.md · feat\/chat/)
})

test('renders clickable focusTerminal buttons only for Needs you items with a terminalId', () => {
  const single = render(
    dashboardFixture({
      attention: [
        { label: 'This session is blocked', since: started },
        { label: 'Terminal worker — codex', since: started, terminalId: 'term<"1">' } as never,
        { label: 'Chat worker — claude', since: started }
      ]
    }, 'blocked'),
    ui()
  )
  assert.match(
    single,
    /<button type="button" class="callout-item callout-link" data-action="focusTerminal" data-terminal="term&lt;&quot;1&quot;&gt;"[^>]*aria-label="[^"]*worker terminal[^"]*"[^>]*title="[^"]+"[^>]*>Terminal worker — codex · <span[^>]*>2m<\/span><\/button>/i
  )
  assert.match(single, /<div class="callout-item">This session is blocked · <span[^>]*>2m<\/span><\/div>/)
  assert.match(single, /<div class="callout-item">Chat worker — claude · <span[^>]*>2m<\/span><\/div>/)

  const multi = multiSessionState()
  multi.dashboards!.t1.attention = [
    { label: 'Session one blocked', since: started },
    { label: 'Waiting worker — codex', since: started, terminalId: 'term-w1' } as never
  ]
  const multiHtml = render(multi, ui())
  assert.match(
    multiHtml,
    /<button type="button" class="callout-item callout-link" data-action="selectSession" data-session="t1">Alpha: Session one blocked · <span[^>]*>2m<\/span><\/button>/
  )
  assert.match(
    multiHtml,
    /<button type="button" class="callout-item callout-link" data-action="focusTerminal" data-terminal="term-w1"[^>]*aria-label="[^"]*worker terminal[^"]*"[^>]*title="[^"]+"[^>]*>Alpha: Waiting worker — codex · <span[^>]*>2m<\/span><\/button>/i
  )
})

test('maps every profile and mode source label accurately and preserves unknown raw strings', () => {
  const cases = [
    {
      profile: 'team',
      source: 'session (CODEX_THREAD_ID)',
      mode_source: 'session (CODEX_THREAD_ID)',
      expected: 'Profile: Session choice · Mode: Session choice'
    },
    {
      profile: 'team',
      source: 'env ODD_PROFILE',
      mode_source: 'env ODD_ORCHESTRATOR_MODE',
      expected: 'Profile: Environment override · Mode: Environment override'
    },
    {
      profile: 'team',
      source: 'file default',
      mode_source: 'profile team',
      expected: 'Profile: Default profile · Mode: Profile setting'
    },
    {
      profile: null,
      source: 'none',
      mode_source: 'default',
      expected: 'Profile: Built-in defaults · Mode: Built-in defaults'
    },
    {
      profile: null,
      source: 'file default',
      mode_source: 'default',
      expected: 'Profile: Built-in defaults · Mode: Built-in defaults'
    },
    {
      profile: 'team',
      source: 'env',
      mode_source: 'env',
      expected: 'Profile: env · Mode: env'
    },
    {
      profile: 'team',
      source: 'custom <src>',
      mode_source: 'other <mode>',
      expected: 'Profile: custom &lt;src&gt; · Mode: other &lt;mode&gt;'
    }
  ]

  for (const c of cases) {
    const state = dashboardFixture()
    const odd = state.agents[0].odd
    assert.ok(odd && typeof odd === 'object')
    odd.profile = c.profile
    odd.source = c.source
    odd.mode_source = c.mode_source
    const html = render(state, ui())
    const escapedExpected = c.expected.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
    assert.match(html, new RegExp(`<[^>]+>${escapedExpected}</`), `missing ${c.expected} in:\n${html}`)
  }
})

test('renders resolved current.roles including omitted base roles when profile is null, plus review-* overrides and fallbacks', () => {
  const nullProfile = dashboardFixture()
  const nullOdd = nullProfile.agents[0].odd
  assert.ok(nullOdd && typeof nullOdd === 'object')
  nullOdd.profile = null
  nullOdd.source = 'none'
  nullOdd.mode_source = 'default'
  nullOdd.agent = 'claude'
  nullOdd.roles = {
    explore: { agent: 'claude', model: null, effort: null },
    write: { agent: 'claude', model: null, effort: null },
    verify: { agent: 'claude', model: null, effort: null },
    review: { agent: 'claude', model: null, effort: null },
    refute: { agent: 'claude', model: null, effort: null }
  }
  const nullHtml = render(nullProfile, ui())
  assert.match(nullHtml, /<div class="role-line">explore → claude<\/div>/)
  assert.match(nullHtml, /<div class="role-line">write → claude<\/div>/)
  assert.match(nullHtml, /<div class="role-line">verify → claude<\/div>/)
  assert.match(nullHtml, /2 more roles/)
  assert.match(nullHtml, /<div class="role-line">review → claude<\/div>/)
  assert.match(nullHtml, /<div class="role-line">refute → claude<\/div>/)
  assert.match(nullHtml, /Profile: Built-in defaults · Mode: Built-in defaults/)

  const state = dashboardFixture()
  const odd = state.agents[0].odd
  assert.ok(odd && typeof odd === 'object')
  odd.agent = 'claude'
  odd.roles = {
    explore: { agent: 'claude', model: null, effort: null },
    write: {
      agent: 'codex',
      model: 'gpt-6.2-sol',
      effort: 'medium',
      fallback: { agent: null, model: 'gpt-6.3-astra', effort: 'high', usable: true } as never
    },
    verify: {
      agent: 'claude',
      model: 'claude-opus-5-5',
      effort: 'high',
      fallback: { agent: 'codex', model: 'gpt-6.2-sol', effort: 'medium', usable: false, reason: 'matches writer (codex / gpt-6.2-sol); independent role cannot use it' } as never
    },
    review: { agent: 'codex', model: 'gpt-6.3-astra', effort: 'high' },
    refute: { agent: 'claude', model: 'claude-opus-5-5', effort: 'high' },
    advise: { agent: 'claude', model: 'claude-fable-5-2', effort: 'high' }
  }
  const profiles = typeof state.profiles === 'object' && state.profiles !== null ? state.profiles.profiles : []
  profiles[0].roles = {
    write: { agent: 'ignored-raw', model: 'ignored-model', effort: 'low' },
    'review-risk': {
      agent: null,
      model: 'o3',
      effort: 'high',
      fallback: { agent: null, model: 'gpt-6-luna', effort: null } as never
    },
    'review-readability': {
      agent: 'codex',
      model: null,
      effort: null,
      fallback: { agent: 'antigravity', model: 'gemini-4-hydrogen', effort: 'low' } as never
    }
  }

  const html = render(state, ui())
  assert.match(html, /<div class="role-line">explore → claude<\/div>/)
  assert.match(
    html,
    /<div class="role-line">write → codex · gpt-6\.2-sol · medium<span class="mu"> · fallback → codex · gpt-6\.3-astra · high<\/span><\/div>/
  )
  assert.match(
    html,
    /<div class="role-line">verify → claude · claude-opus-5-5 · high<span class="mu"> · fallback unusable: matches writer \(codex \/ gpt-6\.2-sol\); independent role cannot use it<\/span><\/div>/
  )
  assert.ok(!/ignored-raw/.test(html), 'primary roles must come from current.roles, not raw profile.roles')
  assert.match(html, /5 more roles/)
  assert.match(html, /<div class="role-line">advise → claude · claude-fable-5-2 · high<\/div>/)
  assert.match(
    html,
    /<div class="role-line">review-risk → claude · o3 · high<span class="mu"> · fallback → claude · gpt-6-luna<\/span><\/div>/
  )
  assert.match(
    html,
    /<div class="role-line">review-readability → codex<span class="mu"> · fallback → antigravity · gemini-4-hydrogen · low<\/span><\/div>/
  )
  const fold = html.match(/<details data-fold="roles:coordinator:codex:session">([\s\S]*?)<\/details>/)?.[1]
  assert.ok(fold, 'expected session roles fold')
  const foldLines = [
    '<div class="role-line">review → codex · gpt-6.3-astra · high</div>',
    '<div class="role-line">refute → claude · claude-opus-5-5 · high</div>',
    '<div class="role-line">advise → claude · claude-fable-5-2 · high</div>',
    '<div class="role-line">review-risk → claude · o3 · high<span class="mu"> · fallback → claude · gpt-6-luna</span></div>',
    '<div class="role-line">review-readability → codex<span class="mu"> · fallback → antigravity · gemini-4-hydrogen · low</span></div>'
  ]
  const indices = foldLines.map((line) => fold.indexOf(line))
  assert.ok(indices.every((idx) => idx !== -1), `expected all base and override roles inside roles fold:\n${fold}`)
  for (let i = 1; i < indices.length; i++) {
    assert.ok(indices[i - 1] < indices[i], `expected ${foldLines[i - 1]} before ${foldLines[i]} inside roles fold`)
  }
})

test('escapes hostile values in role routes, fallbacks, and unknown sources', () => {
  const xss = '<script>"\'&'
  const escaped = '&lt;script&gt;&quot;&#39;&amp;'
  const state = dashboardFixture()
  const odd = state.agents[0].odd
  assert.ok(odd && typeof odd === 'object')
  odd.source = 'src' + xss
  odd.mode_source = 'msrc' + xss
  odd.roles = {
    explore: {
      agent: 'ag' + xss,
      model: 'mod' + xss,
      effort: 'eff' + xss,
      fallback: { agent: 'fbag' + xss, model: 'fbmod' + xss, effort: 'fbeff' + xss, usable: true } as never
    },
    verify: {
      agent: 'claude',
      model: 'm',
      effort: 'e',
      fallback: { agent: 'codex', model: 'm2', effort: null, usable: false, reason: 'bad' + xss } as never
    }
  }
  const profiles = typeof state.profiles === 'object' && state.profiles !== null ? state.profiles.profiles : []
  profiles[0].roles = {
    ['review-' + xss]: {
      agent: 'revag' + xss,
      model: 'revmod' + xss,
      effort: 'reveff' + xss
    }
  }
  const html = render(state, ui())
  assert.ok(!html.includes('<script>'), 'raw script tag must not appear')
  assert.ok(html.includes(`Profile: src${escaped} · Mode: msrc${escaped}`))
  assert.ok(html.includes(`explore → ag${escaped} · mod${escaped} · eff${escaped}`))
  assert.ok(html.includes(`fallback → fbag${escaped} · fbmod${escaped} · fbeff${escaped}`))
  assert.ok(html.includes(`fallback unusable: bad${escaped}`))
  assert.ok(html.includes(`review-${escaped} → revag${escaped} · revmod${escaped} · reveff${escaped}`))
})
