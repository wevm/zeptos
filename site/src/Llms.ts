/**
 * Lists the docs for language models in the llms.txt format, linking each page's Markdown twin,
 * as wevm/ondine's site does.
 * @module
 */
import * as Manifest from './Manifest.ts'
import * as Markdown from './Markdown.ts'
import * as Nav from './Nav.ts'

const header = ['# zeptos', '', '> Tiny, fast coding agents in Zig.', '']

/** Answers `/llms.txt` with one link per page, grouped as in the sidebar. */
export function index(request: Request, options: index.Options = {}): Response {
  const origin = new URL(request.url).origin
  const body = [
    ...header,
    `Each link opens a page's Markdown. [llms-full.txt](${origin}/llms-full.txt) holds every page.`,
    '',
    ...Nav.groups.flatMap((group) => [
      `## ${group.title}`,
      '',
      ...group.pages.flatMap((page) => {
        const entry = Manifest.pages[page.path]
        if (!entry) return []
        return [`- [${entry.title}](${origin}/docs/${page.path}.md): ${entry.description}`]
      }),
      '',
    ]),
  ].join('\n')
  return respond(request, { body, type: options.type ?? 'text/plain' })
}

export declare namespace index {
  type Options = {
    /** Response media type. The landing answers with the type the request asked for. */
    type?: 'text/markdown' | 'text/plain' | undefined
  }
}

/** Answers `/llms-full.txt` with every page's Markdown, in sidebar order. */
export function full(request: Request): Response {
  const origin = new URL(request.url).origin
  const pages = Nav.groups.flatMap((group) =>
    group.pages.flatMap((page) => {
      const markdown = Markdown.pages[page.path]
      if (markdown === undefined) return []
      return [
        ['---', '', `Source: ${origin}/docs/${page.path}`, '', markdown.trim(), ''].join('\n'),
      ]
    }),
  )
  return respond(request, { body: [...header, ...pages].join('\n'), type: 'text/plain' })
}

/** Sends a text body, leaving it out of `HEAD` responses. */
function respond(request: Request, options: { body: string; type: string }): Response {
  return new Response(request.method === 'HEAD' ? null : options.body, {
    headers: { 'Content-Type': `${options.type}; charset=utf-8` },
  })
}
