import { assert, test } from 'orca/testing'
import {
  createBlockedAlertTracker, deliverBlockedAlerts, formatBlockedAlert, formatWaitDuration,
  hasWorkerAttention, isNeedsHumanState, type BlockedAlertCandidate
} from './blocked-alert'

const now = 120_000

function candidate(dispatchId: string, fields: Partial<BlockedAlertCandidate> = {}): BlockedAlertCandidate {
  return { dispatchId, title: dispatchId, agent: null, ...fields }
}

test('recognizes only the alerting worker states and dispatch flags', () => {
  assert.deepEqual(['blocked', 'waiting', 'working', 'done', 'unknown', undefined].map(isNeedsHumanState),
    [true, true, false, false, false, false])
  assert.deepEqual([['input'], ['escalation'], ['unverifiable', 'root_completion'], [], undefined].map(hasWorkerAttention),
    [true, true, false, false, false])
})

test('formats a notification for each trigger without inventing a wait time', () => {
  const workers = [
    candidate('Review', { state: 'waiting', stateStartedAt: now - 5000 }),
    candidate('Build', { state: 'blocked', agent: 'codex', stateStartedAt: 0 }),
    candidate('', { state: 'blocked', stateStartedAt: Infinity }),
    candidate('Deploy', { attention: ['input', 'escalation'] })
  ]
  for (const [index, body] of ['Review, waiting 5s', 'Build — codex, blocked 2m', 'Worker, blocked',
    'Deploy, escalated'].entries()) {
    assert.deepEqual(formatBlockedAlert(workers[index], now), { title: 'Worker needs you', body })
  }
})

test('formats elapsed seconds, minutes, hours, and days and clamps future times', () => {
  assert.deepEqual([-1, 59, 60, 3599, 3600, 86400].map((seconds) => formatWaitDuration(now - seconds * 1000, now)),
    ['0s', '59s', '1m', '59m', '1h', '1d'])
  assert.equal(formatWaitDuration(NaN, now), '')
  assert.equal(formatWaitDuration(undefined, now), '')
})

test('baselines existing waits, then alerts only on new waiting, blocked, or escalation', () => {
  const tracker = createBlockedAlertTracker()
  const existing = candidate('Existing', { state: 'waiting', stateStartedAt: now - 5000 })
  assert.deepEqual(tracker.update([existing], now), [])
  assert.deepEqual(tracker.update([existing,
    candidate('Review', { state: 'waiting' }), candidate('Build', { state: 'blocked' }),
    candidate('Draft', { attention: ['input'] }), candidate('Deploy', { attention: ['escalation'] }),
    candidate('Working', { state: 'working' }), candidate('Done', { state: 'done' })
  ], now).map(({ body }) => body), ['Review, waiting', 'Build, blocked', 'Deploy, escalated'])
})

test('deduplicates a wait episode even if flags reorder or the wait grows longer', () => {
  const tracker = createBlockedAlertTracker()
  tracker.update([], now)
  const wait = candidate('Build', { state: 'blocked', stateStartedAt: now - 5000, attention: ['escalation', 'input'] })
  assert.equal(tracker.update([wait, wait], now).length, 1)
  assert.deepEqual(tracker.update([{ ...wait, attention: ['input', 'escalation', 'input', 'unverifiable'] }], now + 1000), [])
  assert.equal(tracker.update([{ ...wait, stateStartedAt: now }], now + 1000).length, 1)
})

test('alerts for a timed wait that follows silent input attention', () => {
  const tracker = createBlockedAlertTracker()
  tracker.update([], now)
  const input = candidate('Review', { state: 'working', attention: ['input'] })
  const wait = { ...input, state: 'waiting' as const, stateStartedAt: now - 5000 }
  assert.deepEqual(tracker.update([input], now), [])
  assert.equal(tracker.update([wait], now).length, 1)
})

