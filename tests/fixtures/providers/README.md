# Recorded provider replies

139 replies of 21 hosts that serve Chat Completions, in `<host>/<name>.json`. Each file is an array of `{request, response}` exchanges in the format `zeptos-mock` replays, with the request body the recorded client sent.

They come from the recordings under `packages/ai/test/fixtures/recordings` of [anomalyco/opencode](https://github.com/anomalyco/opencode) at `16cf4bee32b7d609fbd7e6116464d10e2fff60dc`, under the MIT license (`THIRD_PARTY_NOTICES.md`). The import kept each exchange with status 200 whose path ends in `/chat/completions`, dropped its headers but `content-type`, and named the Azure resource `example`. Reply bytes are unchanged otherwise.

`zig build recordings` runs a session of the Zig SDK on each one (`tests/recordings/recordings.zig`). Never edit a file by hand.
