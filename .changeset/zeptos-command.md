---
'zeptos': patch
---

Renamed the `zc` command to `zeptos`, with its release assets (`zeptos-<arch>-<os>`), its Zig build artifacts, and its `ZC_` environment variables, which still apply when their `ZEPTOS_` names are unset. Sessions and logins stay in `~/.zeptos`, and `tools/install.sh` links an earlier `zc` to `zeptos`.

```diff
- ZC_ANTHROPIC_API_KEY=… zc exec 'Fix the failing test'
+ ZEPTOS_ANTHROPIC_API_KEY=… zeptos exec 'Fix the failing test'
- ssh HOST zc hand --stdio
+ ssh HOST zeptos hand --stdio
- b.installArtifact(zeptos.artifact("zc"));
+ b.installArtifact(zeptos.artifact("zeptos"));
```
