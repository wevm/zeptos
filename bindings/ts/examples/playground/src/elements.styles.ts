/**
 * Styles for `elements.tsx`, translated class by class from shadcn's base-rhea registry, the style
 * AI Elements' previews render with (`apps/v4/components/markdown.tsx` imports
 * `@/styles/base-rhea`),: `trace`, `message`, `bubble`, `code-block`, `input-group`, `button`, and
 * `spinner`. A Tailwind `data-[x]:` or `group-*` variant becomes a `selectors` entry on the same
 * data attribute.
 * @module
 */
import { keyframes } from 'zyzz/web'
import { style, variants } from './theme.ts'

const spin = keyframes({ from: { rotate: '0deg' }, to: { rotate: '360deg' } })

// The `shimmer` of shadcn: the text painted through a moving highlight derived from its own color.
const sweep = keyframes({
  from: { backgroundPosition: '200% 0' },
  to: { backgroundPosition: '-200% 0' },
})

/** A list of trace lines. */
export const trace = style({
  display: 'flex',
  flexDirection: 'column',
  gap: 2,
  minWidth: 0,
  width: '100% !custom',
})

/** One trace line, by status. */
export const traceLine = variants({
  base: {
    alignItems: 'center',
    display: 'flex',
    gap: 2,
    maxWidth: '100% !custom',
    minWidth: 0,
    transitionDuration: '150ms !custom',
    transitionProperty: 'color !custom',
    typography: 'label.14',
    width: 'fit-content !custom',
    selectors: {
      '&[data-status="error"]': { color: 'destructive' },
      '&[data-status="pending"]': { opacity: 0.6 },
    },
  },
  defaultVariants: { nested: false },
  // A line inside a trigger takes the trigger's color, so hovering the row brightens it.
  variants: { nested: { false: { color: 'mutedForeground' }, true: { color: 'inherit' } } },
})

/** A trace line's icon. */
export const traceIcon = style({
  alignItems: 'center',
  display: 'flex',
  flexShrink: 0,
  height: 4,
  justifyContent: 'center',
  width: 4,
})

/** A trace line's title. */
export const traceTitle = style({
  minWidth: 0,
  overflow: 'hidden',
  textOverflow: 'ellipsis',
  whiteSpace: 'nowrap',
  selectors: {
    [`${traceLine}[data-status="running"] &`]: {
      '@media (prefers-reduced-motion: no-preference)': {
        animationDuration: '2s !custom',
        animationIterationCount: 'infinite !custom',
        animationName: sweep,
        animationTimingFunction: 'linear !custom',
        backgroundClip: 'text !custom',
        backgroundImage:
          'linear-gradient(90deg, currentColor 40%, color-mix(in oklch, currentColor, white 60%) 50%, currentColor 60%) !custom',
        backgroundSize: '200% 100% !custom',
        color: 'transparent !custom',
      },
    },
  },
})

/** A trace line's description. */
export const traceDescription = style({
  color: 'mutedForeground70',
  flexShrink: 0,
  fontVariantNumeric: 'tabular-nums',
})

/** The button that opens a trace line. */
export const traceTrigger = style({
  ':hover': { color: 'foreground' },
  ':focus-visible': { boxShadow: '0 0 0 3px #7373734d !custom', outline: 'none' },
  alignItems: 'center',
  backgroundColor: 'transparent',
  border: 'none',
  borderRadius: 'lg',
  color: 'mutedForeground',
  cursor: 'pointer',
  display: 'flex',
  font: 'inherit !custom',
  gap: 1,
  maxWidth: '100% !custom',
  minWidth: 0,
  padding: 0,
  textAlign: 'left',
  transitionDuration: '150ms !custom',
  transitionProperty: 'color !custom',
  width: 'fit-content !custom',
  selectors: {
    '&:has([data-status="error"])': { color: 'destructive' },
  },
})

/** The trigger's chevron. */
export const traceChevron = style({
  transitionDuration: '150ms !custom',
  transitionProperty: 'transform !custom',
  selectors: {
    [`${traceTrigger}[aria-expanded="true"] &`]: { transform: 'rotate(90deg) !custom' },
  },
})

/** A trace line that opens. */
export const traceCollapsible = style({
  display: 'flex',
  flexDirection: 'column',
  minWidth: 0,
  width: '100% !custom',
})

