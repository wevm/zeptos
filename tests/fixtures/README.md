# Recorded provider exchanges

Recorded Anthropic and OpenAI exchanges in `anthropic/` and `openai/`. Each file is a JSON array of `{request, response}` exchanges that `zeptos-mock` replays in order. `request.body` is null in the source fixtures, so replay checks the method and path, and `tools/mock` applies the provider contract rules to the body the engine sent.

## Structured output in `anthropic/`

Hand-written on 2026-12-05 from the Messages event shapes of `hello.json` and `tool.json`, for structured output (`specs/001-turn` L7 and L8). `zig build capture` also runs Claude Code 2.1.325 against `structured-output.json` with `--json-schema` and the schema in `schemas/structured-output.json`.

- `structured-output.json`: a text reply, then a `StructuredOutput` call whose `population` is a string, then a valid call with `{"city": "Paris", "population": 2100000}`.
- `structured-output-enforce.json`: a text reply, then another text reply.
- `structured-output-errors.json`: five `StructuredOutput` calls that break each keyword of the scenario's schema, then a valid one. Written on 2026-12-25. ajv 8.20.0 gave the errors to expect.

## Schemas in `schemas/`

Hand-written on 2026-12-05 for `zeptos exec --output-schema`. They sit apart from `anthropic/`, where every file is an exchange array that `zeptos-mock` loads.

- `structured-output.json`: an object of a string `city` and an integer `population`, both required, with no other property.
- `structured-output-pattern.json`: a schema with `pattern`, which zeptos does not apply.
- `structured-output-ref.json`: a schema whose `$ref` names its map of properties, which is no schema.

## Journals in `journal/`

They sit apart from `zeptos/`, where every file is an exchange array that `zeptos-mock` loads.

- `0.0.13.json`: the rows of `journal/s` that npm's `zeptos@0.0.13` wrote for `zeptos/look-twice.json` with a `look` of effect `none`, in base64. The session stopped during the second call. That version ran each such call as a batch alone.

## `ollama/`

Real exchanges with Ollama 0.40.26 serving `qwen2.5:0.5b` on CPU, recorded on 2026-12-28. A proxy (`.amp/in/orb-backup/recproxy.py` in the recording orb) recorded them between `zeptos exec --orchestration direct --ephemeral -m qwen2.5:0.5b` with the generic harness and Ollama's `/v1/chat/completions`. Each exchange keeps the request body zeptos sent. Both ran in `/tmp/ollrec`, a directory with `notes.txt` (`one`, `two`, `three`).

`tests/replay/replay.zig` (`provider_cases`) replays each and requires the same request bodies, after naming the workdir, date, and machine, and the same stdout. A third case replays `ping.json` through `zeptos exec --provider ollama`, which makes `ollama` a built-in provider of `bindings/zig/core/catalog.zig`.

- `ping.json`: `"Reply with the single word pong."`, answered `pong`.
- `tools.json`: `"Use the exec_command tool to print notes.txt, then tell me its second line."`: one `exec_command` call of `cat notes.txt`, then `The second line of the notes.txt file is "two".` A run before it answered `"one"`, which the model got wrong.
