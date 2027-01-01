/**
 * Scripts for the pure cores behind `probe_*` (tools/differential/probes/probe_cores.c). A script for a core with a
 * state holds its settings and a random walk of events, where the likely events come often enough to
 * reach the rare states. `words` counts the plans and failures that the walks reached.
 * @module
 */
import * as Attachments from './internal/cores/Attachments.ts'
import * as Catalog from './internal/cores/Catalog.ts'
import * as Cells from './internal/cores/Cells.ts'
import * as Classify from './internal/cores/Classify.ts'
import * as Compaction from './internal/cores/Compaction.ts'
import * as Digest from './internal/cores/Digest.ts'
import * as Events from './internal/cores/Events.ts'
import * as Hooks from './internal/cores/Hooks.ts'
import * as Journal from './internal/cores/Journal.ts'
import * as Price from './internal/cores/Price.ts'
import * as Queue from './internal/cores/Queue.ts'
import * as Record from './internal/cores/Record.ts'
import * as Retry from './internal/cores/Retry.ts'
import * as Tools from './internal/cores/Tools.ts'
import * as Turn from './internal/cores/Turn.ts'

import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = []
export const prefix = 'probe'
export const words = /\b(?:Plan|Refusal|Answer|Timer|Kind|Reason)\.[A-Za-z]+/g

const scripts = {
  attachments: Attachments.script,
  catalog: Catalog.script,
  cells: Cells.script,
  classify: Classify.script,
  compaction: Compaction.script,
  digest: Digest.script,
  events: Events.script,
  hooks: Hooks.script,
  journal: Journal.script,
  price: Price.script,
  queue: Queue.script,
  record: Record.script,
  retry: Retry.script,
  tools: Tools.script,
  turn: Turn.script,
}

export function* calls(random: Random.Random): Iterable<Module.Call> {
  const only = process.env['ZEPTOS_CORE']
  const names = (Object.keys(scripts) as (keyof typeof scripts)[]).filter((name) => !only || name === only)

  while (true) {
    const name = random.pick(names)
    yield { name, returns: 'result', values: [scripts[name](random)] }
  }
}
