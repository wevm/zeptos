"""Harbor agent that runs `zeptos exec` in the task container and keeps its ATIF trajectory.

Load it with `harbor run --agent evals.harbor.zeptos:Zeptos` and `PYTHONPATH=.` from the
repository root. The adapter uploads a built `zeptos` (`ZEPTOS_BINARY`, default
`zig-out/bin/zeptos`), runs the instruction once with `--ephemeral`, and has `zeptos` write
`trajectory.json` into the agent's log directory, which Harbor syncs to the trial.

The model names a provider the way Harbor's other agents do: `anthropic/<model>` runs the
claude harness, `openai/<model>` the codex harness, and `ollama/<model>` the catalog's
Ollama route. The provider's key and base URL pass through from the host environment
under the names `zeptos` reads (`ZEPTOS_ANTHROPIC_API_KEY`, `ANTHROPIC_API_KEY`, and so on).

`--ak max_depth=N` passes `--max-depth N`, so the model can start an agent tree N levels
deep (claude harness only). Without it the run has no tree, as `zeptos exec` has none by default.
A tree runs direct tool calls, where `zeptos exec` otherwise runs Code Mode, so a comparison of
depths 0 and 2 passes `--ak orchestration=direct` to both.

Shape after Harbor 0.27.0's fx adapter (`harbor/agents/installed/fx.py`): install puts the
binary in place, run executes one command, and the trajectory backfills the context.
"""

import json
import os
import shlex
from pathlib import Path

from harbor.agents.installed.base import BaseInstalledAgent, CliFlag, with_prompt_template
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext
from harbor.models.trial.paths import EnvironmentPaths

_REMOTE_BINARY = "/installed-agent/zeptos"

# The variables `zeptos` reads for each provider, passed through when the host sets them.
_PASSED_ENV = (
    "ZEPTOS_ANTHROPIC_API_KEY",
    "ZEPTOS_ANTHROPIC_BASE_URL",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_BASE_URL",
    "ZEPTOS_OPENAI_API_KEY",
    "ZEPTOS_OPENAI_BASE_URL",
    "OPENAI_API_KEY",
    "OPENAI_BASE_URL",
    "ZEPTOS_OLLAMA_BASE_URL",
    "ZEPTOS_CONNECT_TIMEOUT_MS",
    "ZEPTOS_FIRST_BYTE_TIMEOUT_MS",
    "ZEPTOS_STALL_TIMEOUT_MS",
)


def model_flags(model_name: str) -> list[str]:
    """The `zeptos exec` flags that select the harness and model for a Harbor model name."""
    provider, _, model = model_name.partition("/")
    if not model:
        provider, model = "anthropic", model_name
    if provider == "anthropic":
        return ["-m", model]
    if provider == "openai":
        return ["--harness", "codex", "-m", model]
    if provider == "ollama":
        return ["--provider", "ollama", "-m", model]
    raise ValueError(f"zeptos runs anthropic/, openai/, or ollama/ models, not {model_name}")


class Zeptos(BaseInstalledAgent):
    """zeptos's `zeptos exec`, one run per trial."""

    CLI_FLAGS = [
        CliFlag("max_depth", cli="--max-depth", type="int"),
        CliFlag("orchestration", cli="--orchestration", type="enum", choices=["code-mode", "direct"]),
    ]

    @staticmethod
    def name() -> str:
        return "zeptos"

    def get_version_command(self) -> str | None:
        return f"{_REMOTE_BINARY} --version"

    def parse_version(self, stdout: str) -> str:
        return stdout.strip().removeprefix("zeptos ")

    async def install(self, environment: BaseEnvironment) -> None:
        binary = Path(os.environ.get("ZEPTOS_BINARY", "zig-out/bin/zeptos"))
        if not binary.is_file():
            raise FileNotFoundError(f"no zeptos binary at {binary}: run zig build or set ZEPTOS_BINARY")
        await environment.upload_file(binary, _REMOTE_BINARY)
        await self.exec_as_root(environment, command=f"chmod 755 {_REMOTE_BINARY}")

    @with_prompt_template
    async def run(self, instruction: str, environment: BaseEnvironment, context: AgentContext) -> None:
        if not self.model_name:
            raise ValueError("zeptos needs a model, such as anthropic/claude-opus-5-5")
        env = {name: value for name in _PASSED_ENV if (value := self._get_env(name)) is not None}
        trajectory = (EnvironmentPaths.agent_dir / "trajectory.json").as_posix()
        argv = [_REMOTE_BINARY, "exec", "--ephemeral", "--trajectory", trajectory, *model_flags(self.model_name), *shlex.split(self.build_cli_flags()), instruction]
        output = (EnvironmentPaths.agent_dir / "zeptos.txt").as_posix()
        await self.exec_as_agent(
            environment,
            command=f"{shlex.join(argv)} < /dev/null 2>&1 | tee {shlex.quote(output)}; exit ${{PIPESTATUS[0]}}",
            env=env,
        )

    def populate_context_post_run(self, context: AgentContext) -> None:
        path = self.logs_dir / "trajectory.json"
        if not path.is_file():
            return
        metrics = json.loads(path.read_text()).get("final_metrics") or {}
        context.n_input_tokens = metrics.get("total_prompt_tokens")
        context.n_output_tokens = metrics.get("total_completion_tokens")
