/**
 * Plans the next release from the commits since the last `vX.Y.Z` tag. It prints the changelog
 * entry, and with `--write` it applies the version to the npm manifest, `build.zig.zon`, and
 * `zeptos --version`, prepends the entry to `CHANGELOG.md`, and writes `publish=vX.Y.Z` to
 * `GITHUB_OUTPUT`. It prints nothing when every commit since the tag is `docs`, `test`, or `ci`.
 *
 * The rules and the changelog's shape are those of wevm/zembed's `bindings/ts/scripts/release.ts`
 * at 020b380e, which also releases those three types. The release commit sits on the tag alone,
 * never on main.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs'
import * as Path from 'node:path'
import { Inflectors, infinitives } from 'en-inflectors'

const root = Path.resolve(import.meta.dirname, '../../..')

/** The manifests that hold the version, each with the pattern before its version string. */
const manifests = [
  ['bindings/ts/package.json', /^( {2}"version": ")[^"]+"/m],
  ['build.zig.zon', /^( {4}\.version = ")[^"]+"/m],
  ['bindings/zig/cli/main.zig', /^(pub const version = ")[^"]+"/m],
] as const

/** The commit types that change nothing a user installs, so they start no release. */
const unreleased: readonly string[] = ['ci', 'docs', 'test']

function git(args: readonly string[]) {
  return ChildProcess.execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim()
}

function past(word: string) {
  // The inflector treats some regular verbs ending in -ate as forms of eat.
  if (word.endsWith('ate')) return `${word}d`
  return new Inflectors(word).toPast()
}

/** The changelog's bullet for a commit: its subject in the past tense, then its marked examples. */
function bullet(subject: string, body: string) {
  const sentence = subject
    .replace(/^[a-z]+/i, (word) => past(word.toLowerCase()))
    .replace(/\band ([a-z]+) (?=\S+ \S+)/g, (phrase, word: string) => {
      if (!Object.hasOwn(infinitives, word) && !word.endsWith('ate')) return phrase
      return `and ${past(word)} `
    })
  const summary = `- ${sentence.charAt(0).toUpperCase()}${sentence.slice(1).replace(/[.!]+$/, '')}.`

  // Only marked fences are published. Commit bodies also hold evidence and review answers.
  const examples = /^Release example:\n\n?(```[^\n]*\n[\s\S]*?^```$)/gm
  const blocks = Array.from(body.matchAll(examples), (match) =>
    (match[1] ?? '').replace(/^./gm, '  $&'),
  )
  return [summary, ...blocks].join('\n\n')
}

function plan() {
  const tag = git(['tag', '--sort=-version:refname', '--list', 'v*'])
    .split('\n')
    .find((name) => /^v\d+\.\d+\.\d+$/.test(name))
  // A commit the latest tag already holds has nothing left to release.
  if (tag && git(['rev-list', '-1', 'HEAD', '--not', tag]) === '') return undefined

  const breaking: string[] = []
  const features: string[] = []
  const fixes: string[] = []
  const maintenance: string[] = []
  const log = git(['log', '-z', '--format=%s%n%b', tag ? `${tag}..HEAD` : 'HEAD'])
  for (const commit of log.split('\0')) {
    const [line = '', ...body] = commit.split('\n')
    if (line === '' || line.startsWith('Merge ')) continue

    const match = /^([\w-]+)(?:\([^)]+\))?(!)?:\s+(.+)$/.exec(line)
    if (!match?.[2] && unreleased.includes(match?.[1] ?? '')) continue

    const note = bullet(match?.[3] ?? line, body.join('\n'))
    if (match?.[2]) breaking.push(note)
    else if (match?.[1] === 'feat' || match?.[1] === 'perf') features.push(note)
    else if (match?.[1] === 'fix') fixes.push(note)
    else maintenance.push(note)
  }
  if ([breaking, features, fixes, maintenance].every((notes) => notes.length === 0))
    return undefined

  const [major = 0, minor = 0, patch = 0] = (tag?.slice(1) ?? '0.0.0').split('.').map(Number)
  const version = breaking.length > 0 ? `${major}.${minor + 1}.0` : `${major}.${minor}.${patch + 1}`
  // Ordered as the changelog prints them.
  const sections = [
    ['Features', features],
    ['Fixes', fixes],
    ['Breaking changes', breaking],
  ] as const
  const notes = sections
    .filter(([, items]) => items.length > 0)
    .map(([title, items]) => {
      const separator = items.some((item) => item.includes('\n')) ? '\n\n' : '\n'
      return `### ${title}\n\n${items.join(separator)}`
    })
  const text = notes.join('\n\n') || maintenance.join('\n')
  return { entry: `## ${version}\n\n${text}`.trimEnd(), tag, version }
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
