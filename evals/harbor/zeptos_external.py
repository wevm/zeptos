"""Harbor external agent: `zeptos exec` runs on the host and its tool calls run in the task container.

Load it with `harbor run --agent evals.harbor.zeptos_external:ZeptosExternal` and
`PYTHONPATH=.` from the repository root. The brain, `zeptos exec`, runs on the host with the
provider key from the host environment. Each tool call goes to `zeptos hand --stdio` started in
the trial's main container with `docker exec -i`, so the key, the base URL, and the model
traffic never enter the container, and the agent cannot read them.

`--hand` serves the codex harness only, since only that harness places a hand, so the
model is `openai/<model>`. The container needs a `zeptos` built for it (`ZEPTOS_BINARY`,
default `zig-out/bin/zeptos`), and the host runs `ZEPTOS_HOST_BINARY` (the same default). The
trajectory is written on the host into the trial's agent log directory.

Harbor's Docker environment names the compose project after the trial's session id
(`harbor/environments/docker/docker.py`, Harbor 0.27.0), so the main container is the one
labeled with that project and the service `main`.
"""

import asyncio
import json
import os
import shlex
import subprocess
from pathlib import Path

from harbor.agents.base import BaseAgent
from harbor.environments.base import BaseEnvironment
from harbor.environments.docker.docker import _sanitize_docker_compose_project_name
from harbor.models.agent.context import AgentContext

_REMOTE_BINARY = "/installed-agent/zeptos"

# The host variables `zeptos exec` reads for the OpenAI lane, the only ones it is given.
_PASSED_ENV = (
    "PATH",
    "HOME",
    "ZEPTOS_OPENAI_API_KEY",
    "ZEPTOS_OPENAI_BASE_URL",
    "OPENAI_API_KEY",
    "OPENAI_BASE_URL",
    "ZEPTOS_CONNECT_TIMEOUT_MS",
    "ZEPTOS_FIRST_BYTE_TIMEOUT_MS",
    "ZEPTOS_STALL_TIMEOUT_MS",
)


def main_container(session_id: str) -> str:
    """The id of the trial's main container."""
    out = subprocess.run(
        [
            "docker", "ps", "-q",
            "--filter", f"label=com.docker.compose.project={_sanitize_docker_compose_project_name(session_id)}",
            "--filter", "label=com.docker.compose.service=main",
        ],
        check=True, capture_output=True, text=True,
    ).stdout.split()
    if len(out) != 1:
        raise RuntimeError(f"expected one main container for {session_id}, found {len(out)}")
    return out[0]


class ZeptosExternal(BaseAgent):
    """zeptos's brain on the host, its hand in the task container."""

    @staticmethod
    def name() -> str:
        return "zeptos-external"

    def version(self) -> str | None:
        host = os.environ.get("ZEPTOS_HOST_BINARY", "zig-out/bin/zeptos")
        out = subprocess.run([host, "--version"], capture_output=True, text=True).stdout
        return out.strip().removeprefix("zeptos ") or None

    async def setup(self, environment: BaseEnvironment) -> None:
        binary = Path(os.environ.get("ZEPTOS_BINARY", "zig-out/bin/zeptos"))
        if not binary.is_file():
            raise FileNotFoundError(f"no zeptos binary at {binary}: run zig build or set ZEPTOS_BINARY")
        await environment.exec(f"mkdir -p {Path(_REMOTE_BINARY).parent}", user="root")
        await environment.upload_file(binary, _REMOTE_BINARY)
        await environment.exec(f"chmod 755 {_REMOTE_BINARY}", user="root")

    async def run(self, instruction: str, environment: BaseEnvironment, context: AgentContext) -> None:
        if environment.type().value != "docker":
            raise ValueError("zeptos-external reaches the container with docker exec, so it needs the docker environment")
        provider, _, model = (self.model_name or "").partition("/")
        if provider != "openai" or not model:
            raise ValueError("zeptos-external runs the codex harness, so the model is openai/<model>")

        container = main_container(environment.session_id)
        workdir = environment.task_env_config.workdir
        hand = ["docker", "exec", "-i", *(["-w", workdir] if workdir else []), container, _REMOTE_BINARY, "hand", "--stdio"]
        trajectory = self.logs_dir / "trajectory.json"
        argv = [
            os.environ.get("ZEPTOS_HOST_BINARY", "zig-out/bin/zeptos"),
            "exec", "--ephemeral", "--harness", "codex", "-m", model,
            "--hand", shlex.join(hand),
            "--trajectory", str(trajectory),
            instruction,
        ]
        env = {name: value for name in _PASSED_ENV if (value := os.environ.get(name)) is not None}
        process = await asyncio.create_subprocess_exec(
            *argv, env=env, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
        )
        output, _ = await process.communicate()
        (self.logs_dir / "zeptos.txt").write_bytes(output)
        if trajectory.is_file():
            metrics = json.loads(trajectory.read_text()).get("final_metrics") or {}
            context.n_input_tokens = metrics.get("total_prompt_tokens")
            context.n_output_tokens = metrics.get("total_completion_tokens")
        if process.returncode != 0:
            raise RuntimeError(f"zeptos exec exited {process.returncode}: {output.decode(errors='replace')[-2000:]}")
