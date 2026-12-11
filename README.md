# MasterClaude

English | [한국어](README.ko.md)

Lets Claude Code delegate tasks to other AI coding agents: OpenAI Codex, Google Antigravity (`agy`), xAI Grok and a local llama.cpp model. Agents run in parallel. Claude checks each answer and then summarizes where they agree and where they differ.

| Path | Contents |
|---|---|
| `skills/ask-ai/` | The delegation skill: `ask-ai.ps1`, CLI settings (`providers.json`), role prompts (`roles/`) |
| `plugins/master-claude/` | Side panel for the desktop app (`/master-claude`) |
| `tools/` | Local LLM helper (`ask-local.ps1`), GPU logger (`gpu-log.ps1`) |

## Requirements

- Windows, PowerShell 5.1, Claude Code
- At least one of the `codex`, `agy` or `grok` CLIs, already signed in
- For the local model: `llama-server` on `127.0.0.1:8080`. If `local.server` in `providers.json` is set, the server is started for each request and stopped afterwards.

## Installation

1. Clone the repository and copy the skill (PowerShell):

   ```powershell
   git clone https://github.com/Gen7920335/MasterClaude.git
   cd MasterClaude
   New-Item -ItemType Directory -Force "$HOME\.claude\skills\ask-ai" | Out-Null
   Copy-Item -Recurse -Force .\skills\ask-ai\* "$HOME\.claude\skills\ask-ai"
   ```

2. Panel (optional), in the Claude Code prompt:

   ```text
   /plugin marketplace add Gen7920335/MasterClaude
   /plugin install master-claude@master-claude
   ```

3. Run `/reload-plugins` or start a new session, then open the panel with `/master-claude`.

To update: `git pull`, copy the skill again, then in a terminal run `claude plugin marketplace update master-claude` and `claude plugin update master-claude@master-claude`.

## Usage

**From chat**, ask in plain words, for example "Have Codex review this function" or "Run all three and compare".

**`모델교체 [task]`** asks you to choose the AI, then the model, then the reasoning effort, on three cards. Later tasks go to that AI. **`모델원복`** hands the work back to Claude. The cards also work in the mobile app over Remote Control.

While it is on, a message starting with **`!`** (e.g. `!find the bug in main.py`) is sent to that AI word for word (`-Raw`). Claude adds no role, context or files, and relays the answer as it came back. Read-only stays on.

![모델교체 on mobile](docs/mobile.png)

**Panel** (desktop app only), opened with `/master-claude`:
- Choose one agent with its model, effort, role and files, then run.
- The agent's remaining account limits are shown beside it.
- Runs continue in the background.
- When a run finishes, **Claude에게 검증 맡기기** (Ask Claude to verify) puts a request to check the results in the prompt box.

![MasterClaude panel](docs/pc-panel.png)

**Script:**

```powershell
& "$HOME\.claude\skills\ask-ai\ask-ai.ps1" -To codex,agy -Role reviewer -Files .\app.ps1 -Prompt "Review this script"
```

| Option | Meaning |
|---|---|
| `-To` | `codex`, `agy`, `grok`, `local`, `all`. Several targets run in parallel |
| `-Prompt`, `-PromptFile` | The task |
| `-Role` | `default`, `reviewer`, `planner`, `second-opinion` (add a `.md` file to `roles/` to make a new role) |
| `-Files` | Files or folders to include (a folder adds its text files) |
| `-Model`, `-Effort` | Per target, e.g. `codex=gpt-6.2-sol,grok=grok-4.6`. The allowed efforts depend on the model; `-Models` lists them |
| `-Write`, `-Check` | Let a single agent edit files; then run a check command |
| `-Raw` | Send the prompt alone, with no role, scope notes or files |
| `-Background`, `-Cancel`, `-Show` | Run in the background, stop a run, show a past run |
| `-List`, `-Models`, `-Catalog`, `-Usage` | Agent status, model list, catalog, remaining limits (`codex`, `agy`) |

## Safety

- **Read-only by default.** The flags used are Codex `--sandbox read-only`, Grok `--sandbox read-only` with read-only tools, and agy `--mode plan`.
- **`-Write` is limited.** It works for a single target only, never for `local`.
- **`-Check` is evidence, not proof.** The agent can't change the check command, but it can change files that command uses, such as tests. Review the diff.
- **No recursive delegation.** Sub-agents get `ASK_AI_DEPTH=1`, which blocks it.

## Accounts

- MasterClaude only runs each vendor's official CLI, as you would from a terminal. It never reads, stores or forwards OAuth tokens, API keys or cookies, and never calls a vendor's API directly.
- Usage limits come from `codex app-server` and `agy usage --json`. They are read only on panel actions, never on a timer.
- Each vendor's terms still apply. Use your own accounts for your own work. Don't share or resell a subscription, and avoid excessive automated calls.

## Runs and settings

- **Run records:** each run is saved in `~/.claude/ask-ai/runs/<runId>/<provider>/`.
- **Files per run:** `prompt.md`, `result.md`, `stdout.log`, `stderr.log`, `meta.json`.
- **Settings:** CLI arguments, executable paths, and default models and efforts are in `skills/ask-ai/providers.json`.

## License

[MIT](LICENSE)