/** The content of an open trace line. */
export const traceContent = style({
  borderLeftColor: 'border',
  borderLeftStyle: 'solid',
  borderLeftWidth: '1px !custom',
  color: 'mutedForeground',
  lineHeight: '1.625 !custom',
  marginBottom: 1,
  marginLeft: 'calc(0.5rem - 1px) !custom',
  marginTop: 2,
  minWidth: 0,
  overflowWrap: 'break-word',
  paddingLeft: 4,
  paddingRight: 1,
  typography: 'copy.14',
})

/** A message row, by side. */
export const message = variants({
  base: { display: 'flex', gap: 2, minWidth: 0, position: 'relative', width: '100% !custom' },
  defaultVariants: { align: 'start' },
  variants: { align: { end: { flexDirection: 'row-reverse' }, start: {} } },
})

/** A message's content, by side. */
export const messageContent = variants({
  base: {
    display: 'flex',
    flexDirection: 'column',
    gap: 2.5,
    minWidth: 0,
    overflowWrap: 'break-word',
    width: '100% !custom',
  },
  defaultVariants: { align: 'start', gap: 'default' },
  variants: {
    align: { end: { alignItems: 'flex-end' }, start: {} },
    gap: { default: {}, loose: { gap: 3 } },
  },
})

/** A person's message bubble. */
export const bubble = style({
  display: 'flex',
  flexDirection: 'column',
  gap: 1,
  maxWidth: '80% !custom',
  minWidth: 0,
  position: 'relative',
  width: 'fit-content !custom',
})

/** The bubble's text. */
export const bubbleContent = style({
  backgroundColor: 'muted',
  border: '1px solid transparent !custom',
  borderRadius: '3xl',
  color: 'foreground',
  lineHeight: '1.625 !custom',
  maxWidth: '100% !custom',
  minWidth: 0,
  overflow: 'hidden',
  overflowWrap: 'break-word',
  paddingBlock: 2.5,
  paddingInline: 3,
  typography: 'copy.14',
  whiteSpace: 'pre-wrap',
  width: 'fit-content !custom',
})

/** A code block. */
export const codeBlock = variants({
  base: {
    borderRadius: '2xl',
    display: 'flex',
    flexDirection: 'column',
    minWidth: 0,
    overflow: 'hidden',
    position: 'relative',
    width: '100% !custom',
  },
  defaultVariants: { size: 'default', variant: 'default' },
  variants: {
    size: { default: {}, sm: { borderRadius: 'xl' } },
    // `ring-1` is a 1px spread shadow, so it takes no layout space.
    variant: {
      default: {
        backgroundColor: 'muted',
        boxShadow: '0 0 0 1px #fafafa1a !custom',
        color: 'foreground',
      },
      destructive: {
        backgroundColor: 'muted',
        boxShadow: '0 0 0 1px #fafafa1a !custom',
        color: 'destructive',
      },
    },
  },
})

/** A code block's header. */
export const codeBlockHeader = variants({
  base: {
    alignItems: 'center',
    color: 'mutedForeground',
    display: 'flex',
    gap: 2,
    minWidth: 0,
    typography: 'label.14.strong',
  },
  defaultVariants: { size: 'default' },
  variants: {
    size: {
      default: { paddingInline: 4, paddingTop: 4 },
      sm: { paddingInline: 3, paddingTop: 3, typography: 'label.12.strong' },
    },
  },
})

/** A code block's title. */
export const codeBlockTitle = style({
  color: 'foreground',
  flex: 1,
  minWidth: 0,
  overflow: 'hidden',
  textOverflow: 'ellipsis',
  whiteSpace: 'nowrap',
})

/** A code block's code. */
export const codeBlockContent = variants({
  base: {
    lineHeight: '1.625 !custom',
    margin: 0,
    overflow: 'auto',
    textAlign: 'start',
    typography: 'label.14.mono',
    whiteSpace: 'pre',
  },
  defaultVariants: { header: false, size: 'default', wrap: true },
  variants: {
    // A header above the content shortens its top padding to `pt-2`, or `pt-1.5` when small.
    header: { false: {}, true: {} },
    size: {
      default: { padding: 4 },
      // Chat's tool rows add `max-h-64` to their small blocks.
      sm: { maxHeight: '16rem !custom', padding: 3, typography: 'label.12.mono' },
    },
    wrap: { false: {}, true: { overflowWrap: 'break-word', whiteSpace: 'pre-wrap' } },
  },
  compoundVariants: [
    { when: { header: true, size: 'default' }, style: { paddingTop: 2 } },
    { when: { header: true, size: 'sm' }, style: { paddingTop: 1.5 } },
  ],
})

