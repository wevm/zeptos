/**
 * The landing: the logo, one line of pitch, the install command, and the agent at the center,
 * then what zeptos is, the code that runs the agent, and the features with links into the docs.
 * @module
 */
import { createFileRoute } from '@tanstack/react-router'
import { useState } from 'react'
import html from 'virtual:home'
import { Agent } from '../components/Agent.tsx'
import { Block } from '../components/Code.tsx'
import { Copy } from '../components/Copy.tsx'
import { Link } from '../components/Link.tsx'
import * as Logo from '../components/Logo.tsx'
import { Footer, Header } from '../components/Shell.tsx'
import * as Head from '../Head.ts'
import * as Home from '../Home.ts'

export const Route = createFileRoute('/')({
  component: Page,
  head: () => Head.page({ ...Head.home, path: '/' }),
})

const managers = [
  ['npm', 'npm i zeptos'],
  ['pnpm', 'pnpm i zeptos'],
  ['bun', 'bun i zeptos'],
] as const

function Page() {
  const [manager, setManager] = useState(0)
  const command = managers[manager]?.[1] ?? 'npm i zeptos'
  return (
    <div className="page">
      <Header home />
      <main className="home">
        <section className="hero">
          <h1 className="lockup">
            <Logo.Mark size={44} />
            zeptos
          </h1>
          <p className="tagline">Tiny, fast coding agents in Zig.</p>
          <div className="install">
            <div className="install-tabs" role="tablist">
              {managers.map((entry, i) => (
                <button
                  aria-selected={i === manager}
                  key={entry[0]}
                  onClick={() => setManager(i)}
                  role="tab"
                  type="button"
                >
                  {entry[0]}
                </button>
              ))}
            </div>
            <div className="install-line">
              <span aria-hidden>$</span> <b>{command}</b>
              <Copy text={command} />
            </div>
          </div>
          <Agent />
        </section>

        <section className="prose">
          <p>
            zeptos is an agent kernel in Blood: one engine that runs durable coding-agent sessions
            against any model provider, driven from TypeScript, Zig, C, and WebAssembly.
          </p>
          <p>
            The engine does no I/O. Hosts own the network, files, and processes, so the same code
            runs in the <code>zeptos</code> binary, on a server, and in the window above.
          </p>
          <p>
            Sessions survive a crash. A tool call cut off by a kill ends with an interrupted result
            instead of running twice.
          </p>
          <p>
            It sends Claude Code's and Codex CLI's own prompts and tools, captured from each client.
          </p>
        </section>

        <section className="section">
          <h2>The agent above, in full</h2>
          <p className="lede">
            The window runs <code>zeptos/lite</code> on <code>zeptos.wasm</code> in this tab. Only
            the model is scripted.
          </p>
          <Block html={html} text={Home.demo} title="agent.ts" />
        </section>

        <section className="section">
          <h2>What it does</h2>
          <ul className="features">
            {Home.features.map((feature) => (
              <li key={feature.title}>
                <Link href={`/docs/${feature.path}`}>{feature.title}</Link>
                <span>
                  {feature.text
                    .split(/(`[^`]+`)/)
                    .map((part, i) =>
                      part.startsWith('`') ? <code key={i}>{part.slice(1, -1)}</code> : part,
                    )}
                </span>
              </li>
            ))}
          </ul>
          <p className="more">
            <Link href="/docs/introduction/overview">Read the docs →</Link>
          </p>
        </section>
      </main>
      <Footer />
    </div>
  )
}
