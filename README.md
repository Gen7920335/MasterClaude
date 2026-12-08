# MasterClaude

English | [한국어](README.ko.md)

A Claude Code skill and plugin that delegates tasks to other AI coding agents (OpenAI Codex, Google Antigravity, xAI Grok, and a local llama.cpp model) and collects their answers. Claude acts as the orchestrator: it verifies each agent's response before summarizing it.

## Features

- **One request, several agents.** Send the same task to Codex, Antigravity, Grok and a local model in parallel, then get one verified summary of where they agree and disagree.
- **Switch the working AI from chat.** `모델교체` opens three choice cards (AI → model → reasoning effort); later tasks go to that AI until `모델원복` hands the work back to Claude. Works on desktop and in the mobile app.
- **Per-agent model and reasoning effort.** Pick models and effort for each agent per run, or set defaults in one config file.
- **Role presets.** Reviewer, planner and second-opinion prompts, extendable by adding a Markdown file.
- **Read-only by default.** Agents cannot edit files unless a single agent is explicitly given write access, optionally followed by a verification command.
- **Side panel.** `/master-claude` in the desktop app: pick an agent, watch progress, and send results to Claude for verification.
- **Full run records.** Every prompt, answer and log is saved per run for later review.

## Contents

| Path | Description |
|---|---|
| `skills/ask-ai/` | Delegation skill: `ask-ai.ps1`, CLI adapter config (`providers.json`), role prompts (`roles/`) |
| `plugins/master-claude/` | Side panel for the Claude Code desktop app (`/master-claude`) |
| `tools/` | Local LLM query helper (`ask-local.ps1`), GPU status logger (`gpu-log.ps1`) |

## Requirements

- Windows, PowerShell 5.1
- Claude Code
- At least one of the CLIs: `codex`, `agy`, `grok`
- For the local model: `llama-server` (llama.cpp) on `127.0.0.1:8080`. If `local.server` in `providers.json` names the executable and model, it is started for each request and stopped afterwards.

## Installation

**Skill**

```powershell
New-Item -ItemType Directory -Force "$HOME\.claude\skills\ask-ai" | Out-Null
Copy-Item -Recurse -Force .\skills\ask-ai\* "$HOME\.claude\skills\ask-ai"
```

**Panel plugin** (optional)

```text
/plugin marketplace add Gen7920335/MasterClaude
/plugin install master-claude@master-claude
```

The panel calls `~/.claude/skills/ask-ai/ask-ai.ps1`, so install the skill first.

## Usage

### Delegating from chat

Ask in natural language and the skill takes over.

```text
Have Codex review this function
Run all three and compare their opinions
```

### 모델교체 / 모델원복 (switch / restore)

| Command | Effect |
|---|---|
| `모델교체 [task]` | Pick the target with three choice cards (AI → model → reasoning effort). Later tasks go to that AI until `모델원복`. |
| `모델원복` | Stop delegating; Claude works directly again. |

The choice cards also work in the mobile app over Remote Control.

![모델교체 on mobile](docs/mobile.png)

### Running the script directly

```powershell
& "$HOME\.claude\skills\ask-ai\ask-ai.ps1" -To codex,agy -Role reviewer -Files .\app.ps1 -Prompt "Review this script"
```

| Option | Description |
|---|---|
| `-To` | `codex`, `agy`, `grok`, `local`, `all`. Multiple targets run in parallel |
| `-Prompt`, `-PromptFile` | The task |
| `-Role` | `default`, `reviewer`, `planner`, `second-opinion` |
| `-Files` | Reference files or folders (a folder adds the text files under it) |
| `-Model`, `-Effort` | Per target: `codex=gpt-6.2-sol,grok=grok-4.6` |
| `-Write`, `-Check` | Allow file edits (single target only); verification command run afterwards, with the same time limit |
| `-Background`, `-Cancel`, `-Show` | Run in the background, stop a run, show a past run |
| `-List`, `-Models`, `-Catalog` | Target status, model list, catalog (JSON) |
| `-Usage` | Remaining account limits of `codex` or `agy` (JSON) |

Reasoning effort depends on the model and is read from each CLI (`-Models` lists them): for example `low` to `ultra` for gpt-6.2-sol, `low` to `xhigh` for gemini-4-neon, `low` to `high` for Grok; `off`/`on` (thinking mode) for the local model. The panel offers only the efforts of the chosen model and follows the lists on **Refresh**.

### Panel

Open it with `/master-claude`. Choose one agent (pressing another replaces it; several agents at once are for the skill), its model, reasoning effort, role and files, then run. Once a model is chosen, the remaining account limits of that agent (Codex: 5-hour and weekly; agy: per model group) are shown beside it. Runs continue in the background; when they finish, **Ask Claude to verify** places a request to check the results in the prompt box. Desktop app only.

![MasterClaude panel](docs/pc-panel.png)

## Safe defaults

- Read-only by default: the agents can read files but not change them. Codex runs with `--sandbox read-only`, Grok with `--sandbox read-only --tools read_file,list_dir,grep`, agy with `--mode plan`, and the folders of `-Files` outside the working folder are added to agy's workspace (`--add-dir`) so it may read them.
- `-Write` is allowed for a single target only, and never for `local`.
- Sub-agents get `ASK_AI_DEPTH=1`, which blocks recursive delegation.
- `-Check` runs a command the agent cannot change, but the agent can change files that command uses (tests, `package.json`). Treat a pass as evidence and review the diff.

## Accounts and authentication

- MasterClaude only runs each vendor's official CLI (`codex`, `agy`, `grok`) as a subprocess, the same way you would from a terminal. Sign in with each CLI itself; MasterClaude never reads, stores, or forwards OAuth tokens, API keys, or cookies, and never calls a vendor's backend API directly.
- Usage limits in the panel come from the CLIs' own interfaces: `codex app-server` (`account/rateLimits/read`) and `agy usage --json`. They are read only on panel actions (choosing a model, a finished run, the refresh button), never on a timer.
- You are still bound by each vendor's terms of service. Use your own accounts for your own work: do not share a subscription or offer it to others as a service, and avoid excessive automated calls.

## Run records

Each run is saved under `~/.claude/ask-ai/runs/<runId>/<provider>/`: `prompt.md`, `result.md`, `stdout.log`, `stderr.log`, `meta.json`.

## Configuration

Edit `skills/ask-ai/providers.json` to change per-CLI arguments, executable search paths, and default models and reasoning effort. Add a `.md` file to `roles/` to define a new role.

## License

[MIT](LICENSE)
