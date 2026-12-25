/**
 * Builds the playground's React page into `dist`, which `server.ts` serves. zyzz compiles the
 * components' styles into one stylesheet. `pnpm dev` serves the page with hot reload and sends
 * `/api` to a server started with `pnpm server`.
 * @module
 */
import react from '@vitejs/plugin-react'
import { defineConfig } from 'vite'
import { zyzz } from 'zyzz/vite'

/** The Vite configuration of the page. */
export default defineConfig({
  plugins: [zyzz({ exclude: ['server.ts'], include: ['src'], reset: true }), react()],
  server: { proxy: { '/api': `http://127.0.0.1:${process.env.PORT ?? 4477}` } },
})
