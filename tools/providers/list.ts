/**
 * Writes a models.dev checkout as the one JSON file `zig build providers -Dmodels=FILE` imports:
 * `bun tools/providers/list.ts CHECKOUT FILE`. The checkout needs `bun install` first.
 * @module
 */
const [checkout, file] = Bun.argv.slice(2)
const { generateCatalog } = await import(`${checkout}/packages/core/src/generate.ts`)
const { providers } = await generateCatalog(checkout)
await Bun.write(file!, JSON.stringify(providers))
