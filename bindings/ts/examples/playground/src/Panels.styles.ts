/**
 * Styles for `Panels.tsx`, translated from shadcn's base-rhea `sidebar`: a group with its label and
 * action, `h-8 text-sm` menu buttons, a sub-menu with a left border for nested agents, and
 * the footer that holds the account rows.
 * @module
 */
import { style } from './theme.ts'

/** A side panel. */
export const panel = style({
  boxSizing: 'border-box',
  color: 'foreground',
  display: 'flex',
  flexDirection: 'column',
  height: '100% !custom',
  minHeight: 0,
  overflowY: 'auto',
  padding: 2,
  paddingTop: 'max(0.5rem, env(safe-area-inset-top)) !custom',
})

/** A group of menu entries. */
export const group = style({
  display: 'flex',
  flexDirection: 'column',
  minWidth: 0,
  position: 'relative',
})

/** A group's label. */
export const groupLabel = style({
  alignItems: 'center',
  borderRadius: 'xl',
  color: 'sidebarForeground70',
  display: 'flex',
  flexShrink: 0,
  height: 8,
  paddingInline: 3,
  typography: 'label.12.strong',
})

/** The button beside a group's label. */
export const groupAction = style({
  ':hover': { backgroundColor: 'sidebarAccent' },
  alignItems: 'center',
  backgroundColor: 'transparent',
  border: 'none',
  borderRadius: 'xl',
  color: 'foreground',
  cursor: 'pointer',
  display: 'flex',
  height: 5,
  justifyContent: 'center',
  padding: 0,
  position: 'absolute',
  right: 1,
  top: 1.5,
  width: 5,
  '@media (pointer: coarse)': { height: 8, right: 0, top: 0, width: 8 },
})

/** The agent filter stays quieter than a menu entry. */
export const visibility = style({
  ':hover': { color: 'foreground' },
  backgroundColor: 'transparent',
  border: 'none',
  color: 'mutedForeground',
  cursor: 'pointer',
  height: 8,
  marginLeft: 'auto',
  padding: 0,
  typography: 'label.12',
})

/** A list of menu entries. */
export const menu = style({ display: 'flex', flexDirection: 'column', gap: 0.5, minWidth: 0 })

const button = {
  ':hover': { backgroundColor: 'sidebarAccent' },
  alignItems: 'center',
  backgroundColor: 'transparent',
  border: 'none',
  borderRadius: 'xl',
  color: 'foreground',
  cursor: 'pointer',
  display: 'flex',
  font: 'inherit !custom',
  gap: 2,
  minWidth: 0,
  overflow: 'hidden',
  textAlign: 'left',
  width: '100% !custom',
  selectors: {
    '&[data-active]': { backgroundColor: 'sidebarAccent', fontWeight: 'medium' },
  },
} as const

/** One menu entry. */
export const menuButton = style({
  ...button,
  height: 8,
  paddingInline: 3,
  typography: 'label.14',
  '@media (pointer: coarse)': { height: 10 },
})

/** A nested menu entry. */
export const subButton = style({
  ...button,
  height: 7,
  paddingInline: 3,
  typography: 'label.14',
  '@media (pointer: coarse)': { height: 10 },
})

/** A menu entry's text. */
export const menuText = style({
  flex: 1,
  minWidth: 0,
  overflow: 'hidden',
  textOverflow: 'ellipsis',
  whiteSpace: 'nowrap',
})

/** An entry with its nested entries. */
export const branch = style({ display: 'flex', flexDirection: 'column', minWidth: 0 })

/** The nested entries of a branch. */
export const sub = style({
  borderLeftColor: 'sidebarBorder',
  borderLeftStyle: 'solid',
  borderLeftWidth: '1px !custom',
  display: 'flex',
  flexDirection: 'column',
  gap: 1,
  marginInline: 3.5,
  minWidth: 0,
  paddingBlock: 0.5,
  paddingInline: 2.5,
})

/** An entry's status. */
export const status = style({ color: 'mutedForeground', flexShrink: 0, typography: 'label.12' })

/** A hint under a group. */
export const hint = style({
  color: 'mutedForeground',
  margin: 0,
  paddingBlock: 1,
  paddingInline: 3,
  typography: 'label.12',
})

/** The panel's footer. */
export const footer = style({
  display: 'flex',
  flexDirection: 'column',
  gap: 1,
  marginTop: 'auto',
  paddingBottom: 'max(0rem, env(safe-area-inset-bottom)) !custom',
  paddingTop: 2,
})

/** The sign-in buttons in the footer. */
export const accounts = style({
  display: 'grid',
  gap: 2,
  gridTemplateColumns: '1fr 1fr !custom',
  paddingInline: 1,
})

/** The field that takes a pasted login code. */
export const paste = style({ display: 'flex', flexDirection: 'column', gap: 2, paddingInline: 3 })

/** The paste field's buttons. */
export const pasteActions = style({ display: 'flex', gap: 1, justifyContent: 'flex-end' })

/** An error in the panel. */
export const error = style({
  color: 'destructive',
  overflowWrap: 'anywhere',
  paddingInline: 3,
  typography: 'label.12',
})
