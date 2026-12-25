/**
 * Styles for `Composer.tsx` and the Voice button around AI Elements' Prompt Input: the column it
 * sits in, its file chips (AI Elements' small Attachment), and the remote hand fields.
 * @module
 */
import { style } from './theme.ts'

/** The composer box. */
export const wrap = style({
  boxSizing: 'border-box',
  display: 'grid',
  gap: 2,
  marginInline: 'auto',
  maxWidth: '48rem !custom',
  paddingBottom: 'max(1rem, env(safe-area-inset-bottom)) !custom',
  paddingInline: 'max(1rem, env(safe-area-inset-left), env(safe-area-inset-right)) !custom',
  width: '100% !custom',
})

/** Hides an element, such as the file input. */
export const hidden = style({ display: 'none' })

/** Fills the space between the left and right controls. */
export const spacer = style({ flex: 1 })

/** The model menu button. */
export const model = style({
  maxWidth: '10rem !custom',
  overflow: 'hidden',
  textOverflow: 'ellipsis',
})

/** Muted text. */
export const muted = style({ color: 'mutedForeground' })

/** An error under the composer. */
export const error = style({
  color: 'destructive',
  overflowWrap: 'anywhere',
  paddingInline: 1,
  typography: 'label.13',
})

/** An attachment in its `xs` size: `rounded-xl border bg-card px-1.5 py-1 text-xs`. */
export const file = style({
  alignItems: 'center',
  backgroundColor: 'card',
  borderColor: 'border',
  borderRadius: 'xl',
  borderStyle: 'solid',
  borderWidth: '1px !custom',
  color: 'foreground',
  display: 'flex',
  gap: 1.5,
  maxWidth: '100% !custom',
  minWidth: 0,
  paddingBlock: 1,
  paddingInline: 1.5,
  typography: 'label.12.strong',
})

/** An attachment's name. */
export const fileName = style({
  overflow: 'hidden',
  textOverflow: 'ellipsis',
  whiteSpace: 'nowrap',
})

/** The button that removes an attachment. */
export const fileRemove = style({
  ':hover': { color: 'foreground' },
  alignItems: 'center',
  backgroundColor: 'transparent',
  border: 'none',
  borderRadius: 'xl',
  color: 'mutedForeground',
  cursor: 'pointer',
  display: 'flex',
  padding: 0.5,
})

/** The fields of a remote hand. */
export const remote = style({ display: 'flex', gap: 2 })

/** The voice button's label. */
export const voiceLabel = style({ typography: 'label.13' })

/** The voice's error text. */
export const voiceError = style({
  color: 'destructive',
  maxWidth: '12rem !custom',
  overflow: 'hidden',
  textOverflow: 'ellipsis',
  typography: 'label.12',
  whiteSpace: 'nowrap',
})
