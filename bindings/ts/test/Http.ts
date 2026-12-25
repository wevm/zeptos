/**
 * Serves a client's `server.fetch` on a real socket, and breaks the network on request: it drops a
 * request before the handler, drops the answer after it, or cuts every open connection.
 * @module
 */
import * as Http from 'node:http'
import type * as Net from 'node:net'
import * as Stream from 'node:stream'
import { WebSocketServer } from 'ws'

/** A running HTTP server. */
export type Server = {
  /** Closes the server and its connections. */
  close(): Promise<void>
  /** Cuts every open connection. */
  cut(): void
  /**
   * Decides what happens to each request: `before` drops it, `after` runs the handler and drops
   * its answer.
   */
  fault: ((request: Request) => 'after' | 'before' | undefined) | undefined
  /** How many WebSockets it accepted. */
  sockets: number
  /** The server's origin. */
  url: string
}

/** The part of `client.server` that a host serves. */
export type Handler = {
  /** Serves an accepted WebSocket. */
  connect(socket: WebSocket, options: { headers: Headers }): unknown
  /** Answers one request. */
  fetch(request: Request): Promise<Response>
}

/** Listens on a free port and answers with `handler`, over HTTP and WebSockets. */
export async function serve(handler: Handler): Promise<Server> {
  const sockets = new Set<Net.Socket>()
  const listener = Http.createServer((incoming, outgoing) => {
    void (async () => {
      const ended = new AbortController()
      outgoing.on('close', () => ended.abort())
      const request = new Request(`${server.url}${incoming.url}`, {
        headers: incoming.headers as Record<string, string>,
        method: incoming.method!,
        signal: ended.signal,
        ...(incoming.method === 'GET'
          ? {}
          : { body: Stream.Readable.toWeb(incoming) as ReadableStream, duplex: 'half' }),
      } as RequestInit)
      const fault = server.fault?.(request)
      if (fault === 'before') return incoming.socket.destroy()
      const response = await handler.fetch(request)
      if (fault === 'after') return incoming.socket.destroy()
      outgoing.writeHead(response.status, Object.fromEntries(response.headers))
      if (!response.body) return outgoing.end()
      for await (const chunk of response.body)
        if (!outgoing.write(chunk))
          await new Promise((resolve) => outgoing.once('drain', resolve).once('close', resolve))
      outgoing.end()
    })().catch(() => incoming.socket.destroy())
  })
  const upgrades = new WebSocketServer({ noServer: true })
  listener.on('upgrade', (incoming, socket, head) => {
    const headers = new Headers(incoming.headers as Record<string, string>)
    if (server.fault?.(new Request(`${server.url}${incoming.url}`, { headers })))
      return socket.destroy()
    upgrades.handleUpgrade(incoming, socket, head, (accepted) => {
      server.sockets++
      handler.connect(accepted as unknown as WebSocket, { headers })
    })
  })
  listener.on('connection', (socket) => {
    sockets.add(socket)
    socket.on('close', () => sockets.delete(socket))
  })
  await new Promise<void>((resolve) => listener.listen(0, '127.0.0.1', resolve))
  const { port } = listener.address() as Net.AddressInfo
  const server: Server = {
    async close() {
      server.cut()
      await new Promise((resolve) => listener.close(resolve))
    },
    cut() {
      for (const socket of sockets) socket.destroy()
    },
    fault: undefined,
    sockets: 0,
    url: `http://127.0.0.1:${port}`,
  }
  return server
}