/** A code block with line numbers. */
export const codeBlockNumbered = style({
  columnGap: 3,
  display: 'grid',
  gridTemplateColumns: 'auto 1fr !custom',
  lineHeight: 'inherit !custom',
  minWidth: 'max-content !custom',
})

/** One line of a code block. */
export const codeBlockLine = style({ display: 'contents' })

/** A line's number. */
export const codeBlockNumber = style({
  color: 'mutedForeground',
  minWidth: 6,
  textAlign: 'end',
  userSelect: 'none',
})

/** A field with addons. */
export const inputGroup = style({
  backgroundColor: 'input50',
  borderColor: 'transparent',
  borderRadius: '2xl',
  borderStyle: 'solid',
  borderWidth: '1px !custom',
  display: 'flex',
  flexDirection: 'column',
  minWidth: 0,
  position: 'relative',
  transitionDuration: '200ms !custom',
  transitionProperty: 'color, box-shadow !custom',
  width: '100% !custom',
  selectors: {
    '&:has([data-slot="input-group-control"]:focus-visible)': {
      borderColor: 'ring',
      boxShadow: '0 0 0 3px #7373734d !custom',
    },
  },
})

/** An addon of a field. */
export const inputGroupAddon = variants({
  base: {
    alignItems: 'center',
    color: 'mutedForeground',
    display: 'flex',
    gap: 2,
    justifyContent: 'flex-start',
    paddingBlock: 1.5,
    paddingInline: 2.5,
    typography: 'label.14.strong',
    width: '100% !custom',
  },
  defaultVariants: { align: 'block-end' },
  variants: {
    align: {
      'block-end': { order: 2, paddingBottom: 2 },
      'block-start': { flexWrap: 'wrap', order: 0, paddingTop: 2 },
    },
  },
})

/** The text area of a field. */
export const inputGroupTextarea = style({
  '::placeholder': { color: 'mutedForeground' },
  ':focus': { outline: 'none' },
  backgroundColor: 'transparent',
  border: 'none',
  color: 'foreground',
  fieldSizing: 'content',
  maxHeight: '12rem !custom',
  minHeight: 16,
  order: 1,
  paddingBlock: 2.5,
  paddingInline: 3,
  resize: 'none',
  typography: 'copy.14',
  width: '100% !custom',
  '@media (pointer: coarse)': { fontSize: '16px !custom' },
})

/** A text input. */
export const input = style({
  '::placeholder': { color: 'mutedForeground' },
  ':focus-visible': {
    borderColor: 'ring',
    boxShadow: '0 0 0 3px #7373734d !custom',
    outline: 'none',
  },
  backgroundColor: 'input50',
  borderColor: 'transparent',
  borderRadius: '2xl',
  borderStyle: 'solid',
  borderWidth: '1px !custom',
  boxSizing: 'border-box',
  color: 'foreground',
  height: 8,
  minWidth: 0,
  paddingBlock: 1,
  paddingInline: 2.5,
  transitionDuration: '200ms !custom',
  transitionProperty: 'color, box-shadow !custom',
  typography: 'label.14',
  width: '100% !custom',
  '@media (pointer: coarse)': { fontSize: '16px !custom' },
})