test('keeps one episode when escalation turns into a timed wait and then clears', () => {
  const tracker = createBlockedAlertTracker()
  tracker.update([], now)
  const escalated = candidate('Review', { state: 'working', attention: ['escalation'] })
  const wait = { ...escalated, state: 'waiting' as const, stateStartedAt: now - 5000 }
  assert.equal(tracker.update([escalated], now).length, 1)
  assert.deepEqual(tracker.update([wait], now), [])
  assert.deepEqual(tracker.update([{ ...wait, attention: [] }], now), [])
})

test('does not alert when input clears from a wait already present at startup', () => {
  const tracker = createBlockedAlertTracker()
  const wait = candidate('Review', { state: 'waiting', stateStartedAt: now - 5000, attention: ['input'] })
  assert.deepEqual(tracker.update([wait], now), [])
  assert.deepEqual(tracker.update([{ ...wait, attention: [] }], now), [])
})

test('ignores flag changes during a timed wait but alerts on a new wait timestamp', () => {
  const tracker = createBlockedAlertTracker()
  tracker.update([], now)
  const wait = candidate('Review', { state: 'waiting', stateStartedAt: now - 5000 })
  assert.equal(tracker.update([wait], now).length, 1)
  assert.deepEqual(tracker.update([{ ...wait, attention: ['input'] }], now), [])
  assert.deepEqual(tracker.update([{ ...wait, attention: [] }], now), [])
  assert.equal(tracker.update([{ ...wait, stateStartedAt: now }], now).length, 1)
})

test('alerts again after a return to working or removal, even without a timestamp', () => {
  const tracker = createBlockedAlertTracker()
  const wait = candidate('Review', { state: 'waiting' })
  tracker.update([], now)
  assert.equal(tracker.update([wait], now).length, 1)
  assert.deepEqual(tracker.update([{ ...wait, state: 'working' }], now), [])
  assert.equal(tracker.update([wait], now).length, 1)
  assert.deepEqual(tracker.update([], now), [])
  assert.equal(tracker.update([wait], now).length, 1)
})

test('checks for notifications.show before sending and passes the payload and signal', async () => {
  const notification = { title: 'Worker needs you', body: 'Review, waiting' }
  const { signal } = new AbortController()
  const calls: unknown[] = []
  const host: Parameters<typeof deliverBlockedAlerts>[0] = {
    has: (method) => {
      assert.equal(method, 'notifications.show')
      return false
    },
    call: async (...args) => {
      calls.push(args)
      return { delivered: true }
    }
  }
  await deliverBlockedAlerts(host, [notification], { signal })
  assert.deepEqual(calls, [])
  await deliverBlockedAlerts({ ...host, has: () => true }, [notification], { signal })
  assert.deepEqual(calls, [['notifications.show', notification, { signal }]])
})

test('contains notification failures and does not report errors after cancellation', async () => {
  const controller = new AbortController()
  const notification = { title: 'Worker needs you', body: 'Build, blocked' }
  const errors: unknown[] = []
  const failure = Object.assign(new Error('Unavailable'), { code: 'unavailable' })
  let attempts = 0
  const host: Parameters<typeof deliverBlockedAlerts>[0] = {
    has: () => true,
    call: async () => {
      if (++attempts === 2) controller.abort()
      throw failure
    }
  }
  const options = { signal: controller.signal, onError: (error: unknown) => { errors.push(error) } }
  await deliverBlockedAlerts(host, [notification, notification, notification], options)
  assert.equal(attempts, 2)
  assert.deepEqual(errors, [failure])
})

test('stops a batch at a denied notification and reports it once', async () => {
  const notification = { title: 'Worker needs you', body: 'Build, blocked' }
  const errors: unknown[] = []
  const denied = Object.assign(new Error('Denied'), { code: 'capability_denied' })
  let attempts = 0
  const host: Parameters<typeof deliverBlockedAlerts>[0] = {
    has: () => true,
    call: async () => {
      attempts++
      throw denied
    }
  }
  await deliverBlockedAlerts(host, [notification, notification], { onError: (error) => { errors.push(error) } })
  assert.equal(attempts, 1)
  assert.deepEqual(errors, [denied])
})
