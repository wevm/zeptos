/**
 * shadcn's AI Elements building blocks, copied from its base-rhea registry (`trace`, `message`,
 * `bubble`, `code-block`, `input-group`, `input`, `button`, `dropdown-menu`, `spinner`), the style
 * AI Elements' previews render with, keeping the same parts, props, and data attributes. Base UI's
 * Collapsible becomes a small context with the same open, default, and change props, and the
 * Tailwind classes become zyzz styles in `elements.styles.ts`.
 * @module
 */
import {
  createContext,
  useContext,
  useEffect,
  useRef,
  useState,
  type ComponentProps,
  type ReactNode,
} from 'react'
import * as styles from './elements.styles.ts'
import { Icon } from './Icon.tsx'

type Status = 'error' | 'pending' | 'running'

/** Renders a list of trace lines. */
export function Trace(props: { children: ReactNode }) {
  return (
    <div data-slot="trace" {...styles.trace()}>
      {props.children}
    </div>
  )
}

const InTrigger = createContext(false)

/** Renders one trace line with its status. */
export function TraceLine(props: { children: ReactNode; status?: Status | undefined }) {
  const inTrigger = useContext(InTrigger)
  return (
    <span
      data-slot="trace-line"
      data-status={props.status}
      {...styles.traceLine({ nested: inTrigger })}
    >
      {props.children}
    </span>
  )
}

/** Renders a trace line's icon. */
export function TraceIcon(props: { children: ReactNode }) {
  return (
    <span aria-hidden="true" data-slot="trace-icon" {...styles.traceIcon()}>
      {props.children}
    </span>
  )
}

/** Renders a trace line's title. */
export function TraceTitle(props: { children: ReactNode }) {
  return (
    <span data-slot="trace-title" {...styles.traceTitle()}>
      {props.children}
    </span>
  )
}

/** Renders a trace line's description. */
export function TraceDescription(props: { children: ReactNode }) {
  return (
    <span data-slot="trace-description" {...styles.traceDescription()}>
      {props.children}
    </span>
  )
}

type Collapsible = { open: boolean; setOpen: (open: boolean) => void }
const CollapsibleContext = createContext<Collapsible>({ open: false, setOpen: () => {} })

/** A row that expands, open on `defaultOpen`, or controlled through `open` and `onOpenChange`. */
export function TraceCollapsible(props: {
  children: ReactNode
  defaultOpen?: boolean
  onOpenChange?: (open: boolean) => void
  open?: boolean | undefined
}) {
  const [own, setOwn] = useState(props.defaultOpen ?? false)
  const open = props.open ?? own
  const setOpen = (next: boolean) => {
    setOwn(next)
    props.onOpenChange?.(next)
  }
  return (
    <CollapsibleContext.Provider value={{ open, setOpen }}>
      <div
        data-slot="trace-collapsible"
        data-open={open || undefined}
        {...styles.traceCollapsible()}
      >
        {props.children}
      </div>
    </CollapsibleContext.Provider>
  )
}

/** Renders the button that opens a trace line. */
export function TraceCollapsibleTrigger(props: { children: ReactNode }) {
  const collapsible = useContext(CollapsibleContext)
  return (
    <button
      aria-expanded={collapsible.open}
      data-slot="trace-collapsible-trigger"
      onClick={() => collapsible.setOpen(!collapsible.open)}
      type="button"
      {...styles.traceTrigger()}
    >
      <InTrigger.Provider value>{props.children}</InTrigger.Provider>
      <span aria-hidden="true" {...styles.traceIcon()}>
        <span {...styles.traceChevron()}>
          <Icon name="chevron.right" size={16} />
        </span>
      </span>
    </button>
  )
}

/**
 * The detail under a trigger. `keepMounted` keeps it in the page while closed, so nested rows keep
 * their state.
 */
export function TraceCollapsibleContent(props: { children: ReactNode; keepMounted?: boolean }) {
  const collapsible = useContext(CollapsibleContext)
  if (!collapsible.open && !props.keepMounted) return null
  return (
    <div data-slot="trace-collapsible-content" hidden={!collapsible.open}>
      <div {...styles.traceContent()}>{props.children}</div>
    </div>
  )
}

