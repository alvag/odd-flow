import { attentionItems } from '../dashboard'
import {
  dashboardKey,
  isAgentKind,
  MODES,
  type Agent,
  type Attention,
  type Dashboard,
  type FeatureDoc,
  type FeatureTask,
  type OddState,
  type ProfileList,
  type State
} from '../protocol'

export type Feedback = { row: string; text: string; failed: boolean }

export type RenderUi = {
  pending: boolean
  feedback: Feedback | null
  error: string | null
  now: number
  expanded?: ReadonlySet<string>
  selectedSession?: string | null
  pinnedSession?: string | null
}

export type SessionRef = {
  row: State['agents'][number]
  key: string
}

export function sessionKey(row: State['agents'][number], index: number): string {
  return row.terminalId ?? `${index}:${row.agent}:${row.sessionId}`
}

function sessionTitle(row: State['agents'][number]): string {
  return row.task?.title ?? row.title ?? row.terminalId ?? 'Untitled'
}

export function pickFollowSession(
  sessions: readonly SessionRef[],
  lastWorkingAt?: ReadonlyMap<string, { at: number; seq: number }>
): string | null {
  if (sessions.length === 0) return null
  if (lastWorkingAt && lastWorkingAt.size > 0) {
    let bestKey: string | null = null
    let bestAt = -Infinity
    let bestSeq = -Infinity
    for (const { key } of sessions) {
      const entry = lastWorkingAt.get(key)
      if (!entry) continue
      if (entry.at > bestAt || (entry.at === bestAt && entry.seq > bestSeq)) {
        bestKey = key
        bestAt = entry.at
        bestSeq = entry.seq
      }
    }
    if (bestKey !== null) return bestKey
  }

  const working = sessions.filter(({ row }) => row.state === 'working')
  const pool = working.length > 0 ? working : sessions
  let best = pool[0]
  let bestAt = best.row.stateStartedAt ?? -Infinity
  for (let i = 1; i < pool.length; i++) {
    const at = pool[i].row.stateStartedAt ?? -Infinity
    if (at > bestAt) {
      best = pool[i]
      bestAt = at
    }
  }
  return best.key
}

type Tone = 'neutral' | 'accent' | 'success' | 'warning' | 'danger'

const PRIMARY_ROLES = ['explore', 'write', 'verify'] as const

