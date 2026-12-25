/**
 * Resolves docs paths to their pages.
 * @module
 */
import { createFileRoute, notFound } from '@tanstack/react-router'
import * as Docs from '../Docs.ts'
import * as Head from '../Head.ts'
import * as Manifest from '../Manifest.ts'
import { Page as DocsPage } from '../pages/Docs.tsx'

export const Route = createFileRoute('/docs/$')({
  component: Page,
  // TypeScript infers `loaderData` in `head` only when `loader` comes first.
  loader: async (entry) => {
    const path = (entry.params._splat ?? '').replace(/\.md$/, '').replace(/\/$/, '')
    if (!Object.hasOwn(Manifest.pages, path)) throw notFound()
    const page = Manifest.pages[path]!
    // Rendering reads the loaded page synchronously during SSR and client navigation.
    try {
      await Docs.load(path)
    } catch (error) {
      // A deploy can replace the hashed chunk under an open tab, so a full load fetches it anew.
      if (typeof window !== 'undefined' && entry.cause !== 'preload')
        window.location.assign(entry.location.href)
      throw error
    }
    return { description: page.description, path, title: page.title }
  },
  head: (entry) => {
    const data = entry.loaderData
    if (!data) return { meta: [{ title: 'Docs · zeptos' }] }
    return Head.page({
      description: data.description,
      path: `/docs/${data.path}`,
      title: `${data.title} · zeptos`,
    })
  },
})

function Page() {
  return <DocsPage path={Route.useLoaderData().path} />
}
