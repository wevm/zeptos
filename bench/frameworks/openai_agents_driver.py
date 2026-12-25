"""The OpenAI Agents SDK (Python) row of the harness metrics.

One agent with a `bash` function tool on the Responses API, its text streamed to stdout, as the
SDK's quickstart builds it. The environment points the OpenAI client at the mock, and tracing is
off, so nothing leaves loopback. `--version` loads the framework and exits, so the startup row
measures its import.
"""

import asyncio
import subprocess
import sys

from agents import Agent, Runner, function_tool, set_tracing_disabled
from openai.types.responses import ResponseTextDeltaEvent

if sys.argv[1:2] == ["--version"]:
    print("openai-agents", Runner.__name__)
    sys.exit(0)

set_tracing_disabled(True)


@function_tool
def bash(command: str) -> str:
    """Runs a shell command and returns its output."""
    run = subprocess.run(["/bin/sh", "-c", command], capture_output=True, text=True)
    return run.stdout + run.stderr


agent = Agent(
    name="metrics",
    instructions="You are a coding agent.",
    model="gpt-5-codex",
    tools=[bash],
)


# `--turns N` runs N turns in one session, each prompt numbered so the mock routes it.
TURNS = int(sys.argv[2]) if sys.argv[1:2] == ["--turns"] else 1
PROMPT = sys.argv[-1]


def turn_prompt(n: int) -> str:
    """Returns the prompt of turn `n`, numbered when the session runs several."""
    return PROMPT if TURNS == 1 else f"{PROMPT} {n}"


async def main() -> None:
    history = []
    for n in range(1, TURNS + 1):
        message = {"role": "user", "content": turn_prompt(n)}
        result = Runner.run_streamed(agent, [*history, message], max_turns=100)
        async for event in result.stream_events():
            data = event.data if event.type == "raw_response_event" else None
            if isinstance(data, ResponseTextDeltaEvent):
                sys.stdout.write(data.delta)
                sys.stdout.flush()
        sys.stdout.write("\n")
        history = result.to_input_list()


asyncio.run(main())
