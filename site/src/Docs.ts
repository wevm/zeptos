/**
 * Loads the docs pages and orders them as the sidebar does.
 * @module
 */
import type { ComponentType, ElementType, ReactPromise } from 'react'
import * as Manifest from './Manifest.ts'
import * as Nav from './Nav.ts'

// Lazy imports give each page its own chunk, under the Workers asset size limit.
const modules = import.meta.glob<Content>('./content/docs/**/*.md', { import: 'default' })
const loads = new Map<string, ReactPromise<Content>>()

/**
 * Loads a page's compiled Markdown once, marking the promise fulfilled so `use` reads it without
 * suspending again.
 */
export function load(path: string): ReactPromise<Content> {
  const previous = loads.get(path)
  if (previous) return previous

  const module = modules[`./content/docs/${path}.md`]
  if (!module) throw new Error(`Missing docs page: ${path}`)

  const promise: Promise<Content> = module().then(
    (content) => {
      Object.assign(promise, { status: 'fulfilled', value: content })
      return content
    },
    (error: unknown) => {
      // A failed chunk request must not stay cached, so a later attempt retries it.
      loads.delete(path)
      throw error
    },
  )
  loads.set(path, promise)
  return promise
}

/** The sidebar group a page sits in, such as `Sessions`. */
export function group(path: string): string | undefined {
  return Nav.groups.find((entry) => entry.pages.some((page) => page.path === path))?.title
}

/** Every page in sidebar order, for previous and next links. */
export const sequence: readonly string[] = Nav.groups
  .flatMap((entry) => entry.pages.map((page) => page.path))
  .filter((path) => Object.hasOwn(Manifest.pages, path))

/** One page's compiled Markdown. */
export type Content = ComponentType<{
  /** Elements that replace the defaults while rendering. */
  components?: Record<string, ElementType>
}>
