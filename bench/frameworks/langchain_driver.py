"""The LangChain (Python) row of the harness metrics.

One `create_agent` agent, which runs on LangGraph, with a `bash` tool on `ChatAnthropic`, its
tokens streamed to stdout, as LangChain's agent guide builds it. `--version` loads the framework
and exits, so the startup row measures its import.
"""

import os
import subprocess
import sys

from langchain.agents import create_agent
from langchain_anthropic import ChatAnthropic
from langchain_core.tools import tool

if sys.argv[1:2] == ["--version"]:
    print("langchain", create_agent.__name__)
    sys.exit(0)


@tool
def bash(command: str) -> str:
    """Runs a shell command and returns its output."""
    run = subprocess.run(["/bin/sh", "-c", command], capture_output=True, text=True)
    return run.stdout + run.stderr


model = ChatAnthropic(
    model="claude-haiku-5-5",
    base_url=os.environ["METRICS_BASE_URL"],
    api_key=os.environ.get("METRICS_API_KEY", "sk-metrics"),
)
# `--turns N` runs N turns in one session, each prompt numbered so the mock routes it.
TURNS = int(sys.argv[2]) if sys.argv[1:2] == ["--turns"] else 1
PROMPT = sys.argv[-1]


def turn_prompt(n: int) -> str:
    """Returns the prompt of turn `n`, numbered when the session runs several."""
    return PROMPT if TURNS == 1 else f"{PROMPT} {n}"


agent = create_agent(model, tools=[bash])
messages = []
for n in range(1, TURNS + 1):
    turn = [*messages, {"role": "user", "content": turn_prompt(n)}]
    for mode, data in agent.stream(
        {"messages": turn}, {"recursion_limit": 250}, stream_mode=["messages", "values"]
    ):
        # Anthropic replies stream as content blocks, so `text` joins their text parts.
        if mode == "messages" and data[0].type == "AIMessageChunk":
            sys.stdout.write(data[0].text)
            sys.stdout.flush()
        if mode == "values":
            messages = data["messages"]
    sys.stdout.write("\n")
