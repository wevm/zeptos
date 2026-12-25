/**
 * Lets Node run the TypeScript sources directly: a relative `.js` import that doesn't exist
 * resolves to the `.ts` file beside it, as TypeScript resolves it.
 * @module
 */
import { registerHooks } from 'node:module'

registerHooks({
  resolve(specifier, context, next) {
    try {
      return next(specifier, context)
    } catch (error) {
      if (!specifier.startsWith('.') || !specifier.endsWith('.js')) throw error
      return next(`${specifier.slice(0, -3)}.ts`, context)
    }
  },
})