export function escapeHtml(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

export function elapsed(start: number, end: number): string {
  const seconds = Math.max(0, Math.floor((end - start) / 1000))
  const minutes = Math.floor(seconds / 60)
  const hours = Math.floor(minutes / 60)
  if (hours > 0) return `${hours}h${minutes % 60 ? ` ${minutes % 60}m` : ''}`
  return minutes > 0 ? `${minutes}m` : `${seconds}s`
}

function renderLiveTime(since: number, now: number, className?: string): string {
  const cls = className ? ` class="${className}"` : ''
  return `<span${cls} data-time-since="${since}">${escapeHtml(elapsed(since, now))}</span>`
}

function badge(label: string, tone: Tone): string {
  return `<span class="bd badge-${tone}">${escapeHtml(label)}</span>`
}

function statusTone(status: string, task = false): Tone {
  switch (status) {
    case 'working':
    case 'in_progress':
      return 'accent'
    case 'needs you':
      return 'warning'
    case 'blocked':
      return task ? 'danger' : 'warning'
    case 'done':
    case 'completed':
    case 'succeeded':
      return 'success'
    case 'failed':
    case 'lost':
      return 'danger'
    default:
      return 'neutral'
  }
}

type CalloutItem = Attention & { sessionKey: string; sessionTitle: string }

function renderAttention(items: CalloutItem[], now: number, multiSession: boolean, error?: string): string {
  if (items.length === 0 && !error) return ''
  const lines = items
    .map(({ sessionKey: key, sessionTitle: title, label, since, terminalId }) => {
      const time = since !== null ? ` · ${renderLiveTime(since, now)}` : ''
      const text = multiSession ? `${escapeHtml(title)}: ${escapeHtml(label)}${time}` : `${escapeHtml(label)}${time}`
      if (terminalId) {
        const displayLabel = multiSession ? `${title}: ${label}` : label
        return `<button type="button" class="callout-item callout-link" data-action="focusTerminal" data-terminal="${escapeHtml(terminalId)}" aria-label="${escapeHtml(`Open worker terminal: ${displayLabel}`)}" title="Open worker terminal">${text}</button>`
      }
      if (multiSession) {
        return `<button type="button" class="callout-item callout-link" data-action="selectSession" data-session="${escapeHtml(key)}">${text}</button>`
      }
      return `<div class="callout-item">${text}</div>`
    })
    .join('')
  const errorHtml = error ? `<div class="error-text" data-tone="danger">${escapeHtml(error)}</div>` : ''
  return `<div class="callout" role="alert"><div class="callout-title">⚠ Needs you</div>${lines}${errorHtml}</div>`
}

function renderSessionState(state: Agent['state'], stateStartedAt: number | undefined, now: number): string {
  const time = stateStartedAt != null ? renderLiveTime(stateStartedAt, now, 'mu') : ''
  if (state === 'waiting' || state === 'done') {
    return `${badge('waiting for you', 'neutral')}${time}`
  }
  if (state === 'blocked') {
    return `${badge('needs you', 'warning')}${time}`
  }
  return `${badge(state, statusTone(state))}${time}`
}

function renderRoleLine(role: string, routing: OddState['roles'][string]): string {
  const parts = [routing.agent, routing.model, routing.effort].filter(Boolean).join(' · ')
  let fallbackHtml = ''
  if (routing.fallback) {
    if (routing.fallback.usable === false) {
      fallbackHtml = `<span class="mu"> · fallback unusable: ${escapeHtml(routing.fallback.reason ?? '')}</span>`
    } else {
      const fbAgent = routing.fallback.agent ?? routing.agent
      const fbParts = [fbAgent, routing.fallback.model, routing.fallback.effort].filter(Boolean).join(' · ')
      fallbackHtml = `<span class="mu"> · fallback → ${escapeHtml(fbParts)}</span>`
    }
  }
  return `<div class="role-line">${escapeHtml(role)} → ${escapeHtml(parts)}${fallbackHtml}</div>`
}

function renderRoles(
  current: OddState | null,
  profile: ProfileList['profiles'][number] | undefined,
  id: string,
  expanded?: ReadonlySet<string>
): string {
  if (!current) return ''
  const primary = PRIMARY_ROLES.flatMap((name) => (current.roles[name] ? [[name, current.roles[name]] as const] : []))
  const restBase = Object.entries(current.roles).filter(
    ([name]) => !PRIMARY_ROLES.includes(name as (typeof PRIMARY_ROLES)[number])
  )
  const reviewOverrides = profile
    ? Object.entries(profile.roles)
        .filter(([name]) => name.startsWith('review-') && !Object.prototype.hasOwnProperty.call(current.roles, name))
        .map(
          ([name, entry]) =>
            [
              name,
              {
                agent: entry.agent ?? current.agent,
                model: entry.model,
                effort: entry.effort,
                ...(entry.fallback ? { fallback: entry.fallback } : {})
              }
            ] as const
        )
    : []
  const rest = [...restBase, ...reviewOverrides]
  if (primary.length === 0 && rest.length === 0) return ''
  const primaryHtml = primary.map(([name, routing]) => renderRoleLine(name, routing)).join('')
  if (rest.length === 0) return `<div class="roles-list">${primaryHtml}</div>`
  const key = `roles:${id}`
  const openAttr = expanded?.has(key) ? ' open' : ''
  const restHtml = rest.map(([name, routing]) => renderRoleLine(name, routing)).join('')
  const label = `${rest.length} more ${rest.length === 1 ? 'role' : 'roles'}`
  return `<div class="roles-list">${primaryHtml}<details data-fold="${escapeHtml(key)}"${openAttr}><summary class="fold">${escapeHtml(label)}</summary>${restHtml}</details></div>`
}

function profileSourceLabel(odd: OddState): string {
  if (odd.profile === null || odd.source === 'none') return 'Built-in defaults'
  if (odd.source.startsWith('session')) return 'Session choice'
  if (odd.source.startsWith('env ')) return 'Environment override'
  if (odd.source === 'file default') return 'Default profile'
  return odd.source
}

function modeSourceLabel(modeSource: string): string {
  if (modeSource.startsWith('session')) return 'Session choice'
  if (modeSource.startsWith('env ')) return 'Environment override'
  if (modeSource.startsWith('profile ')) return 'Profile setting'
  if (modeSource === 'default') return 'Built-in defaults'
  return modeSource
}

function sourceSummary(odd: OddState): string {
  return `Profile: ${profileSourceLabel(odd)} · Mode: ${modeSourceLabel(odd.mode_source)}`
}

function renderFeature(feature: FeatureDoc, id: string, expanded?: ReadonlySet<string>): string {
  const { title, path, branch, tasks } = feature
  const done = tasks.filter(({ status }) => status === 'done')
  const working = tasks.filter(({ status }) => status === 'in_progress').length
  const blocked = tasks.filter(({ status }) => status === 'blocked').length
  const pending = tasks.filter(({ status }) => status === 'pending').length
  const pct = tasks.length ? Math.round((done.length / tasks.length) * 100) : 0
  const openTasks = tasks
    .filter(({ status }) => status !== 'done')
    .map((task) => renderTaskLine(task))
    .join('')
  const doneKey = `done:${id}`
  const doneOpen = expanded?.has(doneKey) ? ' open' : ''
  const doneBlock =
    done.length > 0
      ? `<details data-fold="${escapeHtml(doneKey)}"${doneOpen}><summary class="fold">${done.length} done</summary>${done.map(renderTaskLine).join('')}</details>`
      : ''

  return [
    '<h4>Feature tasks</h4>',
    '<div class="cd">',
    `<div class="row"><strong>${escapeHtml(title)}</strong></div>`,
    `<div class="mu truncate">${escapeHtml(path)} · ${escapeHtml(branch)}</div>`,
    `<div class="pg" role="progressbar" aria-label="Feature task progress" aria-valuenow="${pct}" aria-valuemin="0" aria-valuemax="100"><i style="width:${pct}%"></i></div>`,
    `<div class="mu">${done.length} of ${tasks.length} done · ${working} working · ${blocked} blocked · ${pending} pending</div>`,
    openTasks,
    doneBlock,
    '</div>'
  ].join('')
}

function renderTaskLine(task: FeatureTask): string {
  const label = task.status === 'in_progress' ? 'working' : task.status
  const textClass = task.status === 'dropped' ? 't mu' : 't'
  return `<div class="it"><div class="l1">${badge(label, statusTone(task.status, true))}<span class="${textClass}">${escapeHtml(task.id)} · ${escapeHtml(task.work)}</span></div></div>`
}

function renderWorkSection(dashboard: Dashboard, id: string, ui: RenderUi): string {
  const { feature, errors } = dashboard
  if (errors.workspace) return `<div class="mu">${escapeHtml(errors.workspace)}</div>`
  if (!feature && !errors.feature) return ''
  const parts: string[] = []
  if (errors.feature) parts.push(`<div class="error-text" data-tone="danger">${escapeHtml(errors.feature)}</div>`)
  if (feature) parts.push(renderFeature(feature, id, ui.expanded))
  return parts.join('')
}

function renderSessionCard(
  row: State['agents'][number],
  id: string,
  title: string,
  profiles: ProfileList['profiles'],
  target: { agent: string; sessionId: string } | null,
  ui: RenderUi
): string {
  const current = typeof row.odd === 'object' && row.odd !== null ? row.odd : null
  const profile = profiles.find(({ name }) => name === current?.profile)

  let oddInfo = ''
  if (row.odd === null) {
    oddInfo = `<div class="mu">${escapeHtml(row.reason)}</div>`
  } else if (typeof row.odd === 'string') {
    oddInfo = `<div class="error-text" data-tone="danger">${escapeHtml(row.odd)}</div>`
  }

  let controls = ''
  if (isAgentKind(row.agent)) {
    const selectDisabled = ui.pending || !target || profiles.length === 0 ? ' disabled' : ''
    const actionDisabled = ui.pending || !target ? ' disabled' : ''
    const placeholder = `<option value=""${!current?.profile ? ' selected' : ''} disabled>Choose a profile</option>`
    const missingOption =
      current?.profile && !profile
        ? `<option value="${escapeHtml(current.profile)}" selected disabled>${escapeHtml(current.profile)} (not found)</option>`
        : ''
    const options = profiles
      .map(({ name }) => `<option value="${escapeHtml(name)}"${current?.profile === name ? ' selected' : ''}>${escapeHtml(name)}</option>`)
      .join('')
    const modeButtons = MODES.map((mode) => {
      const active = current?.mode === mode ? ' active' : ''
      return `<button type="button" class="seg-btn${active}" data-action="sessionMode" data-row="${escapeHtml(id)}" data-mode="${mode}"${actionDisabled}>${mode}</button>`
    }).join('')
    const sourceLine = current ? `<div class="mu" style="margin-top:6px">${escapeHtml(sourceSummary(current))}</div>` : ''
    const feedbackHtml =
      ui.feedback?.row === id
        ? `<div class="${ui.feedback.failed ? 'error-text' : 'mu'}"${ui.feedback.failed ? ' data-tone="danger"' : ''}>${escapeHtml(ui.feedback.text)}</div>`
        : ''

    controls = [
      `<label class="field-label">Profile<select class="select" data-action="use" data-row="${escapeHtml(id)}" title="Applies to the next worker launch"${selectDisabled}>${placeholder}${missingOption}${options}</select></label>`,
      renderRoles(current, profile, id, ui.expanded),
      '<div class="field-label">Mode</div>',
      `<div class="seg" role="group" aria-label="Mode" title="Reaches the agent on its next prompt">${modeButtons}</div>`,
      sourceLine,
      `<button type="button" class="btn-reset" data-action="clear" data-row="${escapeHtml(id)}" title="Removes this session&#39;s profile and mode choice"${actionDisabled}>Reset to defaults</button>`,
      feedbackHtml
    ].join('')
  }

  return [
    '<h4>Session</h4>',
    '<div class="cd">',
    `<div class="row"><strong class="session-title">${escapeHtml(title)}</strong><div class="row-inline">${badge(row.agent ?? 'unknown', 'neutral')}${renderSessionState(row.state, row.stateStartedAt, ui.now)}</div></div>`,
    oddInfo,
    controls,
    '</div>'
  ].join('')
}

const REFRESH_ICON = '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M13.5 8a5.5 5.5 0 1 1-1.4-3.65"/><path d="M13.5 2.5v2.75h-2.75"/></svg>'

export function render(state: State | null, ui: RenderUi): string {
  const header = `<div class="hdr"><h1>ODD Flow</h1><button type="button" class="btn-refresh" data-action="refresh" aria-label="Refresh" title="Refresh"${ui.pending ? ' disabled' : ''}>${REFRESH_ICON}</button></div>`
  if (ui.error !== null) {
    return `<div class="pn">${header}<div class="error-text" data-tone="danger">Could not load workspace state: ${escapeHtml(ui.error)}</div></div>`
  }
  if (state === null) {
    return `<div class="pn">${header}<div class="mu">Loading workspace state…</div></div>`
  }

  const profiles = typeof state.profiles === 'object' && state.profiles !== null ? state.profiles.profiles : []

  const topErrors = [
    'error' in state.script ? `<div class="error-text" data-tone="danger">${escapeHtml(state.script.error)}</div>` : '',
    typeof state.profiles === 'string' ? `<div class="error-text" data-tone="danger">${escapeHtml(state.profiles)}</div>` : '',
    state.workerCheckError ? `<div class="error-text" data-tone="danger">${escapeHtml(state.workerCheckError)}</div>` : ''
  ].join('')

  if (state.agents.length === 0) {
    return `<div class="pn">${header}${topErrors}<div class="empty-state">No agents in the focused workspace</div></div>`
  }

  if (state.workerCheckError) {
    const fallbacks = state.agents
      .map((row) => `<div class="worker-fallback">${escapeHtml(sessionTitle(row))} — ${escapeHtml(row.agent ?? 'unknown')} — ${escapeHtml(row.state)}</div>`)
      .join('')
    return `<div class="pn">${header}${topErrors}${fallbacks}</div>`
  }

  const indexed = state.agents.map((row, index) => ({
    row,
    index,
    key: sessionKey(row, index),
    id: `${row.terminalId ?? index}:${row.agent}:${row.sessionId}`,
    title: sessionTitle(row)
  }))
  const sessions = indexed.filter(({ row }) => !row.isWorker)

  if (sessions.length === 0) {
    const workerFallbacks = indexed
      .map(({ row, title }) => `<div class="worker-fallback">${escapeHtml(title)} — ${escapeHtml(row.agent ?? 'unknown')} — ${escapeHtml(row.state)}</div>`)
      .join('')
    return `<div class="pn">${header}${topErrors}${workerFallbacks}</div>`
  }

  const multiSession = sessions.length > 1
  const allAttention: CalloutItem[] = sessions.flatMap(({ row, key, title }) => {
    const dashboard = state.dashboards?.[dashboardKey(row)]
    const items = dashboard?.attention ?? attentionItems(row, [])
    return items.map((item) => ({ ...item, sessionKey: key, sessionTitle: title }))
  })

  const selectorHtml = multiSession
    ? [
        '<div class="session-bar"><select class="select session-select" data-action="selectSession" aria-label="Session">',
        `<option value=""${!ui.pinnedSession ? ' selected' : ''}>Follow active session</option>`,
        ...sessions.map(
          ({ row, key, title }) =>
            `<option value="${escapeHtml(key)}"${ui.pinnedSession === key ? ' selected' : ''}>${escapeHtml(title)} · ${escapeHtml(row.agent ?? 'unknown')} · ${escapeHtml(row.state)}</option>`
        ),
        '</select></div>'
      ].join('')
    : ''

  const chosenKey =
    ui.selectedSession && sessions.some(({ key }) => key === ui.selectedSession)
      ? ui.selectedSession
      : pickFollowSession(sessions)
  const chosen = sessions.find(({ key }) => key === chosenKey) ?? sessions[0]
  const dashboard = state.dashboards?.[dashboardKey(chosen.row)]
  const target =
    isAgentKind(chosen.row.agent) && chosen.row.sessionId?.trim() && 'path' in state.script
      ? { agent: chosen.row.agent, sessionId: chosen.row.sessionId }
      : null

  const body = [
    selectorHtml,
    renderAttention(allAttention, ui.now, multiSession, dashboard?.errors.workers),
    renderSessionCard(chosen.row, chosen.id, chosen.title, profiles, target, ui),
    dashboard ? renderWorkSection(dashboard, chosen.id, ui) : ''
  ].join('')

  return `<div class="pn">${header}${topErrors}${body}</div>`
}
