---
name: ask-ai
description: Delegate a task to other AI models installed on this PC (OpenAI Codex, Google Antigravity "agy", xAI Grok, local Qwen3 via llama.cpp) and collect their answers. Use when the user asks to have Codex/agy/Grok/the local LLM do or check something, wants a second opinion or cross-review from other AIs, or says things like "코덱스한테 물어봐", "다른 AI들한테도 리뷰시켜", "셋 다 돌려봐", "로컬 LLM한테 시켜", or starts a message with "모델교체" (pick AI, model and effort with three choice cards; later tasks go to that AI) or "모델원복" (Claude works itself again).
---

# ask-ai: Claude as the master, other AI CLIs as sub-agents

Script: `~/.claude/skills/ask-ai/ask-ai.ps1` (Windows PowerShell 5.1). Run it with the PowerShell tool:

```powershell
& "$HOME\.claude\skills\ask-ai\ask-ai.ps1" -To <providers> -Prompt "<task>" [-Role <role>] [-Files <paths>] [-Cwd <dir>] [-Write] [-Check "<cmd>"] [-TimeoutSec 600]
```

| Param | Meaning |
|---|---|
| `-To` | `codex`, `agy`, `grok`, `local`, or `all` (= codex, agy, grok). Comma list for several; they run **in parallel**. |
| `-Prompt` / `-PromptFile` | The task. Long or quote-heavy tasks: write to a file and use `-PromptFile`. |
| `-Role` | `default`, `reviewer`, `planner`, `second-opinion` (files in `roles/`; add a .md to make a new role). |
| `-Files` | Files or folders the agents should read, comma-separated; a path that itself contains a comma is kept whole when it exists (a folder means the text files under it, skipping .git, node_modules, build output, binaries and files over 1 MB; up to 300). Their contents are put into the prompt (headless CLIs often cannot read files themselves), up to a per-provider limit in `providers.json` (`inline_files_max_chars`): codex and grok 200k chars, agy 24k (its prompt is a command-line argument), local 7k. Files past the limit are truncated or omitted; the prompt tells the agent so, and `meta.json` (`warning`) and the console report it: check it before trusting a review. |
| `-NoInline` | Do not put file contents in the prompt; only list the paths for the CLIs to read themselves (`local` still gets them inlined). |
| `-Raw` | Send the prompt exactly as given: no role text, scope notes, file list or file contents (`-Files` is refused; `-Role` is ignored). The sandbox is unchanged, since read-only and write mode are CLI arguments. Used by the `!` rule below. |
| `-Cwd` | Working directory the agents run in (default: current). |
| `-Write` | Allow file edits (single provider only, never `local`). **Default is read-only**: the agents may read files, not change them (codex `--sandbox read-only`; grok `--sandbox read-only` with only `read_file,list_dir,grep`; agy `--mode plan`, with the folders of `-Files` outside `-Cwd` added via `--add-dir`, since headless agy may otherwise read only inside its workspace, file reads allowed by a session rule (headless agy otherwise denies reading .git and the like), the file names under `-Cwd` listed in its prompt (it has no listing tool), and told to use no shell commands (a denied action ends its run with no answer). With `-Write`, folders outside `-Cwd` are not added). Files past a provider's inline limit are listed for the agent to read itself. |
| `-Check` | Command run by the script afterwards (in `-Cwd`, same `-TimeoutSec`; skipped after a cancel or when the agent did not finish, stopped by a cancel while running); reported as verified/refuted/timeout/skipped. Use with `-Write`. The agent cannot change the command but can change files it runs (tests, package.json): a pass is evidence, not proof. |
| `-Model` | Model per provider: `-Model codex=gpt-6.2-sol,agy=gemini-4-neon-high,grok=grok-4.6`. A bare value is allowed when only one provider is asked. Not for `local` (it is whatever llama-server loaded). |
| `-Effort` | Reasoning effort per provider, same syntax. Efforts differ per model: `-Models` lists each model's own (e.g. gemini-4-neon `low`-`xhigh`, gemini-4-carbon `low`-`high`, gpt-6.2-sol `low`-`ultra`, agy orchestrators none); grok `low medium high`, local `off on` (thinking mode). An effort the model does not take is refused before the run, with the valid ones. |
| `-Models` | List the models each CLI offers, the efforts, and the current defaults. Run this when the user asks which models exist. |
| `-List` | Show providers and availability. `-Show <runId>` reprints an earlier run. `-Usage codex` (or `agy`) prints the remaining account limits as JSON. |

Defaults when no `-Model`/`-Effort` is given: each CLI's own default (Codex reads `~/.codex/config.toml`), except grok effort `low` and local thinking `off`; change them under `defaults` in `providers.json`. When the user names a model or effort in words ("코덱스는 high로", "제미나이 네온으로"), map it to these flags; if a name is unclear, run `-Models` and pick the matching id.

Each run is saved in `~/.claude/ask-ai/runs/<runId>/<provider>/` (`prompt.md`, `result.md`, `stdout.log`, `stderr.log`, `meta.json`).

## "모델교체" card flow (phone and PC)

When the user's message starts with `모델교체` (e.g. `모델교체 이 코드 리뷰해줘`, or `모델교체` alone), or they ask to pick AIs with cards, ask with the AskUserQuestion tool in **three cards in a row**, one tool call each, in this order. AskUserQuestion cards render on the mobile app over Remote Control, where mod panes and chat widgets do not. Write every card in Korean.

**Speed rules:** call nothing before card 1 (no `-Catalog`, no file reads). Between cards write no text at all: the only thing in each reply is the next AskUserQuestion call. Use the fixed options below as they are.