/** A button, by variant and size. */
export const button = variants({
  base: {
    ':disabled': { opacity: 0.5, pointerEvents: 'none' },
    ':focus-visible': {
      borderColor: 'ring',
      boxShadow: '0 0 0 3px #7373734d !custom',
      outline: 'none',
    },
    alignItems: 'center',
    backgroundClip: 'padding-box !custom',
    borderColor: 'transparent',
    borderRadius: '2xl',
    borderStyle: 'solid',
    borderWidth: '1px !custom',
    cursor: 'pointer',
    display: 'inline-flex',
    flexShrink: 0,
    font: 'inherit !custom',
    justifyContent: 'center',
    transitionDuration: '150ms !custom',
    transitionProperty: 'all !custom',
    typography: 'label.14',
    userSelect: 'none',
    whiteSpace: 'nowrap',
    selectors: {
      '&:active:not([aria-haspopup])': { transform: 'translateY(1px) !custom' },
    },
  },
  defaultVariants: { size: 'sm', variant: 'ghost' },
  variants: {
    // Button's `icon` (`size-8`) and `sm` (`h-7 px-3`), and InputGroupButton's `xs`
    // (`h-6 rounded-xl px-1.5`) and `icon-xs` (`size-6 rounded-xl`).
    size: {
      'icon-sm': { height: 8, padding: 0, width: 8 },
      'icon-xs': { borderRadius: 'xl', height: 6, padding: 0, width: 6 },
      sm: { gap: 1, height: 7, paddingInline: 3 },
      xs: { borderRadius: 'xl', gap: 1, height: 6, paddingInline: 1.5 },
    },
    variant: {
      default: {
        ':hover': { backgroundColor: 'primary80' },
        backgroundColor: 'primary',
        color: 'primaryForeground',
      },
      destructive: {
        ':hover': { backgroundColor: 'accent' },
        backgroundColor: 'destructiveTint',
        color: 'destructive',
      },
      ghost: {
        ':hover': { backgroundColor: 'muted', color: 'foreground' },
        backgroundColor: 'transparent',
        color: 'foreground',
        selectors: { '&[aria-expanded="true"]': { backgroundColor: 'muted' } },
      },
      outline: {
        ':hover': { backgroundColor: 'input30', color: 'foreground' },
        backgroundColor: 'transparent',
        borderColor: 'border',
        color: 'foreground',
        selectors: { '&[aria-expanded="true"]': { backgroundColor: 'muted' } },
      },
    },
  },
})

/** A spinner. */
export const spinner = style({
  animationDuration: '1s !custom',
  animationIterationCount: 'infinite !custom',
  animationName: spin,
  animationTimingFunction: 'linear !custom',
  display: 'inline-flex',
})

/** A dropdown menu. */
export const menu = style({ display: 'inline-flex', position: 'relative' })

/** A dropdown menu's popup. */
export const menuContent = variants({
  base: {
    backgroundColor: 'popover',
    borderRadius: '2xl',
    boxShadow: '0 0 0 1px #fafafa1a, 0 10px 15px -3px #0000001a, 0 4px 6px -4px #0000001a !custom',
    color: 'foreground',
    maxHeight: '20rem !custom',
    minWidth: 32,
    overflowX: 'hidden',
    overflowY: 'auto',
    padding: 1,
    position: 'absolute',
    zIndex: 50,
  },
  defaultVariants: { align: 'start', side: 'top' },
  variants: {
    align: { end: { right: 0 }, start: { left: 0 } },
    side: {
      bottom: { top: 'calc(100% + 0.25rem) !custom' },
      top: { bottom: 'calc(100% + 0.25rem) !custom' },
    },
  },
})

/** A label in a dropdown menu. */
export const menuLabel = style({
  color: 'mutedForeground',
  paddingBlock: 1,
  paddingInline: 2,
  typography: 'label.12',
})

/** An item of a dropdown menu. */
export const menuItem = style({
  ':disabled': { opacity: 0.5, pointerEvents: 'none' },
  ':focus-visible': { backgroundColor: 'accent', outline: 'none' },
  ':hover': { backgroundColor: 'accent' },
  alignItems: 'center',
  backgroundColor: 'transparent',
  border: 'none',
  borderRadius: 'xl',
  color: 'foreground',
  cursor: 'default',
  display: 'flex',
  font: 'inherit !custom',
  gap: 2,
  minHeight: 7,
  paddingBlock: 1.5,
  paddingLeft: 2,
  paddingRight: 8,
  position: 'relative',
  textAlign: 'left',
  typography: 'label.14',
  userSelect: 'none',
  whiteSpace: 'nowrap',
  width: '100% !custom',
})

/** An item's check mark. */
export const menuIndicator = style({
  alignItems: 'center',
  display: 'flex',
  pointerEvents: 'none',
  position: 'absolute',
  right: 3,
})

/** An item's shortcut text. */
export const menuShortcut = style({
  color: 'mutedForeground',
  letterSpacing: '0.1em',
  marginLeft: 'auto',
  typography: 'label.12',
})

/** A line between dropdown menu groups. */
export const menuSeparator = style({
  backgroundColor: 'borderHalf',
  height: '1px !custom',
  marginBlock: 1,
  marginInline: '-0.25rem !custom',
})
