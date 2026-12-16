import type { OrcaFrameApi } from 'orca/frame'
import { isAgentKind, isMode, type AgentKind, type MutationResult, type State } from '../protocol'
import { elapsed, pickFollowSession, render, sessionKey, type Feedback, type SessionRef } from './render'
import { styles } from './styles'

export type FrameHost = Pick<OrcaFrameApi, 'on' | 'plugin'>

export type PanelHandle = {
  settled: () => Promise<void>
  dispose: () => void
}

type Target = { agent: AgentKind; sessionId: string }

export function mountPanel(
  root: HTMLElement,
  host: FrameHost,
  options: { intervalMs?: number } = {}
): PanelHandle {
  let currentState: State | null = null
  let requestError: string | null = null
  let pending = false
  let feedback: Feedback | null = null
  let pinnedSession: string | null = null
  let workingSeq = 0
  const lastWorkingAt = new Map<string, { at: number; seq: number }>()
  const expanded = new Set<string>()

  let activeRequest: AbortController | undefined
  let activeMutation: AbortController | undefined
  let drawDeferred = false
  let selectOpen = false
  let disposed = false
  let inFlight: Promise<void> = Promise.resolve()

  function isControlTag(el: unknown): boolean {
    const tag = (el as { tagName?: string } | null)?.tagName?.toUpperCase()
    return tag === 'SELECT' || tag === 'BUTTON' || tag === 'SUMMARY'
  }

  function isControlFocused(): boolean {
    if (typeof document === 'undefined') return false
    const active = document.activeElement
    if (!active) return false
    if (typeof root.contains === 'function' && !root.contains(active as unknown as Node)) return false
    return isControlTag(active)
  }

  function isInteracting(): boolean {
    return selectOpen || isControlFocused()
  }

  function syncExpanded(): void {
    if (typeof root.querySelectorAll !== 'function') return
    for (const el of root.querySelectorAll('details[data-fold]')) {
      const key = el.getAttribute('data-fold')
      if (!key) continue
      if ((el as HTMLDetailsElement).open) expanded.add(key)
      else expanded.delete(key)
    }
  }

  function updateTimes(): void {
    if (disposed || typeof root.querySelectorAll !== 'function') return
    const now = Date.now()
    for (const el of root.querySelectorAll('[data-time-since]')) {
      const raw = el.getAttribute('data-time-since')
      if (!raw) continue
      const since = Number(raw)
      if (Number.isFinite(since)) {
        el.textContent = elapsed(since, now)
      }
    }
  }

  function getSessions(state: State | null): SessionRef[] {
    if (!state || state.workerCheckError) return []
    const list: SessionRef[] = []
    for (let index = 0; index < state.agents.length; index++) {
      const row = state.agents[index]
      if (!row.isWorker) list.push({ row, key: sessionKey(row, index) })
    }
    return list
  }

  function draw(force = false): void {
    if (disposed) return
    if (!force && isInteracting()) {
      drawDeferred = true
      return
    }
    drawDeferred = false
    syncExpanded()
    const sessions = getSessions(currentState)
    const selectedSession =
      pinnedSession && sessions.some(({ key }) => key === pinnedSession)
        ? pinnedSession
        : pickFollowSession(sessions, lastWorkingAt)
    root.innerHTML = render(currentState, {
      pending,
      feedback,
      error: requestError,
      now: Date.now(),
      expanded,
      selectedSession,
      pinnedSession
    })
  }

  function showState(answer: State): void {
    currentState = answer.error ? null : answer
    requestError = answer.error ?? null
    if (!currentState) return
    const sessions = getSessions(currentState)
    const keys = new Set(sessions.map(({ key }) => key))
    if (pinnedSession !== null && !keys.has(pinnedSession)) {
      pinnedSession = null
    }
    for (const key of lastWorkingAt.keys()) {
      if (!keys.has(key)) lastWorkingAt.delete(key)
    }
    for (const { row, key } of sessions) {
      const at = row.stateStartedAt
      if (row.state === 'working' && at !== undefined && lastWorkingAt.get(key)?.at !== at) {
        lastWorkingAt.set(key, { at, seq: ++workingSeq })
      }
    }
  }

  function rowIdFor(row: State['agents'][number], index: number): string {
    return `${row.terminalId ?? index}:${row.agent}:${row.sessionId}`
  }

  function currentRowId(): string | null {
    const sessions = getSessions(currentState)
    if (!sessions.length || !currentState) return null
    const chosenKey =
      pinnedSession && sessions.some(({ key }) => key === pinnedSession)
        ? pinnedSession
        : pickFollowSession(sessions, lastWorkingAt)
    const chosen = sessions.find(({ key }) => key === chosenKey) ?? sessions[0]
    const index = currentState.agents.indexOf(chosen.row)
    return index >= 0 ? rowIdFor(chosen.row, index) : null
  }

  function targetForRow(rowId: string): Target | null {
    if (!currentState || !('path' in currentState.script)) return null
    for (let index = 0; index < currentState.agents.length; index++) {
      const row = currentState.agents[index]
      if (rowIdFor(row, index) !== rowId) continue
      if (isAgentKind(row.agent) && row.sessionId?.trim()) {
        return { agent: row.agent, sessionId: row.sessionId }
      }
      return null
    }
    return null
  }

  function refresh(forceDraw = false): Promise<void> {
    if (disposed || activeMutation) return inFlight
    activeRequest?.abort()
    const controller = new AbortController()
    activeRequest = controller
    if (currentState === null && requestError === null) {
      draw(forceDraw)
    }

    const run = (async () => {
      try {
        const answer = await host.plugin.request('state', undefined, { signal: controller.signal })
        if (!controller.signal.aborted && !disposed) showState(answer)
      } catch (error) {
        const keepState =
          currentState !== null && (error as { code?: unknown } | null)?.code === 'rate_limited'
        if (!controller.signal.aborted && !disposed && !keepState) {
          currentState = null
          requestError = error instanceof Error ? error.message : String(error)
        }
      } finally {
        if (activeRequest === controller) {
          activeRequest = undefined
          draw(forceDraw)
        }
      }
    })()

    inFlight = run
    return run
  }

  function runAction(task: (signal: AbortSignal) => Promise<void>): Promise<void> {
    if (disposed || activeRequest || activeMutation) return inFlight
    const controller = new AbortController()
    activeMutation = controller
    pending = true
    feedback = null
    draw(true)

    const run = (async () => {
      try {
        await task(controller.signal)
      } finally {
        if (activeMutation === controller) {
          activeMutation = undefined
          pending = false
          draw(true)
        }
      }
    })()

    inFlight = run
    return run
  }

  function apply(
    row: string,
    success: string,
    request: (signal: AbortSignal) => Promise<MutationResult>
  ): Promise<void> {
    return runAction(async (signal) => {
      try {
        const answer = await request(signal)
        if (signal.aborted || disposed) return
        if (answer.state) {
          showState(answer.state)
          feedback = { row, text: success, failed: false }
        } else if (answer.workerCheckUnavailable) {
          if (currentState) showState({ ...currentState, workerCheckError: answer.error })
        } else {
          feedback = { row, text: answer.error, failed: true }
        }
      } catch (error) {
        if (!signal.aborted && !disposed) {
          feedback = { row, text: error instanceof Error ? error.message : String(error), failed: true }
        }
      }
    })
  }

  const onClick = (event: Event) => {
    const rawTarget = event.target as { closest?: (selector: string) => HTMLElement | null } | null
    const fold = rawTarget?.closest?.('summary.fold')
    if (fold) {
      const details = fold.closest?.('details[data-fold]') as { dataset?: { fold?: string }; open?: boolean } | null
      const key = details?.dataset?.fold
      if (key) {
        if (details.open) expanded.delete(key)
        else expanded.add(key)
      }
      return
    }

    const actionEl = rawTarget?.closest?.('[data-action]') as
      | (HTMLElement & { dataset: Record<string, string | undefined> })
      | null
    if (!actionEl) return
    const action = actionEl.dataset.action
    if (action === 'refresh') {
      void refresh(true)
      return
    }
    if (action === 'selectSession') {
      const key = actionEl.dataset.session
      if (key) {
        pinnedSession = key
        draw(true)
      }
      return
    }
    if (action === 'focusTerminal') {
      const terminalId = actionEl.dataset.terminal
      if (!terminalId) return
      void runAction(async (signal) => {
        const row = currentRowId()
        try {
          const answer = await host.plugin.request('focusTerminal', { terminalId }, { signal })
          if (signal.aborted || disposed) return
          if (answer.error && row) {
            feedback = { row, text: answer.error, failed: true }
          }
        } catch (error) {
          if (!signal.aborted && !disposed && row) {
            feedback = { row, text: error instanceof Error ? error.message : String(error), failed: true }
          }
        }
      })
      return
    }
    const rowId = actionEl.dataset.row
    if (!rowId) return
    const target = targetForRow(rowId)
    if (!target) return

    if (action === 'sessionMode') {
      const mode = actionEl.dataset.mode
      if (!isMode(mode)) return
      void apply(rowId, 'Mode switched.', (signal) =>
        host.plugin.request('sessionMode', { ...target, mode }, { signal })
      )
    } else if (action === 'clear') {
      void apply(rowId, 'Session choices reset.', (signal) =>
        host.plugin.request('clear', target, { signal })
      )
    }
  }

  const onChange = (event: Event) => {
    const rawTarget = event.target as (HTMLSelectElement & { closest?: (selector: string) => HTMLElement | null }) | null
    const sessionSelect = rawTarget?.closest?.('[data-action="selectSession"]') as
      | (HTMLSelectElement & { dataset?: Record<string, string | undefined> })
      | null
    if (sessionSelect?.dataset?.action === 'selectSession') {
      selectOpen = false
      pinnedSession = sessionSelect.value ? sessionSelect.value : null
      draw(true)
      return
    }
    const select = rawTarget?.closest?.('[data-action="use"]') as
      | (HTMLSelectElement & { dataset: Record<string, string | undefined> })
      | null
    if (!select) return
    selectOpen = false
    const rowId = select.dataset.row
    const profile = select.value
    if (!rowId || !profile) return
    const target = targetForRow(rowId)
    if (!target) return
    void apply(rowId, 'Profile switched.', (signal) =>
      host.plugin.request('use', { ...target, profile }, { signal })
    )
  }

  const onMouseDown = (event: Event) => {
    const rawTarget = event.target as { closest?: (selector: string) => HTMLElement | null } | null
    if (rawTarget?.closest?.('select[data-action="use"], select[data-action="selectSession"]')) {
      selectOpen = true
    }
  }

  const onKeyDown = (event: Event) => {
    const rawTarget = event.target as { closest?: (selector: string) => HTMLElement | null } | null
    const key = (event as { key?: string }).key
    if (
      rawTarget?.closest?.('select[data-action="use"], select[data-action="selectSession"]') &&
      (key === ' ' || key === 'Enter' || key === 'ArrowDown' || key === 'ArrowUp')
    ) {
      selectOpen = true
    }
  }

  const onBlur = (event: Event) => {
    selectOpen = false
    if (!drawDeferred) return
    const related = (event as { relatedTarget?: unknown }).relatedTarget
    if (related && typeof root.contains === 'function' && root.contains(related as Node) && isControlTag(related)) {
      return
    }
    if (typeof document !== 'undefined' && document.activeElement !== event.target && isControlFocused()) {
      return
    }
    drawDeferred = false
    draw(true)
  }

  const onToggle = (event: Event) => {
    const details = event.target as { getAttribute?: (name: string) => string | null; open?: boolean } | null
    const key = details?.getAttribute?.('data-fold')
    if (!key) return
    if (details?.open) expanded.add(key)
    else expanded.delete(key)
  }

  const onVisibilityChange = () => {
    if (typeof document !== 'undefined' && document.visibilityState === 'visible' && currentState) {
      updateTimes()
    }
  }

  root.addEventListener('click', onClick)
  root.addEventListener('change', onChange)
  root.addEventListener('mousedown', onMouseDown)
  root.addEventListener('keydown', onKeyDown)
  root.addEventListener('focusout', onBlur)
  root.addEventListener('blur', onBlur, true)
  root.addEventListener('toggle', onToggle, true)
  if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
    document.addEventListener('visibilitychange', onVisibilityChange)
  }

  const subs = [
    host.plugin.on('state', (answer) => {
      showState(answer)
      draw()
    }),
    host.on('theme', () => draw())
  ]

  const intervalMs = options.intervalMs ?? 15_000
  const timer =
    intervalMs > 0
      ? setInterval(() => {
          if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return
          if (currentState) updateTimes()
        }, intervalMs)
      : undefined

  void refresh()

  return {
    settled: () => inFlight,
    dispose: () => {
      disposed = true
      activeRequest?.abort()
      activeMutation?.abort()
      activeRequest = undefined
      activeMutation = undefined
      if (timer !== undefined) clearInterval(timer)
      root.removeEventListener('click', onClick)
      root.removeEventListener('change', onChange)
      root.removeEventListener('mousedown', onMouseDown)
      root.removeEventListener('keydown', onKeyDown)
      root.removeEventListener('focusout', onBlur)
      root.removeEventListener('blur', onBlur, true)
      root.removeEventListener('toggle', onToggle, true)
      if (typeof document !== 'undefined' && typeof document.removeEventListener === 'function') {
        document.removeEventListener('visibilitychange', onVisibilityChange)
      }
      for (const sub of subs) sub.dispose()
    }
  }
}

if (typeof document !== 'undefined' && typeof (globalThis as { orca?: OrcaFrameApi }).orca !== 'undefined') {
  const styleEl = document.createElement('style')
  styleEl.textContent = styles
  document.head.appendChild(styleEl)

  const root = document.createElement('div')
  document.body.appendChild(root)

  const api = (globalThis as { orca: OrcaFrameApi }).orca
  mountPanel(root, api)
}
