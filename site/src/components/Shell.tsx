/**
 * The site's header and footer, shared by the landing and the docs. The landing's header leaves
 * the logo out, since its hero leads with it.
 * @module
 */
import { Link } from './Link.tsx'
import * as Logo from './Logo.tsx'

const links = [
  ['Docs', '/docs/introduction/overview'],
  ['TypeScript', '/docs/introduction/usage#typescript'],
  ['Zig', '/docs/introduction/usage#zig'],
  ['GitHub', 'https://github.com/wevm/zeptos'],
] as const

/** The header: the logo on every page but the landing, and the section links. */
export function Header(props: Header.Props) {
  return (
    <header className="header" data-home={props.home}>
      {!props.home && (
        <Link className="wordmark" href="/">
          <Logo.Mark size={16} />
          zeptos
        </Link>
      )}
      <nav aria-label="Site">
        {links.map((link) => (
          <Link
            aria-current={props.current === link[0] ? 'page' : undefined}
            href={link[1]}
            key={link[0]}
          >
            {link[0]}
          </Link>
        ))}
      </nav>
    </header>
  )
}

export declare namespace Header {
  type Props = {
    /** The section link to mark as current, such as `Docs`. */
    current?: string | undefined
    /** Whether the header sits on the landing. */
    home?: boolean | undefined
  }
}

/** The footer: the licenses and the project links. */
export function Footer() {
  return (
    <footer className="footer">
      <span>MIT or Apache-2.0</span>
      <span>
        <a href="https://github.com/wevm">wevm</a> ·{' '}
        <a href="https://github.com/wevm/zeptos">GitHub</a> · <Link href="/llms.txt">llms.txt</Link>
      </span>
    </footer>
  )
}
