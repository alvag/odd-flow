import type { HostApi, HostCallOptions, HostMethods } from 'orca/host'
import type { Agent, WorkerRow } from './protocol'

export type BlockedAlertCandidate = Pick<WorkerRow, 'dispatchId' | 'title' | 'agent'> &
  Partial<Pick<Agent, 'state' | 'stateStartedAt'>> & { attention?: readonly string[] }

type Notification = HostMethods['notifications.show']['params']
type NotificationHost = Pick<HostApi<'worker'>, 'has'> & {
  call(method: 'notifications.show', params: Notification, options: HostCallOptions):
    Promise<HostMethods['notifications.show']['result']>
}

const attentionFlags = ['escalation', 'input'] as const

export function isNeedsHumanState(state: string | undefined): boolean {
  return state === 'blocked' || state === 'waiting'
}

export function hasWorkerAttention(attention: readonly string[] | undefined): boolean {
  return attentionFlags.some((flag) => attention?.includes(flag))
}

export function formatWaitDuration(since: number | undefined, now = Date.now()): string {
  if (since === undefined || !Number.isFinite(since)) return ''
  const seconds = Math.max(0, Math.floor((now - since) / 1000))
  if (seconds < 60) return `${seconds}s`
  if (seconds < 3600) return `${Math.floor(seconds / 60)}m`
  if (seconds < 86400) return `${Math.floor(seconds / 3600)}h`
  return `${Math.floor(seconds / 86400)}d`
}

export function formatBlockedAlert(worker: BlockedAlertCandidate, now = Date.now()): Notification {
  const { title, agent, state, stateStartedAt, attention } = worker
  let body = `${title || 'Worker'}${agent ? ` — ${agent}` : ''}`
  if (isNeedsHumanState(state)) {
    const duration = formatWaitDuration(stateStartedAt, now)
    body += `, ${state}${duration ? ` ${duration}` : ''}`
  } else if (attention?.includes('escalation')) {
    body += ', escalated'
  }
  return { title: 'Worker needs you', body }
}

export function createBlockedAlertTracker() {
  let previous: Map<string, number | null> | undefined
  return {
    update(
      workers: readonly BlockedAlertCandidate[], now = Date.now(), retain?: ReadonlySet<string>
    ): Notification[] {
      const current = new Map<string, number | null>()
      const notifications: Notification[] = []
      for (const worker of workers) {
        const waiting = isNeedsHumanState(worker.state)
        if ((!waiting && !worker.attention?.includes('escalation')) || current.has(worker.dispatchId)) continue
        const { stateStartedAt } = worker
        const since = waiting && stateStartedAt !== undefined && Number.isFinite(stateStartedAt) ? stateStartedAt : null
        const prevSince = previous?.get(worker.dispatchId)
        if (previous && (prevSince === undefined || (prevSince !== null && since !== null && since !== prevSince))) {
          notifications.push(formatBlockedAlert(worker, now))
        }
        current.set(worker.dispatchId, since ?? prevSince ?? null)
      }
      if (previous && retain) {
        for (const [dispatchId, prevSince] of previous) {
          if (!current.has(dispatchId) && retain.has(dispatchId)) current.set(dispatchId, prevSince)
        }
      }
      previous = current
      return notifications
    }
  }
}

export async function deliverBlockedAlerts(
  host: NotificationHost,
  notifications: readonly Notification[],
  { signal, onError }: HostCallOptions & { onError?: (error: unknown) => void } = {}
): Promise<void> {
  const reportError = (error: unknown) => {
    if (!signal?.aborted) {
      try {
        onError?.(error)
      } catch {
        // A diagnostic failure must not interrupt the refresh.
      }
    }
  }
  try {
    if (!host.has('notifications.show')) return
  } catch (error) {
    reportError(error)
    return
  }
  for (const { title, body } of notifications) {
    if (signal?.aborted) return
    try {
      await host.call('notifications.show', { title, body }, { signal })
    } catch (error) {
      reportError(error)
      // A denied capability refuses every remaining notification too.
      if ((error as { code?: unknown } | null)?.code === 'capability_denied') return
    }
  }
}
