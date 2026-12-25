/**
 * Lays out a docs page: the sidebar with search, the article, the previous and next links, and
 * the page's outline, as wevm/ondine's site does.
 * @module
 */
import { Suspense, use, useEffect, useState } from 'react'
import { Code } from '../components/Code.tsx'
import { Copy } from '../components/Copy.tsx'
import { Link } from '../components/Link.tsx'
import * as Search from '../components/Search.tsx'
import { Footer, Header } from '../components/Shell.tsx'
import * as Docs from '../Docs.ts'
import * as Manifest from '../Manifest.ts'
import * as Nav from '../Nav.ts'

/** Displays one docs page. */
export function Page(props: Page.Props) {
  const path = props.path
  const page = Manifest.pages[path]!
  const position = Docs.sequence.indexOf(path)
  const previous = Docs.sequence[position - 1]
  const next = Docs.sequence[position + 1]

  return (
    <div className="page">
      <Header current="Docs" />
      <div className="docs">
        <aside className="docs-nav">
          <Search.Field />
          <Sidebar path={path} />
        </aside>

        <details className="docs-menu">
          <summary>{Docs.group(path) ?? 'Docs'}</summary>
          <Sidebar path={path} />
        </details>

        <article className="docs-body">
          <header className="docs-title">
            <h1>{page.title}</h1>
          </header>
          {/* Hydration keeps the server-rendered page until its chunk loads. */}
          <Suspense>
            <Content path={path} />
          </Suspense>
          <nav aria-label="Pagination" className="docs-pager">
            {previous ? (
              <Link href={`/docs/${previous}`}>
                <span>Previous</span>
                {Manifest.pages[previous]?.title}
              </Link>
            ) : (
              <span />
            )}
            {next && (
              <Link href={`/docs/${next}`}>
                <span>Next</span>
                {Manifest.pages[next]?.title}
              </Link>
            )}
          </nav>
        </article>

        <Outline headings={page.headings} path={path} />
      </div>
      <Footer />
    </div>
  )
}

export declare namespace Page {
  type Props = {
    /** Docs path, such as `sessions/resume`. */
    path: string
  }
}

function Content(props: { path: string }) {
  const Markdown = use(Docs.load(props.path))
  return <Markdown components={{ a: Link, pre: Code }} />
}

function Sidebar(props: { path: string }) {
  return (
    <nav aria-label="Docs">
      {Nav.groups.map((group) => (
        <div key={group.title}>
          <p className="docs-group">{group.title}</p>
          <ul>
            {group.pages.map((page) => (
              <li key={page.path}>
                <Link
                  aria-current={page.path === props.path ? 'page' : undefined}
                  href={`/docs/${page.path}`}
                >
                  {page.title}
                </Link>
              </li>
            ))}
          </ul>
        </div>
      ))}
    </nav>
  )
}

/** Lists the page's sections, marks the one scrolled past, and offers the page's Markdown. */
function Outline(props: Outline.Props) {
  const [current, setCurrent] = useState<string>()

  useEffect(() => {
    const targets = props.headings.flatMap((heading) => {
      const element = document.getElementById(heading.id)
      return element ? [element] : []
    })
    let frame = 0
    const update = () => {
      frame = 0
      const root = document.documentElement
      // Short last sections never reach the top, so the end of the page selects the last one.
      const end = root.scrollTop > 0 && root.scrollTop + innerHeight >= root.scrollHeight - 1
      const passed = end
        ? targets
        : targets.filter((element) => element.getBoundingClientRect().top <= 32)
      setCurrent(passed.at(-1)?.id)
    }
    const schedule = () => {
      if (!frame) frame = requestAnimationFrame(update)
    }
    update()
    addEventListener('scroll', schedule, { passive: true })
    addEventListener('resize', schedule)
    return () => {
      cancelAnimationFrame(frame)
      removeEventListener('scroll', schedule)
      removeEventListener('resize', schedule)
    }
  }, [props.headings])

  return (
    <aside className="docs-toc">
      {props.headings.length > 0 && (
        <>
          <p className="docs-group">On this page</p>
          <ul>
            {props.headings.map((heading) => (
              <li data-depth={heading.depth} key={heading.id}>
                <a
                  aria-current={heading.id === current ? 'location' : undefined}
                  href={`#${heading.id}`}
                >
                  {heading.title}
                </a>
              </li>
            ))}
          </ul>
        </>
      )}
      <ul className="docs-actions">
        <li>
          <CopyPage path={props.path} />
        </li>
        <li>
          <a href={`/docs/${props.path}.md`}>View Markdown</a>
        </li>
        <li>
          <a href={`https://github.com/wevm/zeptos/edit/main/site/src/content/docs/${props.path}.md`}>
            Edit on GitHub
          </a>
        </li>
      </ul>
    </aside>
  )
}

declare namespace Outline {
  type Props = {
    headings: (typeof __DOCS__.pages)[string]['headings']
    path: string
  }
}

/** Copies the page's Markdown twin, which the worker serves at `/docs/<path>.md`. */
function CopyPage(props: { path: string }) {
  const [text, setText] = useState<string>()
  useEffect(() => {
    let current = true
    void fetch(`/docs/${props.path}.md`)
      .then((response) => (response.ok ? response.text() : undefined))
      .then((body) => {
        if (current) setText(body)
      })
    return () => {
      current = false
    }
  }, [props.path])
  if (text === undefined) return <span className="docs-actions-wait">Copy page</span>
  return (
    <Copy label="Copy page as Markdown" text={text}>
      Copy page
    </Copy>
  )
}
