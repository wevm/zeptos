/**
 * Builds the zeptos site with TanStack Start for Cloudflare Workers, as wevm/ondine's site does.
 * Reads every docs page once to collect its title, description, headings, Markdown twin, and
 * search entries, and highlights code with Shiki in the site's colors. `zeptos` resolves to the
 * package source in `bindings/ts`, so the landing's agent runs the engine this checkout builds.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Path from 'node:path'
import { cloudflare } from '@cloudflare/vite-plugin'
import { compile } from '@mdx-js/mdx'
import mdx from '@mdx-js/rollup'
import { tanstackStart } from '@tanstack/react-start/plugin/vite'
import react from '@vitejs/plugin-react'
import type { Code, Nodes, Root } from 'mdast'
import MiniSearch from 'minisearch'
import remarkGfm from 'remark-gfm'
import {
  bundledLanguages,
  type BundledLanguage,
  codeToHast,
  createCssVariablesTheme,
  hastToHtml,
} from 'shiki'
import { defineConfig, type UserConfig, type ViteDevServer } from 'vite'
import * as Home from './src/Home.ts'
import * as Nav from './src/Nav.ts'
import * as Search from './src/Search.ts'

const ts = Path.resolve(import.meta.dirname, '../bindings/ts/src')

export default defineConfig(async (): Promise<UserConfig> => {
  const docs: typeof __DOCS__ = { pages: {} }
  const documents: Search.Document[] = []
  const fences: Fences = {}
  const markdowns: typeof __MARKDOWN__ = {}

  const directory = Path.resolve(import.meta.dirname, 'src/content/docs')
  for (const path of await Fs.readdir(directory, { recursive: true })) {
    if (!path.endsWith('.md')) continue
    const source = await Fs.readFile(Path.join(directory, path), 'utf8')
    const page = path.replace(/\.md$/, '').split(Path.sep).join('/')
    await compile(source, {
      format: 'md',
      remarkPlugins: [
        remarkGfm,
        () => async (tree: Root) => {
          const heading = tree.children.find((node) => node.type === 'heading' && node.depth === 1)
          const paragraph = tree.children.find((node) => node.type === 'paragraph')
          if (!plain(heading) || !plain(paragraph))
            throw new Error(`Docs page ${path} needs a title and an opening paragraph.`)
          for (const node of codes(tree)) fences[node.value] = await highlight(node)
          docs.pages[page] = {
            description: plain(paragraph).replace(/:$/, '.'),
            headings: headings(tree),
            title: plain(heading),
          }
          documents.push(...sections({ page, title: plain(heading), tree }))
        },
      ],
    })
    markdowns[page] = source
  }

  const paths = new Set(Object.keys(docs.pages))
  for (const group of Nav.groups)
    for (const page of group.pages)
      if (!paths.delete(page.path)) throw new Error(`Missing or duplicate guide: ${page.path}`)
  if (paths.size) throw new Error(`Add guides to Nav.ts: ${[...paths].join(', ')}`)

  const index = new MiniSearch(Search.options)
  index.addAll(documents)
  // Virtual modules let the dialog load the index, and the landing its code, as their own chunks.
  const searchIndex = `export default ${JSON.stringify(JSON.stringify(index))}`
  const demo = await highlight({ lang: 'ts', type: 'code', value: Home.demo })
  const home = `export default ${JSON.stringify(demo.html)}`

  return {
    define: {
      __DOCS__: JSON.stringify(docs),
      __MARKDOWN__: JSON.stringify(markdowns),
    },
    plugins: [
      cloudflare({ viteEnvironment: { name: 'ssr' } }),
      mdx({
        format: 'md',
        mdExtensions: ['.md'],
        remarkPlugins: [
          remarkGfm,
          () => (tree: Root) => {
            for (const node of codes(tree)) {
              const highlighted = fences[node.value]
              // Each page chunk carries its own highlighted markup.
              node.data = {
                ...node.data,
                hProperties: {
                  ...node.data?.hProperties,
                  'data-html': highlighted?.html,
                  'data-text': highlighted?.text,
                },
              }
            }
            // Keep the opening paragraph's links and inline code in the article.
            const heading = tree.children.find(
              (node) => node.type === 'heading' && node.depth === 1,
            )
            tree.children = tree.children.filter((node) => node !== heading)
            headings(tree)
          },
        ],
      }),
      {
        name: 'docs-content',
        // A changed page restarts the server, which reads every page again.
        configureServer(server: ViteDevServer) {
          server.watcher.add(directory)
          server.watcher.on('change', (path) => {
            if (path.startsWith(directory) && path.endsWith('.md')) void server.restart()
          })
        },
      },
      {
        name: 'docs-virtual',
        load: (id: string) => {
          if (id === '\0virtual:search-index') return searchIndex
          if (id === '\0virtual:home') return home
          return undefined
        },
        resolveId: (id: string) => {
          if (id === 'virtual:search-index' || id === 'virtual:home') return `\0${id}`
          return undefined
        },
      },
      tanstackStart({ server: { entry: './entry.server.ts' } }),
      react(),
    ],
    resolve: {
      alias: [{ find: /^zeptos\/(.*)$/, replacement: `${ts}/$1/index.ts` }],
    },
    server: { allowedHosts: true, fs: { allow: ['..'] } },
  }
})

/** Highlighted code fences, keyed by their source. */
type Fences = Record<
  string,
  {
    /** Shiki markup for the lines inside `<code>`. */
    html: string
    /** The source, for copying. */
    text: string
  }
