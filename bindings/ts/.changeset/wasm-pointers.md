---
'zeptos': patch
---

Read wasm pointers past 2 GiB as unsigned in every module bridge, where they threw a `RangeError` or read the wrong bytes.
