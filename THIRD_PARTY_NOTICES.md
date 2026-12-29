# Third-party notices

This repository holds data and code from the projects below, under their licenses.

## models.dev

The provider definitions in `src/core/providers.zig`, and the provider index each binding generates from them, come from [anomalyco/models.dev](https://github.com/anomalyco/models.dev).

```text
MIT License

Copyright (c) 2025 models.dev

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## OpenCode

The recorded provider replies in `tests/fixtures/providers` come from [anomalyco/opencode](https://github.com/anomalyco/opencode).

```text
MIT License

Copyright (c) 2025 opencode

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## vercel-labs/fx

The files below derive from [vercel-labs/fx](https://github.com/vercel-labs/fx) at `1ed36dddc3dd25ccc94058116834dd34a07baee6`, Copyright 2025 Vercel, Inc., under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0). zeptos changed them as each file's comments state.

- `src/core/protocol/openai_chat.zig`: the Chat Completions stream reducer and request writer.
- `src/summary.zig`: the generic harness's compaction request and summary message.
- `src/workspace/rules.zig`: the generic harness's rules files and their size limit.
- `specs/013-login/tla/Login.tla`: the login refresh model.
- `tests/oracle/openai-chat`: reducer and writer outputs recorded from that revision.
- `tests/fixtures/openai-chat`: the streams those outputs come from.
