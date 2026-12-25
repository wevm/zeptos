/**
 * Assistant text as Markdown that renders while it streams, as AI Elements' `Response` does with
 * Streamdown: an unfinished fence, list, or emphasis still draws, and finished blocks do not render
 * again. Fenced code renders as a Code Block, as shadcn's `apps/v4/components/markdown.tsx` does.
 * Streamdown's other elements carry Tailwind classes, so each one is replaced by a zyzz-styled
 * element with the same values here.
 * @module
 */
import type { ComponentProps, ReactNode } from 'react'
import { Streamdown } from 'streamdown'
import { CodeBlock } from './elements.tsx'
import * as styles from './Markdown.styles.ts'

type Props<tag extends keyof React.JSX.IntrinsicElements> = ComponentProps<tag> & { node?: unknown }

/** Keeps a renderer's own props, without the hast node react-markdown passes along. */
function own<tag extends keyof React.JSX.IntrinsicElements>(props: Props<tag>) {
  const {
    node: _node,
    className: _className,
    ...rest
  } = props as Props<tag> & { className?: string }
  return rest
}

function language(className: string | undefined) {
  return /language-(\S+)/.exec(className ?? '')?.[1] ?? ''
}

const components = {
  a: (props: Props<'a'>) => (
    <a {...own(props)} rel="noreferrer" target="_blank" {...styles.link()} />
  ),
  blockquote: (props: Props<'blockquote'>) => <blockquote {...own(props)} {...styles.quote()} />,
  code: (props: Props<'code'>) => {
    // Streamdown's `pre` marks fenced code with `data-block`. Inline code stays inline.
    if (!('data-block' in props)) return <code {...own<'code'>(props)} {...styles.inlineCode()} />
    return (
      <CodeBlock copy lineNumbers size="default" title={language(props.className) || 'text'}>
        {typeof props.children === 'string' ? props.children : ''}
      </CodeBlock>
    )
  },
  h1: (props: Props<'h1'>) => <h1 {...own(props)} {...styles.h1()} />,
  h2: (props: Props<'h2'>) => <h2 {...own(props)} {...styles.h2()} />,
  h3: (props: Props<'h3'>) => <h3 {...own(props)} {...styles.h3()} />,
  h4: (props: Props<'h4'>) => <h4 {...own(props)} {...styles.h4()} />,
  hr: (props: Props<'hr'>) => <hr {...own(props)} {...styles.rule()} />,
  li: (props: Props<'li'>) => <li {...own(props)} {...styles.item()} />,
  ol: (props: Props<'ol'>) => <ol {...own(props)} {...styles.ordered()} />,
  p: (props: Props<'p'>) => <p {...own(props)} {...styles.paragraph()} />,
  strong: (props: Props<'strong'>) => <strong {...own(props)} {...styles.strong()} />,
  table: (props: Props<'table'>) => (
    <div {...styles.tableWrap()}>
      <table {...own(props)} {...styles.table()} />
    </div>
  ),
  td: (props: Props<'td'>) => <td {...own(props)} {...styles.cell()} />,
  th: (props: Props<'th'>) => <th {...own(props)} {...styles.head()} />,
  ul: (props: Props<'ul'>) => <ul {...own(props)} {...styles.unordered()} />,
}

/** Markdown for a reply. While `streaming`, an unfinished last block still renders. */
export function Markdown(props: { streaming?: boolean; text: string }): ReactNode {
  return (
    <Streamdown
      components={components}
      controls={false}
      isAnimating={!!props.streaming}
      mode={props.streaming ? 'streaming' : 'static'}
      {...styles.root()}
    >
      {props.text}
    </Streamdown>
  )
}
