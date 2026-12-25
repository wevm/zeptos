# Harbor smoke fixtures

`codex-keyless-hello.json` is `tests/fixtures/zeptos/codex-exec-echo.json` from this repository with the `exec_command` arguments of its first exchange replaced. The command writes `hello.py` only when the container environment holds no variable that names `api_key` or `openai`. `write-greeting` thus scores 1 only when the provider key stayed on the host. The second exchange keeps its original bytes.
