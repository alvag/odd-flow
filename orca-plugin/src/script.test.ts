import { mkdir, mkdtemp, realpath, rm, symlink, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join, sep } from 'node:path'
import { test } from 'node:test'
import { assert } from 'orca/testing'
import { resolveScript } from './script'

const SCRIPT_SUFFIX = 'skills/odd-flow/scripts/profile.py'

async function temp(t: { after: (cleanup: () => Promise<void>) => void }): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), 'odd-flow-script-test-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  return dir
}

async function scriptAt(path: string): Promise<string> {
  await mkdir(dirname(path), { recursive: true })
  await writeFile(path, '')
  return path
}

test('resolves Claude cache from CLAUDE_CONFIG_DIR when set and falls back to ~/.claude when unset or empty', async (t) => {
  const home = await temp(t)
  const cfg = join(home, 'cfg')
  const custom = await scriptAt(join(cfg, 'plugins/cache/odd-flow/odd-flow/0.5.0', SCRIPT_SUFFIX))
  const fallback = await scriptAt(join(home, '.claude/plugins/cache/odd-flow/odd-flow/0.9.0', SCRIPT_SUFFIX))

  assert.deepEqual(await resolveScript(home, '', { CLAUDE_CONFIG_DIR: cfg }), { path: custom, source: 'Claude cache' })
  assert.deepEqual(await resolveScript(home, '', { CLAUDE_CONFIG_DIR: '' }), { path: fallback, source: 'Claude cache' })
  assert.deepEqual(await resolveScript(home, '', {}), { path: fallback, source: 'Claude cache' })

  const missingCfg = join(home, 'empty-cfg')
  await mkdir(missingCfg)
  assert.match(
    'error' in await resolveScript(home, '', { CLAUDE_CONFIG_DIR: missingCfg })
      ? (await resolveScript(home, '', { CLAUDE_CONFIG_DIR: missingCfg }) as { error: string }).error
      : '',
    /No installed profile\.py/
  )
})

test('resolves Codex cache from CODEX_HOME when set and falls back to ~/.codex when unset or empty', async (t) => {
  const home = await temp(t)
  const codexHome = join(home, 'codex-home')
  const custom = await scriptAt(join(codexHome, 'plugins/cache/odd-flow/odd-flow/0.5.0', SCRIPT_SUFFIX))
  const fallback = await scriptAt(join(home, '.codex/plugins/cache/odd-flow/odd-flow/0.9.0', SCRIPT_SUFFIX))

  assert.deepEqual(await resolveScript(home, '', { CODEX_HOME: codexHome }), { path: custom, source: 'Codex cache' })
  assert.deepEqual(await resolveScript(home, '', { CODEX_HOME: '' }), { path: fallback, source: 'Codex cache' })
  assert.deepEqual(await resolveScript(home, '', {}), { path: fallback, source: 'Codex cache' })

  const missingCodex = join(home, 'empty-codex')
  await mkdir(missingCodex)
  const missingResult = await resolveScript(home, '', { CODEX_HOME: missingCodex })
  assert.ok('error' in missingResult)
})

test('resolves CODEX_HOME and CLAUDE_CONFIG_DIR through symlinks before collapsing ..', async (t) => {
  const dir = await temp(t)
  const home = join(dir, 'home')
  const work = join(dir, 'work')
  const privateRoot = join(dir, 'private')
  const privateSub = join(privateRoot, 'sub')
  await mkdir(home, { recursive: true })
  await mkdir(work, { recursive: true })
  await mkdir(privateSub, { recursive: true })

  try {
    await symlink(privateSub, join(work, 'link'), 'dir')
  } catch (error) {
    if (error && typeof error === 'object' && 'code' in error && (error.code === 'EPERM' || error.code === 'EACCES')) {
      t.skip(`OS refused symlink creation (${error.code})`)
      return
    }
    throw error
  }

  await scriptAt(join(work, 'plugins/cache/odd-flow/odd-flow/0.9.0', SCRIPT_SUFFIX))
  const expected = await scriptAt(join(privateRoot, 'plugins/cache/odd-flow/odd-flow/0.5.0', SCRIPT_SUFFIX))
  const throughLink = `${join(work, 'link')}${sep}..`

  const codex = await resolveScript(home, '', { CODEX_HOME: throughLink })
  assert.ok('path' in codex)
  assert.equal(codex.source, 'Codex cache')
  assert.equal(await realpath(codex.path), await realpath(expected))

  const claude = await resolveScript(home, '', { CLAUDE_CONFIG_DIR: throughLink })
  assert.ok('path' in claude)
  assert.equal(claude.source, 'Claude cache')
  assert.equal(await realpath(claude.path), await realpath(expected))

  const missingThroughParent = await resolveScript(home, '', { CODEX_HOME: `${join(work, 'missing')}${sep}..` })
  assert.ok('error' in missingThroughParent)
})
