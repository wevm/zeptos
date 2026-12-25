/**
 * Orders the guides in src/content/docs for the sidebar, pagination and Markdown index.
 * @module
 */

/** One documentation page. */
export type Page = {
  /** Documentation path, such as `sessions/resume`. */
  path: string
  /** Sidebar label, and the page's title. */
  title: string
}

/** A sidebar group. */
export type Group = {
  /** The group's pages, in order. */
  pages: readonly Page[]
  /** The group's label. */
  title: string
}

function page(group: string, title: string): Page {
  const slug = title.toLowerCase().replaceAll(' ', '-')
  return { path: `${group}/${slug}`, title }
}

/** The sidebar, in order. */
export const groups: readonly Group[] = [
  {
    pages: [
      page('introduction', 'Overview'),
      page('introduction', 'Install'),
      page('introduction', 'Usage'),
      page('introduction', 'Playground'),
      page('reference', 'Command line'),
    ],
    title: 'Introduction',
  },
  {
    pages: [
      page('sessions', 'Requests'),
      page('sessions', 'Session logs'),
      page('sessions', 'History'),
      page('sessions', 'Resume'),
      page('sessions', 'Yield'),
      page('sessions', 'Inbox'),
      page('sessions', 'Events'),
      page('sessions', 'Streaming'),
      page('sessions', 'Trajectories'),
    ],
    title: 'Sessions',
  },
  {
    pages: [
      page('models', 'Providers'),
      page('models', 'Provider list'),
      page('models', 'Subscription plans'),
      page('models', 'Model switching'),
      page('models', 'Reasoning effort'),
      page('models', 'Structured output'),
      page('models', 'Retries'),
      page('models', 'Local models'),
    ],
    title: 'Models',
  },
  {
    pages: [
      page('tools', 'Workspaces'),
      page('tools', 'Host tools and permissions'),
      page('tools', 'Hooks'),
      page('tools', 'MCP servers'),
      page('tools', 'Code Mode'),
      page('tools', 'Parallel tools'),
      page('tools', 'Remote hands'),
      page('tools', 'Named hands'),
      page('agents', 'Plugins'),
    ],
    title: 'Tools',
  },
  {
    pages: [
      page('agents', 'Agent tree'),
      page('agents', 'Child sessions'),
      page('agents', 'Completion routing'),
      page('agents', 'Compaction'),
      page('agents', 'Voice'),
    ],
    title: 'Agents',
  },
  {
    pages: [page('reference', 'Development'), page('reference', 'Proofs')],
    title: 'Contributing',
  },
]

/** The first page, where `/docs` leads. */
export const first = 'introduction/overview'
