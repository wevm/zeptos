/**
 * Creates the site's router.
 * @module
 */
import { createRouter } from '@tanstack/react-router'
import { routeTree } from './routeTree.gen.ts'

/** Creates a router for each application instance. */
export function getRouter() {
  return createRouter({
    // Docs pages load as their own chunks, so a link fetches its page once it nears the viewport.
    defaultPreload: 'viewport',
    routeTree,
    scrollRestoration: true,
  })
}

declare module '@tanstack/react-router' {
  interface Register {
    router: ReturnType<typeof getRouter>
  }
}
