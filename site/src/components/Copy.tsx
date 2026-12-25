/**
 * A button that copies a command and confirms it in place for a moment.
 * @module
 */
import { type ReactNode, useState } from 'react'

export function Copy(props: { children?: ReactNode; label?: string; text: string }) {
  const [copied, setCopied] = useState(false)
  return (
    <button
      aria-label={props.label ?? `Copy ${props.text}`}
      className="copy"
      data-copied={copied}
      onClick={() => {
        void navigator.clipboard?.writeText(props.text)
        setCopied(true)
        setTimeout(() => setCopied(false), 1200)
      }}
      type="button"
    >
      <svg aria-hidden height="14" viewBox="0 0 16 16" width="14">
        {copied ? (
          <path d="M3 8.5l3 3 7-7" fill="none" stroke="currentColor" strokeWidth="1.5" />
        ) : (
          <>
            <rect
              fill="none"
              height="9"
              stroke="currentColor"
              strokeWidth="1.3"
              width="9"
              x="5.5"
              y="5.5"
            />
            <path d="M10.5 3.5v-2h-9v9h2" fill="none" stroke="currentColor" strokeWidth="1.3" />
          </>
        )}
      </svg>
      {props.children}
    </button>
  )
}
