/**
 * The page's layout: three columns on wide screens, and below 1024 px one column with the side
 * panels as drawers over a scrim. The page is always dark.
 * @module
 */
import { style, variants } from './theme.ts'

/** The page grid, with a third column once the session starts an agent. */
export const app = variants({
  base: {
    backgroundColor: 'background',
    color: 'foreground',
    display: 'grid',
    gridTemplateColumns: '16.5rem minmax(0, 1fr) !custom',
    height: '100dvh !custom',
    '@media <lg': { gridTemplateColumns: 'minmax(0, 1fr) !custom' },
    overflow: 'hidden',
    typography: 'copy.14',
  },
  defaultVariants: { agents: false },
  // The agents column takes its width only once the session has started an agent.
  variants: {
    agents: {
      false: {},
      true: {
        gridTemplateColumns: '16.5rem minmax(0, 1fr) 19rem !custom',
        '@media <lg': { gridTemplateColumns: 'minmax(0, 1fr) !custom' },
      },
    },
  },
})

/** The page before the first data arrives. */
export const loading = style({
  backgroundColor: 'background',
  color: 'mutedForeground',
  height: '100dvh !custom',
  padding: 6,
})

const side = { backgroundColor: 'background', minHeight: 0, minWidth: 0 } as const

/** The sessions column, a drawer below 1024 px. */
export const left = variants({
  base: {
    ...side,
    borderRightColor: 'border',
    borderRightStyle: 'solid',
    borderRightWidth: '1px !custom',
    '@media <lg': {
      bottom: 0,
      position: 'fixed',
      top: 0,
      transitionDuration: '200ms !custom',
      transitionProperty: 'transform !custom',
      width: 'min(20rem, 86vw) !custom',
      zIndex: 20,
      left: 0,
      paddingTop: 'max(0px, env(safe-area-inset-top)) !custom',
      transform: 'translateX(-100%) !custom',
    },
  },
  defaultVariants: { open: false },
  variants: { open: { false: {}, true: { '@media <lg': { transform: 'none !custom' } } } },
})

/** The agents column, a drawer below 1024 px. */
export const right = variants({
  base: {
    ...side,
    borderLeftColor: 'border',
    borderLeftStyle: 'solid',
    borderLeftWidth: '1px !custom',
    '@media <lg': {
      bottom: 0,
      position: 'fixed',
      top: 0,
      transitionDuration: '200ms !custom',
      transitionProperty: 'transform !custom',
      width: 'min(20rem, 86vw) !custom',
      zIndex: 20,
      paddingTop: 'max(0px, env(safe-area-inset-top)) !custom',
      right: 0,
      transform: 'translateX(100%) !custom',
    },
  },
  defaultVariants: { open: false },
  variants: { open: { false: {}, true: { '@media <lg': { transform: 'none !custom' } } } },
})

/** The shade behind an open drawer. */
export const scrim = style({
  backgroundColor: '#000000a0 !custom',
  border: 'none',
  display: 'none',
  inset: 0,
  '@media <lg': { display: 'block' },
  position: 'fixed',
  zIndex: 10,
})

/** The middle column with the header and the chat. */
export const main = style({ display: 'flex', flexDirection: 'column', minHeight: 0, minWidth: 0 })

/** The read-only state replaces the prompt box until the host retains this agent. */
export const inspector = style({
  alignItems: 'center',
  borderTopColor: 'border',
  borderTopStyle: 'solid',
  borderTopWidth: '1px !custom',
  color: 'mutedForeground',
  display: 'flex',
  flexWrap: 'wrap',
  gap: 3,
  justifyContent: 'center',
  padding: 4,
  paddingBottom: 'max(1rem, env(safe-area-inset-bottom)) !custom',
})

/** The bar over the chat. */
export const header = variants({
  base: {
    alignItems: 'center',
    borderBottomColor: 'border',
    borderBottomStyle: 'solid',
    borderBottomWidth: '1px !custom',
    display: 'flex',
    flexShrink: 0,
    gap: 2,
    minHeight: 12,
    paddingInline: 'max(1rem, env(safe-area-inset-left), env(safe-area-inset-right)) !custom',
    paddingTop: 'max(0px, env(safe-area-inset-top)) !custom',
  },
  defaultVariants: { bare: false },
  // A new session has no header on wide screens, where nothing in it applies yet. Narrow screens
  // keep it for the button that opens the sessions drawer.
  variants: { bare: { false: {}, true: { display: 'none', '@media <lg': { display: 'flex' } } } },
})

/** A button in the header that opens a drawer. */
export const headerButton = variants({
  base: {
    ':hover': { backgroundColor: 'sidebarAccent', color: 'foreground' },
    alignItems: 'center',
    backgroundColor: 'transparent',
    border: 'none',
    borderRadius: '2xl',
    color: 'mutedForeground',
    cursor: 'pointer',
    display: 'flex',
    height: 7,
    justifyContent: 'center',
    width: 7,
    '@media (pointer: coarse)': { height: 11, width: 11 },
  },
  defaultVariants: { narrow: false },
  variants: { narrow: { false: {}, true: { display: 'none', '@media <lg': { display: 'flex' } } } },
})

/** The path to the session in the header. */
export const crumb = style({
  ':hover': { color: 'foreground' },
  alignItems: 'center',
  backgroundColor: 'transparent',
  border: 'none',
  color: 'mutedForeground',
  cursor: 'pointer',
  display: 'flex',
  maxWidth: '30% !custom',
  overflow: 'hidden',
  whiteSpace: 'nowrap',
  gap: 1,
  padding: 0,
  typography: 'label.14',
})

/** The session's title in the header. */
export const title = style({
  flex: 1,
  margin: 0,
  minWidth: 0,
  overflow: 'hidden',
  textOverflow: 'ellipsis',
  typography: 'label.14.strong',
  whiteSpace: 'nowrap',
})

/** The heading of the page without a session. */
export const emptyTitle = style({ margin: 0, typography: 'heading.24' })

/** The text under the empty heading. */
export const emptyText = style({ color: 'mutedForeground', margin: 0, typography: 'copy.14' })
