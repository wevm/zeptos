/**
 * Reads the build's Markdown twins once, for server modules. Client modules must not import it, so
 * page bundles leave the Markdown out.
 * @module
 */

/** Markdown twins, keyed by docs path. */
export const pages = __MARKDOWN__
