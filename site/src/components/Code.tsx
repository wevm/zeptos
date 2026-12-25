/**
 * Renders a Markdown code fence with the build's Shiki markup and a copy button. The landing uses
 * it for its code too.
 * @module
 */
import { isValidElement, type ReactNode } from 'react'
import { Copy } from './Copy.tsx'

/** Renders a `<pre>` from Markdown. */
export function Code(props: Code.Props) {
  const children = props.children
  if (!isValidElement<Code.Element>(children)) return <pre>{children}</pre>

  const source = children.props.children?.replace(/\n$/, '') ?? ''
  const language = /language-([\w-]+)/.exec(children.props.className ?? '')?.[1]
  return (
    <Block
      html={children.props['data-html']}
      text={children.props['data-text'] ?? source}
      title={language}
    />
  )
}

export declare namespace Code {
  type Props = { children?: ReactNode }

  /** Properties of the `<code>` inside `<pre>`, with the build's markup. */
  type Element = {
    children?: string
    className?: string | undefined
    'data-html'?: string | undefined
    'data-text'?: string | undefined
  }
}

/** A code panel: a title bar, the code, and a copy button. */
export function Block(props: Block.Props) {
  return (
    <div className="code">
      <div className="code-title">
        <span>{props.title ?? 'text'}</span>
        <Copy label="Copy code" text={props.text} />
      </div>
      <pre>
        {props.html ? (
          // Shiki rendered these lines during the build, from authored source.
          <code dangerouslySetInnerHTML={{ __html: props.html }} />
        ) : (
          <code>{props.text}</code>
        )}
      </pre>
    </div>
  )
}

export declare namespace Block {
  type Props = {
    /** Highlighted markup of the lines. */
    html?: string | undefined
    /** The source, for copying. */
    text: string
    /** The label in the title bar, such as a language or a file name. */
    title?: string | undefined
  }
}