1. **AI 카드**: one question, `multiSelect: true`, header `AI`, question `[1/3] 어느 AI에게 맡길까요?`, options `Codex` (OpenAI Codex), `agy` (Google Antigravity), `Grok` (xAI Grok), `로컬` (Qwen3 llama.cpp).
2. **모델 카드**: one question per chosen AI in this one call, header = the AI name, question `[2/3] <AI> 모델`, `multiSelect: false`, options:
   - Codex: `gpt-6.2-sol`, `gpt-6.2-astra`, `gpt-6.1-terra`, `gpt-6.1-sol`
   - agy: `gemini-4-neon`, `gemini-4-carbon`, `claude-opus-5-5`, `claude-sonnet-5-5`
   - Grok: `grok-4.7`, `grok-4.7-build-fast`, `grok-4.6`, `grok-4.5`
   - Skip `로컬` (its model is whatever llama-server loaded); if only `로컬` was chosen, skip this card and say so in the next card's question (`[2/3]` becomes the effort card).
   Other models go in "Other".
3. **추론 강도 카드**: one question per chosen AI, header = the AI name, question `[3/3] <AI> 추론 강도`, options:
   - Codex: `low`, `medium`, `high`, `xhigh` (`max`, `ultra` via "Other")
   - agy: by the chosen model: gemini-4-neon, gemini-4-hydrogen `low`, `medium`, `high`, `xhigh`; gemini-4-carbon, claude-* `low`, `medium`, `high`; orchestrators have none (skip the card for them)
   - Grok: `low`, `medium`, `high`
   - 로컬: `생각 끔` (= off), `생각 켬` (= on)

These lists were copied from `-Catalog` on 2026-12-06; `~/.claude/ask-ai/catalog-cache.json` holds the latest catalog. After a run has started (never before the cards), if that file is more than a day old or missing, run `-Catalog` in the background, and if the model lists changed, update the options above and tell the user in one line. Do the same when the user says "목록 새로고침".

Model and effort are required: there is no "default" option. If the message had no task text, ask for it in one line after the cards. Pick `-Role` from the task's wording (리뷰 → `reviewer`, 계획 → `planner`, 다른 의견 → `second-opinion`, otherwise `default`) and say which one you used. Then run with `-Model`/`-Effort` built from the answers, in the background for long runs, and report the verified result. If llama-server is not up, ask-ai starts it for the request and stops it right after.

**The choice stays on until `모델원복`.** After the cards, every following task message in this session goes to the chosen AI(s) with the chosen model and effort, without asking the cards again; you verify and summarize each answer. Messages about this setup itself (questions on how it works, settings) you answer yourself. `모델교체` again re-picks with the three cards. When the user sends `모델원복`, stop delegating: say in one line `원복: 이제 Claude가 직접 합니다.` and do every later task yourself until the next `모델교체`. Start each delegated reply with one short line naming who did it, e.g. `agy · gemini-4-neon · high`.

**`!` = 원문 그대로 (raw pass-through).** While 모델교체 is on, a message that starts with `!` (e.g. `!nsfw 찾아`) is relayed mechanically. You are a pipe, not a participant:
- Do not think about the request, plan, interpret, comment or ask anything. No text before the run.
- Drop only the leading `!`. Write the rest byte for byte to a file in the scratchpad and run `-PromptFile <that file> -Raw` with the chosen `-To`/`-Model`/`-Effort` (and `-Cwd` = the current folder). No `-Files`, no `-Role`, no `-Write`. Nothing is rephrased, translated, shortened, added or left out.
- Reply with the `who did it` line and each AI's `result.md` exactly as it came back. No summary, verification, opinion, warning or follow-up. A failure or a refusal by that AI is shown as it came back, too.
- The single exception: content sexualizing minors is not sent (one line saying so).
- Outside 모델교체, a leading `!` has no special meaning.

## How to use it well

1. **Pick providers by job.** Measured on a reference machine (2026-12-06):
   - **Codex**: fastest and accurate (short task ~7 s, review of a 17k-char script ~50 s). Default choice.
   - **agy**: most thorough reviewer, found the most real bugs, but slow on big inputs (~220 s for the same review; ~12 s for short tasks).
   - **Grok**: configured with `--reasoning-effort low`. At the default effort it timed out (>6 min) on a 17k-char review, and `medium` also timed out (>400 s); `low` finished in ~105 s with 2 findings, of which one was valid and minor. Fine for short questions (~13 s). It is the weakest reviewer of the three, so use it as an extra opinion, not the main one.
   - **local** Qwen3: ~5-15 s, free, offline, but its review findings were all false. Use it only for cheap bulk work (summaries, drafts, classification). Its context is small (inline budget 7k chars).
   - Multi-provider runs take as long as the slowest provider, so `-To all` on a big input can take 4-6 min.
2. **Long runs:** a multi-provider or `-Write` run can take minutes. Start it with the PowerShell tool's `run_in_background: true` and read the output when notified, instead of blocking.
3. **Treat every answer as unverified.** Check each claim against the actual code or facts before relaying it. When several providers answer, synthesize: list where they agree, where they disagree, and which claims you verified or rejected and why. Never present a sub-agent's claim as fact without checking it.
4. **Writes:** only with the user's go-ahead for that change, one provider at a time, in a git repo or a folder the user named, ideally with `-Check`. Review the diff yourself afterwards.
5. **Local model** runs on `llama-server` (`127.0.0.1:8080`). If it is not running and `local.server` is set in `providers.json`, ask-ai starts it only for that request and stops it right after. A server that was already running is left on.
6. Sub-agents get `ASK_AI_DEPTH=1`; the script refuses to run inside a sub-agent (no recursive delegation).
7. Tell the user which AIs were asked, how long each took, and your verified conclusion, not raw dumps.