/** Renders a message row on one side. */
export function Message(props: { align?: 'end' | 'start'; children: ReactNode }) {
  return (
    <div
      data-align={props.align ?? 'start'}
      data-slot="message"
      {...styles.message({ align: props.align ?? 'start' })}
    >
      {props.children}
    </div>
  )
}

/** Renders a message's content. */
export function MessageContent(props: {
  align?: 'end' | 'start'
  children: ReactNode
  gap?: 'default' | 'loose'
}) {
  return (
    <div
      data-slot="message-content"
      {...styles.messageContent({ align: props.align ?? 'start', gap: props.gap ?? 'default' })}
    >
      {props.children}
    </div>
  )
}

/** A muted bubble, the variant AI Elements' Chat uses for the person's turns. */
export function Bubble(props: { children: ReactNode }) {
  return (
    <div data-slot="bubble" data-variant="muted" {...styles.bubble()}>
      <div data-slot="bubble-content" {...styles.bubbleContent()}>
        {props.children}
      </div>
    </div>
  )
}

/**
 * shadcn's Code Block. `sm` with wrapped text is how Chat's tool rows show output, and the default
 * size with line numbers and a copy button is how Markdown shows a fence.
 */
export function CodeBlock(props: {
  children: string
  copy?: boolean | undefined
  lineNumbers?: boolean | undefined
  size?: 'default' | 'sm' | undefined
  title?: string | undefined
  variant?: 'default' | 'destructive' | undefined
}) {
  const size = props.size ?? 'sm'
  const header = !!props.title || !!props.copy
  return (
    <div
      data-size={size}
      data-slot="code-block"
      {...styles.codeBlock({ size, variant: props.variant ?? 'default' })}
    >
      {header && (
        <div data-slot="code-block-header" {...styles.codeBlockHeader({ size })}>
          <span {...styles.codeBlockTitle()}>{props.title}</span>
          {props.copy && <CopyButton value={props.children} />}
        </div>
      )}
      <pre
        data-slot="code-block-content"
        tabIndex={0}
        {...styles.codeBlockContent({ header, size, wrap: !props.lineNumbers })}
      >
        {props.lineNumbers ? (
          <code {...styles.codeBlockNumbered()}>
            {props.children
              .replace(/\n$/, '')
              .split('\n')
              .map((line, index) => (
                <span data-slot="code-block-line" key={index} {...styles.codeBlockLine()}>
                  <span {...styles.codeBlockNumber()}>{index + 1}</span>
                  <span>{line || '\n'}</span>
                </span>
              ))}
          </code>
        ) : (
          props.children
        )}
      </pre>
    </div>
  )
}

/** Code Block's copy button: a ghost `icon-xs` button that shows a check for two seconds. */
function CopyButton(props: { value: string }) {
  const [copied, setCopied] = useState(false)
  return (
    <Button
      aria-label="Copy"
      onClick={() => {
        void navigator.clipboard.writeText(props.value).then(() => {
          setCopied(true)
          setTimeout(() => setCopied(false), 2000)
        })
      }}
      size="icon-xs"
      variant="ghost"
    >
      <Icon name={copied ? 'check' : 'copy'} size={14} />
    </Button>
  )
}

/** Renders a text input. */
export function Input(props: ComponentProps<'input'>) {
  return <input data-slot="input" {...props} {...styles.input()} />
}

/** Renders a field with addons. */
export function InputGroup(props: ComponentProps<'div'>) {
  return <div data-slot="input-group" role="group" {...props} {...styles.inputGroup()} />
}

/** Renders an addon of a field. */
export function InputGroupAddon(props: {
  align: 'block-end' | 'block-start'
  children: ReactNode
}) {
  return (
    <div
      data-align={props.align}
      data-slot="input-group-addon"
      role="group"
      {...styles.inputGroupAddon({ align: props.align })}
    >
      {props.children}
    </div>
  )
}

