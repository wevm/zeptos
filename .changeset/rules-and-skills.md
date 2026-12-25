---
'zeptos': patch
---

Added the rules and skills of a repository and its user to `zeptos exec` and `zeptos serve`, which read `AGENTS.md`, `CLAUDE.md`, and `SKILL.md` files unless `--no-rules` is set, and `rules` to `workspace()`, which reads them in a client's sessions.
