/**
 * Defines the HTML document every page shares: the stylesheet, the favicon, and the theme, which
 * follows the system setting.
 * @module
 */
import { createRootRoute, HeadContent, Scripts } from '@tanstack/react-router'
import type { ReactNode } from 'react'
import { Link } from '../components/Link.tsx'
import { Footer, Header } from '../components/Shell.tsx'
import * as Head from '../Head.ts'
import styles from '../styles.css?url'

// Runs before the first paint, so the page never flashes the other scheme. It tracks changes.
const theme = `(() => {
  const light = matchMedia('(prefers-color-scheme: light)')
  const apply = () => { document.documentElement.dataset.theme = light.matches ? 'light' : 'dark' }
  apply()
  light.addEventListener('change', apply)
})()`

export const Route = createRootRoute({
  head: () => ({
    links: [
      { href: styles, rel: 'stylesheet' },
      { href: '/favicon.svg', rel: 'icon', type: 'image/svg+xml' },
    ],
    meta: [
      { charSet: 'utf-8' },
      { content: 'width=device-width, initial-scale=1', name: 'viewport' },
      { content: 'dark light', name: 'color-scheme' },
      { content: 'zeptos', property: 'og:site_name' },
      { content: 'website', property: 'og:type' },
      ...Head.page(Head.home).meta,
    ],
  }),
  notFoundComponent: NotFound,
  shellComponent: Document,
})

function NotFound() {
  return (
    <div className="page">
      <Header />
      <main className="missing">
        <h1>Not found</h1>
        <p>
          No page lives at this address.{' '}
          <Link href="/docs/introduction/overview">Open the docs</Link>.
        </p>
      </main>
      <Footer />
    </div>
  )
}

function Document(props: { children: ReactNode }) {
  return (
    <html lang="en" suppressHydrationWarning>
      <head>
        <script dangerouslySetInnerHTML={{ __html: theme }} />
        <HeadContent />
      </head>
      <body>
        {props.children}
        <Scripts />
      </body>
    </html>
  )
}
