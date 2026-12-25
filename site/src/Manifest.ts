/**
 * Reads the build's docs manifest once, so bundles hold one copy of it.
 * @module
 */

// Vite inlines a `define` at every reference, so other modules read the manifest through here.
/** Page titles, descriptions, and headings, keyed by docs path. */
export const pages = __DOCS__.pages
