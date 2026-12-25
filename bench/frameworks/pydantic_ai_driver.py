"""The Pydantic AI row of the harness metrics.

One agent with a `bash` tool on the Anthropic model, its text streamed to stdout, as Pydantic
AI's agent guide builds it. `--version` loads the framework and exits, so the startup row
measures its import.
"""

import asyncio
import os
import subprocess
import sys

from pydantic_ai import (
    Agent,
    AgentRunResultEvent,
    PartDeltaEvent,
    PartStartEvent,
    TextPart,
    TextPartDelta,
)
from pydantic_ai.models.anthropic import AnthropicModel
from pydantic_ai.providers.anthropic import AnthropicProvider
from pydantic_ai.usage import UsageLimits

if sys.argv[1:2] == ["--version"]:
    print("pydantic-ai", Agent.__name__)
    sys.exit(0)

provider = AnthropicProvider(
    base_url=os.environ["METRICS_BASE_URL"],
    api_key=os.environ.get("METRICS_API_KEY", "sk-metrics"),
)
agent = Agent(AnthropicModel("claude-haiku-5-5", provider=provider))


@agent.tool_plain
def bash(command: str) -> str:
    """Runs a shell command and returns its output."""
    run = subprocess.run(["/bin/sh", "-c", command], capture_output=True, text=True)
    return run.stdout + run.stderr


def text_of(event: object) -> str:
    """Returns the text an event streams, or nothing for other events."""
    if isinstance(event, PartStartEvent) and isinstance(event.part, TextPart):
        return event.part.content
    if isinstance(event, PartDeltaEvent) and isinstance(event.delta, TextPartDelta):
        return event.delta.content_delta
    return ""


# `--turns N` runs N turns in one session, each prompt numbered so the mock routes it.
TURNS = int(sys.argv[2]) if sys.argv[1:2] == ["--turns"] else 1
PROMPT = sys.argv[-1]


def turn_prompt(n: int) -> str:
    """Returns the prompt of turn `n`, numbered when the session runs several."""
    return PROMPT if TURNS == 1 else f"{PROMPT} {n}"


async def main() -> None:
    # The long scenario makes 51 requests, past the default limit of 50. `run_stream` ends the
    # run at the first text it streams, so a reply with text before its tool call would end it.
    limits = UsageLimits(request_limit=200)
    history = []
    for n in range(1, TURNS + 1):
        run = agent.run_stream_events(
            turn_prompt(n), message_history=history, usage_limits=limits
        )
        async with run as events:
            async for event in events:
                if isinstance(event, AgentRunResultEvent):
                    history = event.result.all_messages()
                text = text_of(event)
                if text:
                    sys.stdout.write(text)
                    sys.stdout.flush()
        sys.stdout.write("\n")


asyncio.run(main())
