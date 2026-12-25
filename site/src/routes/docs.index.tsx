/**
 * Leads `/docs` to the first page.
 * @module
 */
import { createFileRoute, redirect } from '@tanstack/react-router'
import * as Nav from '../Nav.ts'

export const Route = createFileRoute('/docs/')({
  beforeLoad: () => {
    throw redirect({ params: { _splat: Nav.first }, statusCode: 308, to: '/docs/$' })
  },
})
