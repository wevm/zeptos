# Agent frameworks against zeptos, 2026-12-10

Seven agent frameworks ran the harness metrics beside zc, the Zig SDK, and the TypeScript package. Each framework drives one agent with a `bash` tool, as its quickstart builds one, against `zc-mock`, which answers at once. Every time and every byte below is the framework's own.

The machine: Linux x86_64, 4 vCPU Intel Xeon at 2.60 GHz, Node v26.13.1, Python 3.13.5, zeptos at `3976f35` plus this change. The values are medians of five runs.

```sh
# Install each framework into its own prefix, then run the rows five times
zig build frameworks -Dmetrics-frameworks=$HOME/metrics-frameworks
zig build metrics -Dmetrics-only=zc,zig-sdk,zeptos-ts,ai-sdk,mastra,openai-agents,langchain,pydantic-ai,openai-agents-py,langchain-py -Dmetrics-frameworks=$HOME/metrics-frameworks
```

| Row | Language | Packages |
| --- | --- | --- |
| AI SDK | TypeScript | ai 7.1.4, @ai-sdk/anthropic 4.0.119, zod 4.6.7 |
| Mastra | TypeScript | @mastra/core 1.89.0, @ai-sdk/anthropic 4.0.119, zod 4.6.7 |
| OpenAI Agents | TypeScript | @openai/agents 0.23.2, zod 4.6.7 |
| LangChain | TypeScript | langchain 1.6.11, @langchain/anthropic 1.6.8, @langchain/core 1.5.4 |
| Pydantic AI | Python | pydantic-ai-slim[anthropic] 2.80.0 |
| OpenAI Agents | Python | openai-agents 0.27.0 |
| LangChain | Python | langchain 1.5.3, langchain-anthropic 1.9.0 |

## Over a five-turn session, zeptos costs 8 to 50 times less per turn

Each row runs five turns of one session, each a `printf` call and an answer, and every later request carries the turns before it. The frameworks, the Zig SDK, and the TypeScript package run the session in one process. zc resumes its session from the journal in a new process for each turn, so its numbers include five startups.

| Per turn, 5 turns | zc | Zig SDK | zeptos (TS) | AI SDK | Mastra | OpenAI Agents | LangChain | Pydantic AI | OpenAI Agents (Py) | LangChain (Py) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Wall time | 12.0 ms | 7.37 ms | 18.0 ms | 68.3 ms | 179 ms | 118 ms | 154 ms | 387 ms | 298 ms | 440 ms |
| CPU time | 8.22 ms | 6.54 ms | 28.2 ms | 98.2 ms | 234 ms | 154 ms | 204 ms | 386 ms | 298 ms | 436 ms |
| Peak memory | 3.4 MB | 6.8 MB | 59.7 MB | 125 MB | 234 MB | 157 MB | 225 MB | 125 MB | 111 MB | 133 MB |

The AI SDK row is the median of four runs, after its driver moved to `responseMessages`. The check that one request holds all five calls caught the driver first: the deprecated `response.messages` holds only the last step, so each turn dropped the calls before it.

## zeptos uses one to two orders of magnitude less CPU and memory

A one-word turn costs zc 3.0 ms of CPU and 3.0 MB of memory. The cheapest framework, the AI SDK, costs 342 ms and 110 MB. The TypeScript package on wasm costs 76.6 ms and 53.0 MB, of which an empty Node script takes about 41 MB.

