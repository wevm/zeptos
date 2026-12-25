/**
 * Styles for `Markdown.tsx`: Streamdown's default element classes as zyzz styles, inside the
 * `space-y-4` root shadcn's `apps/v4/components/markdown.tsx` gives it. Tables scroll inside their
 * own box so the conversation never scrolls sideways.
 * @module
 */
import { style } from './theme.ts'

const lined = { borderColor: 'border', borderStyle: 'solid', borderWidth: '1px !custom' } as const

/** The rendered Markdown. */
export const root = style({
  color: 'foreground',
  display: 'grid',
  gap: 4,
  minWidth: 0,
  overflow: 'hidden',
  overflowWrap: 'anywhere',
  typography: 'copy.14',
  width: '100% !custom',
})

/** A paragraph. */
export const paragraph = style({ margin: 0 })

// Streamdown's headings: `mt-6 mb-2 font-semibold`, from `text-3xl` down to `text-sm`. The root's
// gap stands in for `mb-2`, and the first block takes no top margin.
const heading = {
  fontWeight: 'semibold',
  margin: 0,
  marginTop: 2,
  selectors: { '&:first-child': { marginTop: 0 } },
} as const

/** A level 1 heading. */
export const h1 = style({ ...heading, fontSize: '1.875rem !custom', lineHeight: '2.25rem !custom' })

/** A level 2 heading. */
export const h2 = style({ ...heading, fontSize: '1.5rem !custom', lineHeight: '2rem !custom' })

/** A level 3 heading. */
export const h3 = style({ ...heading, fontSize: '1.25rem !custom', lineHeight: '1.75rem !custom' })

/** A level 4 heading. */
export const h4 = style({ ...heading, fontSize: '1.125rem !custom', lineHeight: '1.75rem !custom' })

/** A link. */
export const link = style({
  color: 'link',
  fontWeight: 'medium',
  overflowWrap: 'anywhere',
  textDecoration: 'underline',
})

/** Bold text. */
export const strong = style({ fontWeight: 'semibold' })

const list = { listStylePosition: 'inside', margin: 0, padding: 0, whiteSpace: 'normal' } as const

/** A bulleted list. */
export const unordered = style({ ...list, listStyleType: 'disc' })

/** A numbered list. */
export const ordered = style({ ...list, listStyleType: 'decimal' })

/** A list item: `py-1 [&>p]:inline`, and a list nested in an item has `ps-6`. */
export const item = style({
  paddingBlock: 1,
  selectors: {
    '& > p': { display: 'inline' },
    '& > ul, & > ol': { paddingLeft: 6 },
  },
})

/** A block quote. */
export const quote = style({
  borderLeftColor: '#a1a1a14d !custom',
  borderLeftStyle: 'solid',
  borderLeftWidth: '4px !custom',
  color: 'mutedForeground',
  fontStyle: 'italic',
  margin: 0,
  paddingLeft: 4,
})

/** shadcn's inline code: `rounded-sm bg-muted px-1 py-0.5 font-mono text-[0.9em]`. */
export const inlineCode = style({
  backgroundColor: 'muted',
  borderRadius: 'sm',
  fontFamily: 'mono',
  fontSize: '0.9em !custom',
  paddingBlock: 0.5,
  paddingInline: 1,
})

/** A horizontal rule. */
export const rule = style({
  borderColor: 'border',
  borderStyle: 'solid',
  borderWidth: '1px 0 0 !custom',
  margin: 0,
  marginBlock: 2,
})

/** The box that scrolls a wide table. */
export const tableWrap = style({
  ...lined,
  borderRadius: 'md',
  maxWidth: '100% !custom',
  overflowX: 'auto',
})

/** A table. */
export const table = style({
  borderCollapse: 'collapse',
  typography: 'copy.14',
  width: '100% !custom',
})

/** A header cell. */
export const head = style({
  backgroundColor: '#262626cc !custom',
  borderBottomColor: 'border',
  borderBottomStyle: 'solid',
  borderBottomWidth: '1px !custom',
  fontWeight: 'semibold',
  paddingBlock: 2,
  paddingInline: 4,
  textAlign: 'start',
  whiteSpace: 'nowrap',
})

/** A body cell. */
export const cell = style({
  borderBottomColor: 'border',
  borderBottomStyle: 'solid',
  borderBottomWidth: '1px !custom',
  paddingBlock: 2,
  paddingInline: 4,
})
