/**
 * Styles for `Chat.tsx`: the column AI Elements' Chat lays its messages in, and the attachment
 * chips over a person's turn.
 * @module
 */
import { style } from './theme.ts'

/** The area that scrolls the messages. */
export const scroller = style({
  flex: 1,
  minHeight: 0,
  overflowX: 'hidden',
  overflowY: 'auto',
  overscrollBehavior: 'contain',
})

/** The column the messages sit in. */
export const column = style({
  boxSizing: 'border-box',
  display: 'flex',
  flexDirection: 'column',
  gap: 6,
  marginInline: 'auto',
  maxWidth: '48rem !custom',
  paddingBlock: 8,
  paddingInline: 'max(1rem, env(safe-area-inset-left), env(safe-area-inset-right)) !custom',
  width: '100% !custom',
})

/** The attachment chips over a person's turn. */
export const files = style({
  display: 'flex',
  flexWrap: 'wrap',
  gap: 1.5,
  justifyContent: 'flex-end',
})

/** Attachment in its `xs` size: `rounded-xl border bg-card px-1.5 py-1 text-xs`. */
/** One attachment chip. */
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
  paddingBlock: 1,
  paddingInline: 1.5,
  typography: 'label.12.strong',
})

/** The blocks of one assistant turn. */
export const blocks = style({ display: 'flex', flexDirection: 'column', gap: 2 })

/** A draft word laid out unseen under its Skullet bone, so the bone takes the word's space. */
/** A placeholder line while a turn loads. */
export const bone = style({ color: 'transparent', position: 'relative', userSelect: 'none' })
