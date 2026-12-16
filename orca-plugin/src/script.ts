import { lstat, readFile, readdir, realpath, stat } from 'node:fs/promises'
import { isAbsolute, join } from 'node:path'
import type { Script } from './protocol'

const SCRIPT = 'skills/odd-flow/scripts/profile.py'
const NUMBER = /^(0|[1-9][0-9]*)$/
const VERSION = /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/

function version(name: string) {
  const match = VERSION.exec(name)
  if (!match) return null
  const prerelease = match[4]?.split('.')
  if (prerelease?.some((id) => /^0[0-9]+$/.test(id))) return null
  return { name, core: match.slice(1, 4), prerelease }
}

type Version = NonNullable<ReturnType<typeof version>>

function compareIdentifier(a: string, b: string): number {
  if (a === b) return 0
  const aNumber = NUMBER.test(a)
  const bNumber = NUMBER.test(b)
  if (aNumber !== bNumber) return aNumber ? -1 : 1
  if (aNumber && a.length !== b.length) return a.length - b.length
  return a < b ? -1 : 1
}

function compareVersion(a: Version, b: Version): number {
  for (let i = 0; i < a.core.length; i++) {
    const comparison = compareIdentifier(a.core[i], b.core[i])
    if (comparison) return comparison
  }
  if (!a.prerelease || !b.prerelease) return Number(!a.prerelease) - Number(!b.prerelease)
  for (let i = 0; i < Math.min(a.prerelease.length, b.prerelease.length); i++) {
    const comparison = compareIdentifier(a.prerelease[i], b.prerelease[i])
    if (comparison) return comparison
  }
  return a.prerelease.length - b.prerelease.length
}

async function newestVersion(cache: string): Promise<string | undefined> {
  const entries = await readdir(cache, { withFileTypes: true }).catch(() => [])
  const versions = entries.filter((entry) => entry.isDirectory())
    .map((entry) => version(entry.name)).filter((entry) => entry !== null)
  const checked = await Promise.all(versions.map(async (entry) => ({
    entry,
    orphaned: await lstat(join(cache, entry.name, '.orphaned_at')).then(() => true, () => false)
  })))
  const active = checked.filter((item) => !item.orphaned)
  const pool = active.length > 0 ? active : checked
  return pool.map((item) => item.entry)
    .sort((a, b) => compareVersion(b, a) || compareIdentifier(a.name, b.name))[0]?.name
}

export async function isFile(path: string): Promise<boolean> {
  return (await stat(path).catch(() => null))?.isFile() ?? false
}

export async function resolveScript(
  home: string,
  configured: unknown,
  env: Record<string, string | undefined> = process.env
): Promise<Script> {
  if (configured !== undefined && typeof configured !== 'string') {
    return { error: 'The profileScript setting must be a string.' }
  }
  if (typeof configured === 'string' && configured !== '') {
    if (!isAbsolute(configured)) return { error: 'The profileScript setting must be an absolute path.' }
    return await isFile(configured)
      ? { path: configured, source: 'profileScript setting' }
      : { error: `The profileScript setting is not a file: ${configured}` }
  }

  const candidates: { script: Script & { path: string }; version: Version | null; mtimeMs: number }[] = []
  for (const [envDir, defaultDir, source] of [
    [env.CLAUDE_CONFIG_DIR, join(home, '.claude'), 'Claude cache'],
    [env.CODEX_HOME, join(home, '.codex'), 'Codex cache']
  ] as const) {
    let configDir = envDir || defaultDir
    // Resolve symlinks before path.join collapses any '..' segment lexically.
    if (envDir && envDir.split(/[\\/]/).includes('..')) {
      const resolved = await realpath(envDir).catch(() => null)
      if (!resolved) continue
      configDir = resolved
    }
    const root = join(configDir, 'plugins/cache/odd-flow/odd-flow')
    const latest = await newestVersion(root)
    if (!latest) continue
    const path = join(root, latest, SCRIPT)
    const info = await stat(path).catch(() => null)
    if (info?.isFile()) candidates.push({ script: { path, source }, version: version(latest), mtimeMs: info.mtimeMs })
  }
  const gemini = join(home, '.gemini/config/plugins/odd-flow')
  const geminiInfo = await stat(join(gemini, SCRIPT)).catch(() => null)
  if (geminiInfo?.isFile()) {
    const manifest = await readFile(join(gemini, '.antigravity-plugin/plugin.json'), 'utf8').then(JSON.parse).catch(() => null)
    const declared = typeof manifest?.version === 'string' ? version(manifest.version) : null
    candidates.push({ script: { path: join(gemini, SCRIPT), source: 'Gemini config' }, version: declared, mtimeMs: geminiInfo.mtimeMs })
  }
  let best = candidates[0]
  for (const candidate of candidates.slice(1)) {
    if (!candidate.version) continue
    const order = best.version ? compareVersion(candidate.version, best.version) : 1
    if (order > 0 || (order === 0 && candidate.mtimeMs > best.mtimeMs)) best = candidate
  }
  if (best) return best.script
  return { error: 'No installed profile.py was found. Set profileScript to its absolute path in Orca Settings.' }
}
