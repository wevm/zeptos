/**
 * Runs the release planner in a repository of its own, across commits and tagged releases.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs'
import * as Os from 'node:os'
import * as Path from 'node:path'

const manifests = [
  'bindings/ts/package.json',
  'build.zig.zon',
  'bindings/zig/cli/main.zig',
] as const

describe('release.ts', () => {
  test('plans one release from the commits since the last tag, and none for a tagged commit', () => {
    const cwd = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'zeptos-release-'))
    const file = (path: string) => Path.join(cwd, path)
    const git = (args: readonly string[]) => ChildProcess.execFileSync('git', args, { cwd })
    const commit = (message: string) => git(['commit', '--allow-empty', '-qm', message])
    const plan = (args: readonly string[] = []) =>
      ChildProcess.execFileSync(process.execPath, ['bindings/ts/scripts/release.ts', ...args], {
        cwd,
        encoding: 'utf8',
        env: { ...process.env, GITHUB_OUTPUT: file('output') },
      })

    try {
      Fs.mkdirSync(file('bindings/ts/scripts'), { recursive: true })
      Fs.mkdirSync(file('bindings/zig/cli'), { recursive: true })
      Fs.copyFileSync('scripts/release.ts', file('bindings/ts/scripts/release.ts'))
      Fs.symlinkSync(Path.resolve('node_modules'), file('bindings/ts/node_modules'))
      for (const path of manifests) Fs.copyFileSync(Path.resolve('../..', path), file(path))
      Fs.writeFileSync(file('CHANGELOG.md'), '# Changelog\n')
      git(['init', '-q'])
      git(['config', 'user.name', 'Release test'])
      git(['config', 'user.email', 'release@example.org'])
      git(['add', 'CHANGELOG.md', ...manifests])
      commit('feat!: remove an old API')
      git(['tag', 'v0.4.9'])
      expect(plan()).toBe('')

      // A `!` in the text is no breaking change, and only a marked fence reaches the changelog.
      commit(
        'feat(ts): add timers! (#7)\n\nRelease example:\n```ts\nsetTimeout(run, 10)\n```\n\nChecks passed.',
      )
      commit('fix(core): keep pending calls and reject late ones')
      commit('ci: split the slow job')
      expect(plan()).toMatchInlineSnapshot(`
        "## 0.4.10

        ### Features

        - Added timers! (#7).

          \`\`\`ts
          setTimeout(run, 10)
          \`\`\`

        ### Fixes

        - Kept pending calls and rejected late ones.
        "
      `)

      commit(
        'refactor(sdk)!: rename a method\n\n```sh\nzig build test\n```\n\n' +
          'Release example:\n\n```diff\n-session.run()\n+session.send()\n```',
      )
      const entry = plan(['--write'])
      expect(entry).toMatchInlineSnapshot(`
        "## 0.5.0

        ### Features

        - Added timers! (#7).

          \`\`\`ts
          setTimeout(run, 10)
          \`\`\`

        ### Fixes

        - Kept pending calls and rejected late ones.

        ### Breaking changes

        - Renamed a method.

          \`\`\`diff
          -session.run()
          +session.send()
          \`\`\`
        "
      `)
      expect(Fs.readFileSync(file('CHANGELOG.md'), 'utf8')).toBe(`# Changelog\n\n${entry}`)
      expect(Fs.readFileSync(file('output'), 'utf8')).toBe('publish=v0.5.0\n')
      for (const path of manifests)
        expect(Fs.readFileSync(file(path), 'utf8')).toMatch(/version"?:? (= )?"0\.5\.0"/)

      // The release commit sits on the tag alone, and main goes on from the commit before it.
      git(['switch', '-q', '--detach'])
      git(['commit', '-qam', 'chore: release v0.5.0'])
      git(['tag', 'v0.5.0'])
      git(['switch', '-q', '-'])
      expect(plan(['--write'])).toBe('')

      // Docs, tests, and CI alone release nothing, and they stay out of the next release's notes.
      commit('docs: update the examples')
      commit('test(sdk): cover a late cancel')
      commit('ci: split another job')
      expect(plan(['--write'])).toBe('')

      commit('build: raise the wasm budgets')
      expect(plan(['--write'])).toBe('## 0.5.1\n\n- Raised the wasm budgets.\n')
      expect(Fs.readFileSync(file('CHANGELOG.md'), 'utf8')).toContain('## 0.5.0\n')
    } finally {
      Fs.rmSync(cwd, { recursive: true, force: true })
    }
  })
})
