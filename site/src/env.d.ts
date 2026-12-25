/**
 * Declares the build-time values and virtual modules that `vite.config.ts` provides.
 * @module
 */

/** Docs page metadata from the build. Each page chunk carries its own highlighted code. */
declare const __DOCS__: {
  pages: Record<
    string,
    {
      /** The opening paragraph, for search results and link previews. */
      description: string
      /** The `##` and `###` headings in order, with their anchor IDs. */
      headings: readonly { depth: 2 | 3; id: string; title: string }[]
      /** The page's `#` heading. */
      title: string
    }
  >
}

/** Markdown twins from the build, keyed by docs path. Only server modules read them. */
declare const __MARKDOWN__: Record<string, string>

/** The serialized MiniSearch index of the docs pages and sections. */
declare module 'virtual:search-index' {
  const index: string
  export default index
}

/** The highlighted markup of the landing's code, `Home.demo`. */
declare module 'virtual:home' {
  const html: string
  export default html
}

declare module '@fontsource-variable/geist'
declare module '@fontsource-variable/google-sans'
declare module '@fontsource-variable/jetbrains-mono'

/** The Worker's bindings, which `wrangler.jsonc` and its secrets declare. */
declare module 'cloudflare:workers' {
  export const env: import('./Proxy.ts').Env
}
