# MasterClaude (master-claude)

A side panel for Claude Code that sends one task to other AI coding agents installed locally
(OpenAI Codex, Google Antigravity `agy`, xAI Grok, and a local llama.cpp model) through the
`ask-ai` skill (`~/.claude/skills/ask-ai/ask-ai.ps1`), shows each agent's progress and answer,
and puts a "verify these results" request in the prompt box so Claude can check them.

- Open it with `/master-claude`.
- Pick agents, a model and reasoning effort per agent, a role, optional files, and the task.
- Runs start in the background (`ask-ai.ps1 -Background`) and keep going if the panel closes;
  results live in `~/.claude/ask-ai/runs/<runId>/`.
- Read-only by default; "write" allows edits for a single agent.

Requires Windows PowerShell 5.1 and the ask-ai skill.