/** Renders the text area of a field. */
export function InputGroupTextarea(props: ComponentProps<'textarea'>) {
  return <textarea data-slot="input-group-control" {...props} {...styles.inputGroupTextarea()} />
}

/** shadcn's Button in the sizes and variants Prompt Input uses. */
export function Button(
  props: ComponentProps<'button'> & {
    size?: 'icon-sm' | 'icon-xs' | 'sm' | 'xs'
    variant?: 'default' | 'destructive' | 'ghost' | 'outline'
  },
) {
  const { size, variant, ...rest } = props
  return (
    <button
      data-slot="button"
      type="button"
      {...rest}
      {...styles.button({ size: size ?? 'sm', variant: variant ?? 'ghost' })}
    />
  )
}

/** Renders a spinner. */
export function Spinner(props: { size?: number }) {
  return (
    <span aria-label="Loading" data-slot="spinner" role="status" {...styles.spinner()}>
      <Icon name="loader.circle" size={props.size ?? 16} />
    </span>
  )
}

const MenuContext = createContext<{ close: () => void }>({ close: () => {} })

/**
 * shadcn's DropdownMenu as Prompt Input uses it: a trigger, and a popover of labels, radio items,
 * and separators that closes on a pick, a click outside, or Escape.
 */
export function DropdownMenu(props: {
  align?: 'end' | 'start'
  children: ReactNode
  side?: 'bottom' | 'top'
  trigger: (props: {
    'aria-expanded': boolean
    'aria-haspopup': 'menu'
    onClick: () => void
  }) => ReactNode
}) {
  const [open, setOpen] = useState(false)
  const ref = useRef<HTMLDivElement>(null)
  useEffect(() => {
    if (!open) return
    const outside = (event: PointerEvent) => {
      if (!ref.current?.contains(event.target as Node)) setOpen(false)
    }
    const escape = (event: KeyboardEvent) => event.key === 'Escape' && setOpen(false)
    document.addEventListener('pointerdown', outside)
    document.addEventListener('keydown', escape)
    return () => {
      document.removeEventListener('pointerdown', outside)
      document.removeEventListener('keydown', escape)
    }
  }, [open])
  return (
    <div data-slot="dropdown-menu" ref={ref} {...styles.menu()}>
      {props.trigger({
        'aria-expanded': open,
        'aria-haspopup': 'menu',
        onClick: () => setOpen(!open),
      })}
      {open && (
        <MenuContext.Provider value={{ close: () => setOpen(false) }}>
          <div
            data-slot="dropdown-menu-content"
            role="menu"
            {...styles.menuContent({ align: props.align ?? 'start', side: props.side ?? 'top' })}
          >
            {props.children}
          </div>
        </MenuContext.Provider>
      )}
    </div>
  )
}

/** Renders a label in a dropdown menu. */
export function DropdownMenuLabel(props: { children: ReactNode }) {
  return (
    <div data-slot="dropdown-menu-label" {...styles.menuLabel()}>
      {props.children}
    </div>
  )
}

/** An item that closes the menu when picked. `checked` marks the selected item of a radio group. */
export function DropdownMenuItem(props: {
  checked?: boolean
  children: ReactNode
  disabled?: boolean
  onSelect: () => void
  shortcut?: string | undefined
}) {
  const menu = useContext(MenuContext)
  return (
    <button
      aria-checked={props.checked}
      data-slot="dropdown-menu-radio-item"
      disabled={props.disabled}
      onClick={() => {
        props.onSelect()
        menu.close()
      }}
      role={props.checked === undefined ? 'menuitem' : 'menuitemradio'}
      type="button"
      {...styles.menuItem()}
    >
      {props.children}
      {props.shortcut && <span {...styles.menuShortcut()}>{props.shortcut}</span>}
      {props.checked && (
        <span {...styles.menuIndicator()}>
          <Icon name="check" size={16} />
        </span>
      )}
    </button>
  )
}

/** Renders a line between dropdown menu groups. */
export function DropdownMenuSeparator() {
  return <div data-slot="dropdown-menu-separator" role="separator" {...styles.menuSeparator()} />
}
