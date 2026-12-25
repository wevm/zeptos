/**
 * zeptos/transports: how requests reach a model vendor or a store server.
 * @module
 */
/** Sends each request with `fetch`. */
export { http } from './http.js'
/** Sends each request to a server client in this process. */
export { loopback } from './loopback.js'
/** Sends a session's requests to a store server over one WebSocket. */
export { socket } from './socket.js'
