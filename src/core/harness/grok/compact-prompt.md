The context is almost full. Write a handover for the agent that continues this session. It will see the user's recent prompts and your handover, and none of the replies, tool calls, or results above.

Do not call tools. Reply with the handover alone, and cover:

- The goal, and every requirement and limit the user set, with later corrections in place of what they replaced.
- What is done: each file created or changed, by path, and what changed in it.
- What was learned: the commands that work, the errors met and their causes, and the approaches that failed and why.
- The state now: what was in progress, what is verified, and what is not.
- The next step, and what remains after it.

Keep exact paths, names, commands, and error texts. If an earlier handover is above, carry over what still holds. Leave out what the next agent can read from the files in seconds.
