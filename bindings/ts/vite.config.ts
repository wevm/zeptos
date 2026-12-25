/**
 * Configures the package's formatting, lint, and integration test suites.
 * @module
 */
import * as Path from 'node:path'
import { defineConfig } from 'vite-plus'

const src = Path.resolve(import.meta.dirname, 'src')

/** The Vite Plus configuration of the package. */
export default defineConfig({
  fmt: {
    // `zig build providers` writes the provider index, and `zig build tidy` checks its bytes.
    ignorePatterns: ['coverage/**', 'dist/**', 'src/providers/index.ts'],
    printWidth: 100,
    semi: false,
    singleQuote: true,
    sortPackageJson: false,
  },
  lint: {
    categories: { correctness: 'error' },
    ignorePatterns: ['coverage/**', 'dist/**'],
    // Formatting and linting stay syntax-only; check:types checks types.
    options: { typeAware: false, typeCheck: false },
    rules: { 'no-unused-vars': 'error' },
  },
  test: {
    alias: [
      { find: /^zeptos\/(.*)$/, replacement: `${src}/$1/index.ts` },
      { find: /^zeptos$/, replacement: `${src}/index.ts` },
    ],
    coverage: {
      exclude: ['src/**/*.test.ts', 'src/**/*.test-d.ts'],
      include: ['src/**/*.ts'],
      provider: 'v8',
      reporter: ['text', 'json-summary'],
      // Floors just under the measured coverage, so CI fails when a change drops it. Raise them as
      // gaps close.
      thresholds: { branches: 76, functions: 87, lines: 90, statements: 86 },
    },
    // The shell, the time zone, and the temporary directory reach the scenarios' transcripts, so
    // they are pinned on every machine, as `tests/scenarios/scenarios.zig` pins them.
    env: { SHELL: '/bin/bash', TMPDIR: '/tmp', TZ: 'Etc/UTC' },
    globals: true,
    include: ['examples/_test/**/*.test.ts', 'src/**/*.test.ts', 'test/**/*.test.ts'],
    setupFiles: ['test/setup.ts'],
    testTimeout: 60_000,
  },
})