| Metric | zc | Zig SDK | zeptos (TS) | AI SDK | Mastra | OpenAI Agents | LangChain | Pydantic AI | OpenAI Agents (Py) | LangChain (Py) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Startup | 0.56 ms | n/a | n/a | 180 ms | 559 ms | 421 ms | 558 ms | 1697 ms | 758 ms | 1896 ms |
| Time to first token | 4.91 ms | 3.58 ms | 39.9 ms | 266 ms | 697 ms | 431 ms | 616 ms | 1550 ms | 1077 ms | 1612 ms |
| Render | 0.38 ms | 0.37 ms | 2.28 ms | 25.3 ms | 23.0 ms | 9.95 ms | 9.15 ms | 23.0 ms | 330 ms | 11.2 ms |
| Tail | 1.83 ms | 0.92 ms | 5.67 ms | 39.6 ms | 56.8 ms | 39.9 ms | 33.5 ms | 293 ms | 506 ms | 286 ms |
| Tool round trip | 6.06 ms | 4.78 ms | 12.7 ms | 40.2 ms | 59.3 ms | 39.0 ms | 27.2 ms | 30.9 ms | 351 ms | 16.2 ms |
| CPU time, one turn | 3.01 ms | 4.00 ms | 76.6 ms | 342 ms | 881 ms | 578 ms | 812 ms | 1822 ms | 1247 ms | 1871 ms |
| Peak memory, one turn | 3.0 MB | 6.1 MB | 53.0 MB | 110 MB | 196 MB | 134 MB | 213 MB | 124 MB | 110 MB | 133 MB |
| Install size | 2.9 MB | 2.9 MB | 5.2 MB | 20.1 MB | 89.0 MB | 73.8 MB | 79.0 MB | 55.4 MB | 59.4 MB | 85.7 MB |
| Time per step | 6.50 ms | 5.25 ms | 6.17 ms | 10.8 ms | 23.0 ms | 16.6 ms | 21.4 ms | 45.6 ms | 62.3 ms | 58.8 ms |
| CPU per step | 4.92 ms | 4.92 ms | 7.72 ms | 14.8 ms | 31.7 ms | 21.3 ms | 27.9 ms | 45.4 ms | 62.2 ms | 58.4 ms |
| Peak memory, 50 steps | 3.8 MB | 7.1 MB | 64.7 MB | 135 MB | 256 MB | 168 MB | 229 MB | 125 MB | 111 MB | 134 MB |
| 64-call batch | 302 ms | 261 ms | 283 ms | 205 ms | 284 ms | 247 ms | 234 ms | 115 ms | 585 ms | 187 ms |
| Peak memory, 64 calls | 3.8 MB | 6.6 MB | 61.5 MB | 122 MB | 222 MB | 151 MB | 216 MB | 127 MB | 112 MB | 135 MB |
| Time per step, 29 MiB history | 71.6 ms | 56.2 ms | 64.1 ms | 84.1 ms | 42.9 ms | 177 ms | 114 ms | 156 ms | 201 ms | 175 ms |
| Peak memory, 29 MiB history | 103 MB | 100 MB | 578 MB | 471 MB | 393 MB | 613 MB | 529 MB | 238 MB | 229 MB | 265 MB |

The CPU rows count the harness and every child it reaped, so each step includes about 1 ms for the `printf` shell. Install size counts a file hard-linked into two prefixes once in each, since uv links one cached copy into every Python prefix.

## Six frameworks beat zc on the 64-call batch, and Mastra on the large history

Every framework but OpenAI Agents (Py) sends the request with all 64 results sooner than zc's 302 ms, and Pydantic AI does it in 115 ms. Mastra takes 42.9 ms per step of the 29 MiB history, against 71.6 ms for zc. These rows are the open speed targets for zeptos.

## Frameworks recover from errors but not from cut streams or fleets

| Check | zeptos | AI SDK | Mastra | OpenAI Agents | LangChain | Pydantic AI | OpenAI Agents (Py) | LangChain (Py) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Recovers from a 429 | pass | pass | pass | pass | pass | pass | pass | pass |
| Recovers from a 500 | pass | pass | pass | pass | pass | pass | pass | pass |
| Recovers from a cut stream | pass | pass | pass | fail | fail | fail | fail | fail |
| Finishes a retry storm | pass | fail | pass | fail | pass | fail | fail | fail |
| Retries out of lockstep | pass | n/a | pass | n/a | pass | n/a | n/a | n/a |
| Compacts a full context | pass | fail | fail | fail | fail | fail | fail | fail |

- **Cut stream.** The provider SDKs retry a request that fails, but not a stream that closes after its 200. Only the AI SDK and Mastra start the call again.
- **Storm.** Eight processes share eight 429s, so a session that retries fast takes refusals meant for others. Five rows end at least one session on a 429, the AI SDK after its three attempts.
- **Compaction.** No framework compacts by default. Pydantic AI has a `compact` option and LangChain a summarization middleware. The rows measure each framework as its quickstart configures it.
