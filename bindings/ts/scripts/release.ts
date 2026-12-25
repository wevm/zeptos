/**
 * Plans the next release from the changesets added since the last `vX.Y.Z` tag. It prints the
 * changelog entry, and with `--write` it applies the version to the npm manifest,
 * `build.zig.zon`, and `zeptos --version`, prepends the entry to `CHANGELOG.md`, and writes
 * `publish=vX.Y.Z` to `GITHUB_OUTPUT`. It prints nothing when no changeset is pending.
 *
 * The release commit sits on the tag alone, never on main, as in wevm/zembed's
 * `bindings/ts/scripts/release.ts`. The tag's parent is the commit it released, so a changeset
 * is pending when that parent lacks it, and main keeps released changesets without effect.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs'
import * as Path from 'node:path'

const root = Path.resolve(import.meta.dirname, '../../..')
const bumps = ['patch', 'minor', 'major'] as const

/** A pending changeset: its bump for `zeptos` and its changelog text. */
type Changeset = {
  /** The semver part the changeset raises. */
  bump: (typeof bumps)[number]
  /** The changeset's body, one past-tense sentence and an optional `diff` fence. */
  text: string
}

/** The manifests that hold the version, each with the pattern before its version string. */
const manifests = [
  ['bindings/ts/package.json', /^( {2}"version": ")[^"]+"/m],
  ['build.zig.zon', /^( {4}\.version = ")[^"]+"/m],
  ['src/cli/main.zig', /^(pub const version = ")[^"]+"/m],
] as const

function git(args: readonly string[]) {
  return ChildProcess.execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim()
}

function lines(text: string) {
  return text.split('\n').filter((line) => line !== '')
}

function parse(name: string) {
  const text = Fs.readFileSync(Path.join(root, name), 'utf8')
  const match = /^---\n([\s\S]*?)\n---\n+([\s\S]*?)\s*$/.exec(text)
  if (!match) throw new Error(`${name} has no changeset front matter.`)

  const entries = lines(match[1] ?? '')
  if (entries.length !== 1) throw new Error(`${name} must name the zeptos package alone.`)
  const bump = /^['"]?zeptos['"]?:\s*(patch|minor|major)$/.exec(entries[0] ?? '')?.[1]
  const found = bumps.find((value) => value === bump)
  if (!found) throw new Error(`${name} must bump zeptos by patch, minor, or major.`)

  const changeset: Changeset = { bump: found, text: match[2] ?? '' }
  return changeset
}

function next(previous: string, changesets: readonly Changeset[]) {
  const level = Math.max(...changesets.map((changeset) => bumps.indexOf(changeset.bump)))
  const [major = 0, minor = 0, patch = 0] = previous.split('.').map(Number)
  if (level === 2) return `${major + 1}.0.0`
  if (level === 1) return `${major}.${minor + 1}.0`
  return `${major}.${minor}.${patch + 1}`
}

function plan() {
  const tag = lines(git(['tag', '--sort=-version:refname', '--list', 'v*'])).find((name) =>
    /^v\d+\.\d+\.\d+$/.test(name),
  )
  // A commit the latest tag already holds has nothing left to release.
  if (tag && git(['rev-list', '-1', 'HEAD', '--not', tag]) === '') return undefined

  const added = tag
    ? git(['diff', '--name-only', '--diff-filter=A', `${tag}^`, 'HEAD', '--', '.changeset'])
    : git(['ls-files', '.changeset'])
  const names = lines(added)
    .filter((name) => name.endsWith('.md') && !name.endsWith('/README.md'))
    .sort()
  if (names.length === 0) return undefined

  const changesets = names.map(parse)
  const version = next(tag?.slice(1) ?? '0.0.0', changesets)
  const notes = changesets.map((changeset) => `- ${changeset.text.replace(/\n(?=.)/g, '\n  ')}`)
  return { entry: `## ${version}\n\n${notes.join('\n\n')}`, tag, version }
}

function write(release: NonNullable<ReturnType<typeof plan>>) {
  for (const [name, pattern] of manifests) {
    const file = Path.join(root, name)
    const text = Fs.readFileSync(file, 'utf8')
    if (!pattern.test(text)) throw new Error(`${name} holds no version to set.`)
    Fs.writeFileSync(file, text.replace(pattern, `$1${release.version}"`))
  }

  // The changelog lives on tags, so it grows from the latest tag's copy.
  const previous = release.tag ? git(['show', `${release.tag}:CHANGELOG.md`]) : '# Changelog'
  const changelog = previous.replace('# Changelog', () => `# Changelog\n\n${release.entry}`)
  Fs.writeFileSync(Path.join(root, 'CHANGELOG.md'), `${changelog.trimEnd()}\n`)

  const output = process.env.GITHUB_OUTPUT
  if (output) Fs.appendFileSync(output, `publish=v${release.version}\n`)
}

const release = plan()
if (release) {
  process.stdout.write(`${release.entry}\n`)
  if (process.argv.includes('--write')) write(release)
}