>

/** Colors code with CSS variables, which `styles.css` sets for the light and dark schemes. */
const theme = createCssVariablesTheme({ name: 'zeptos', variablePrefix: '--code-' })

async function highlight(node: Code) {
  const root = await codeToHast(node.value, {
    lang:
      node.lang && Object.hasOwn(bundledLanguages, node.lang)
        ? (node.lang as BundledLanguage)
        : 'text',
    theme,
  })
  const pre = root.children[0]
  const code = pre?.type === 'element' ? pre.children[0] : undefined
  if (code?.type !== 'element') throw new Error('Shiki returned no code element.')
  return { html: hastToHtml({ children: code.children, type: 'root' }), text: node.value }
}

/** Lists a tree's code fences. */
function codes(node: Nodes): readonly Code[] {
  if (node.type === 'code') return [node]
  return 'children' in node ? node.children.flatMap(codes) : []
}

/** Assigns anchor IDs to `##` and `###` headings and lists them in order. Both passes call it. */
function headings(tree: Root) {
  const counts = new Map<string, number>()

  function collect(node: Nodes): (typeof __DOCS__.pages)[string]['headings'] {
    if (node.type !== 'heading') return 'children' in node ? node.children.flatMap(collect) : []
    if (node.depth !== 2 && node.depth !== 3) return []

    const title = plain(node)
    const slug = title
      .toLowerCase()
      .replace(/[^\p{L}\p{N}\s-]/gu, '')
      .trim()
      .replace(/\s+/g, '-')
    const count = counts.get(slug) ?? 0
    counts.set(slug, count + 1)
    const id = count ? `${slug}-${count}` : slug

    node.data = { ...node.data, hProperties: { ...node.data?.hProperties, id } }
    return [{ depth: node.depth, id, title }]
  }

  return collect(tree)
}

/** Reads a node's plain text, such as a heading's title. */
function plain(node: Nodes | undefined): string {
  if (!node) return ''
  if ('children' in node) return node.children.map(plain).join('')
  if ('value' in node) return node.value
  return ''
}

/** Splits a page into a search entry for its introduction and one for each `##` and `###`. */
function sections(options: sections.Options): Search.Document[] {
  const { page, title, tree } = options
  type Entry = Omit<Search.Document, 'text'> & { parts: string[] }
  const entries: Entry[] = [{ href: `/docs/${page}`, parts: [], title, titles: [], type: 'page' }]
  let parent: string | undefined

  function visit(node: Nodes) {
    const entry = entries.at(-1)!
    if (node.type === 'heading' && node.depth === 1) return
    const id = node.type === 'heading' ? node.data?.hProperties?.id : undefined
    if (node.type === 'heading' && typeof id === 'string') {
      const heading = plain(node)
      if (node.depth === 2) parent = heading
      entries.push({
        href: `/docs/${page}#${id}`,
        parts: [],
        title: heading,
        titles: node.depth === 3 && parent ? [title, parent] : [title],
        type: 'section',
      })
      return
    }
    if (node.type === 'code' || node.type === 'text' || node.type === 'inlineCode') {
      entry.parts.push(node.value)
      return
    }
    if ('children' in node) for (const child of node.children) visit(child)
  }

  for (const node of tree.children) visit(node)

  return entries.map((entry) => {
    const { parts, ...document } = entry
    return { ...document, text: parts.join(' ').replace(/\s+/g, ' ').trim() }
  })
}

declare namespace sections {
  type Options = {
    /** Docs path, such as `sessions/resume`. */
    page: string
    /** Page title from the `#` heading. */
    title: string
    /** Page tree after `headings` assigned the anchors. */
    tree: Root
  }
}
