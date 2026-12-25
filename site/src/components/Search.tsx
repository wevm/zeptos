/**
 * The docs search: a field in the sidebar that opens a dialog, also on `⌘K` or `/`. The index
 * loads as its own chunk on first use, and results link to pages and their sections.
 * @module
 */
import { useNavigate } from '@tanstack/react-router'
import MiniSearch, { type SearchResult } from 'minisearch'
import { useEffect, useRef, useState } from 'react'
import * as Search from '../Search.ts'

type Result = SearchResult & Pick<Search.Document, 'href' | 'title' | 'titles' | 'type'>

/** The search field and its dialog. */
export function Field() {
  const [open, setOpen] = useState(false)

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      const typing = (event.target as HTMLElement).closest('input, textarea')
      if (
        (event.key === 'k' && (event.metaKey || event.ctrlKey)) ||
        (event.key === '/' && !typing)
      ) {
        event.preventDefault()
        setOpen(true)
      }
    }
    addEventListener('keydown', onKey)
    return () => removeEventListener('keydown', onKey)
  }, [])

  return (
    <>
      <button className="search-field" onClick={() => setOpen(true)} type="button">
        <span>Search</span>
        <kbd>⌘K</kbd>
      </button>
      {open && <Dialog onClose={() => setOpen(false)} />}
    </>
  )
}

function Dialog(props: { onClose: () => void }) {
  const [index, setIndex] = useState<MiniSearch<Search.Document>>()
  const [query, setQuery] = useState('')
  const [selected, setSelected] = useState(0)
  const dialog = useRef<HTMLDialogElement>(null)
  const navigate = useNavigate()

  useEffect(() => {
    dialog.current?.showModal()
    let current = true
    void import('virtual:search-index').then((module) => {
      if (current) setIndex(MiniSearch.loadJSON(module.default, Search.options))
    })
    return () => {
      current = false
    }
  }, [])

  const results = (index && query.trim() ? index.search(query) : []).slice(0, 8) as Result[]

  const go = (result: Result | undefined) => {
    if (!result) return
    props.onClose()
    const [to = '', hash = ''] = result.href.split('#')
    void navigate({ hash, to })
  }

  return (
    <dialog className="search" onClose={props.onClose} ref={dialog}>
      <input
        aria-label="Search the docs"
        autoFocus
        onChange={(event) => {
          setQuery(event.target.value)
          setSelected(0)
        }}
        onKeyDown={(event) => {
          if (event.key === 'ArrowDown') setSelected((i) => Math.min(i + 1, results.length - 1))
          else if (event.key === 'ArrowUp') setSelected((i) => Math.max(i - 1, 0))
          else if (event.key === 'Enter') go(results[selected])
          else return
          event.preventDefault()
        }}
        placeholder="Search the docs"
        spellCheck={false}
        value={query}
      />
      {query.trim() !== '' && (
        <ul>
          {results.length === 0 && <li className="search-empty">No results for “{query}”.</li>}
          {results.map((result, i) => (
            <li key={result.href}>
              <a
                aria-selected={i === selected}
                href={result.href}
                onClick={(event) => {
                  event.preventDefault()
                  go(result)
                }}
                onMouseEnter={() => setSelected(i)}
              >
                <span>{result.title}</span>
                {result.titles.length > 0 && <small>{result.titles.join(' › ')}</small>}
              </a>
            </li>
          ))}
        </ul>
      )}
    </dialog>
  )
}
