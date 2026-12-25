/**
 * Builds the per-page tags that search engines and link previews read.
 * @module
 */

/** The site's origin, for canonical links and link previews. */
export const origin = 'https://zeptos.sh'

/** The landing's title and description. */
export const home = {
  description: 'Tiny, fast coding agents in Zig, from TypeScript, Zig, WebAssembly, and zeptos.',
  title: 'zeptos · Tiny, fast coding agents in Zig',
} as const

/** Returns a page's title and description as route `head` tags. */
export function page(options: page.Options) {
  const { description, path, title } = options
  const url = path === undefined ? undefined : `${origin}${path}`
  return {
    links: url ? [{ href: url, rel: 'canonical' }] : [],
    meta: [
      { title },
      { content: description, name: 'description' },
      { content: description, property: 'og:description' },
      { content: title, property: 'og:title' },
      ...(url ? [{ content: url, property: 'og:url' }] : []),
    ],
  }
}

export declare namespace page {
  type Options = {
    /** Summary for search results and link previews. */
    description: string
    /** The page's path, such as `/docs/sessions/resume`, for its canonical link. */
    path?: string | undefined
    /** Document title, with the site name. */
    title: string
  }
}
