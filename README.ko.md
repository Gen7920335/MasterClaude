# MasterClaude

[English](README.md) | 한국어

Claude Code가 다른 AI 코딩 에이전트(OpenAI Codex, Google Antigravity `agy`, xAI Grok, 로컬 llama.cpp 모델)에 작업을 맡깁니다. 에이전트들은 병렬로 실행됩니다. Claude가 각 답을 확인한 뒤 서로 같은 점과 다른 점을 요약합니다.

| 경로 | 내용 |
|---|---|
| `skills/ask-ai/` | 위임 스킬: `ask-ai.ps1`, CLI 설정(`providers.json`), 역할 프롬프트(`roles/`) |
| `plugins/master-claude/` | 데스크톱 앱용 사이드 패널(`/master-claude`) |
| `tools/` | 로컬 LLM 도우미(`ask-local.ps1`), GPU 기록기(`gpu-log.ps1`) |

## 요구 사항

- Windows, PowerShell 5.1, Claude Code
- `codex`, `agy`, `grok` CLI 중 하나 이상 (로그인된 상태)
- 로컬 모델: `127.0.0.1:8080`의 `llama-server`. `providers.json`에 `local.server`를 지정하면 요청마다 서버를 켜고 끝나면 끕니다.

## 설치

1. 저장소를 받고 스킬을 복사합니다(PowerShell).

   ```powershell
   git clone https://github.com/Gen7920335/MasterClaude.git
   cd MasterClaude
   New-Item -ItemType Directory -Force "$HOME\.claude\skills\ask-ai" | Out-Null
   Copy-Item -Recurse -Force .\skills\ask-ai\* "$HOME\.claude\skills\ask-ai"
   ```

2. 패널(선택)은 Claude Code 입력창에서 설치합니다.

   ```text
   /plugin marketplace add Gen7920335/MasterClaude
   /plugin install master-claude@master-claude
   ```

3. `/reload-plugins`를 실행하거나 새 세션을 열고, `/master-claude`로 패널을 엽니다.

업데이트할 때는 `git pull` 후 스킬을 다시 복사하고, 터미널에서 `claude plugin marketplace update master-claude`와 `claude plugin update master-claude@master-claude`를 실행합니다.

## 사용법

**채팅에서는** 말로 요청합니다. 예: "코덱스한테 이 함수 리뷰시켜", "셋 다 돌려서 비교해"

**`모델교체 [작업]`** 을 입력하면 카드 3장에서 AI, 모델, 추론 강도를 차례로 고릅니다. 이후 작업은 그 AI가 맡습니다. **`모델원복`** 을 입력하면 Claude가 다시 직접 합니다. 카드는 모바일 앱의 원격 제어(Remote Control)에서도 동작합니다.

모델교체 상태에서 **`!`** 로 시작하는 메시지(예: `!main.py 버그 찾아`)는 그 AI에게 글자 그대로 전달됩니다(`-Raw`). Claude는 역할, 맥락, 파일을 덧붙이지 않고, 받은 답도 그대로 보여줍니다. 읽기 전용은 그대로 유지됩니다.

![모바일에서 모델교체](docs/mobile.png)

**패널**은 `/master-claude`로 엽니다. 데스크톱 앱 전용입니다.
- 에이전트 하나를 고르고 모델, 추론 강도, 역할, 파일을 정해 실행합니다.
- 고른 에이전트의 남은 계정 한도가 옆에 표시됩니다.
- 실행은 백그라운드에서 계속됩니다.
- 실행이 끝나면 **Claude에게 검증 맡기기**를 눌러 결과 확인 요청을 입력창에 넣을 수 있습니다.

![마스터클로드 패널](docs/pc-panel.png)

**스크립트로 직접 실행:**

```powershell
& "$HOME\.claude\skills\ask-ai\ask-ai.ps1" -To codex,agy -Role reviewer -Files .\app.ps1 -Prompt "이 스크립트 리뷰해줘"
```

| 옵션 | 의미 |
|---|---|
| `-To` | `codex`, `agy`, `grok`, `local`, `all`. 여러 개를 지정하면 병렬 실행 |
| `-Prompt`, `-PromptFile` | 작업 내용 |
| `-Role` | `default`, `reviewer`, `planner`, `second-opinion` (`roles/`에 `.md`를 추가하면 새 역할) |
| `-Files` | 참고할 파일이나 폴더 (폴더는 안의 텍스트 파일) |
| `-Model`, `-Effort` | 대상별 지정. 예: `codex=gpt-6.2-sol,grok=grok-4.6`. 추론 강도는 모델마다 다르며 `-Models`로 확인 |
| `-Write`, `-Check` | 에이전트 하나에 파일 수정 허용, 끝난 뒤 확인 명령 실행 |
| `-Raw` | 역할, Scope 안내, 파일 없이 작업 문장만 전달 |
| `-Background`, `-Cancel`, `-Show` | 백그라운드 실행, 실행 중지, 지난 실행 보기 |
| `-List`, `-Models`, `-Catalog`, `-Usage` | 에이전트 상태, 모델 목록, 카탈로그, 남은 한도(`codex`, `agy`) |

## 안전

- **기본은 읽기 전용입니다.** Codex는 `--sandbox read-only`, Grok은 `--sandbox read-only`에 읽기 도구만, agy는 `--mode plan`으로 실행됩니다.
- **`-Write`는 대상 하나에만 쓸 수 있고,** `local`에는 쓸 수 없습니다.
- **`-Check` 통과는 참고 근거일 뿐입니다.** 에이전트는 확인 명령 자체는 못 바꾸지만, 그 명령이 쓰는 파일(테스트 등)은 바꿀 수 있습니다. 변경 내용은 직접 보세요.
- **재귀 위임은 막혀 있습니다.** 하위 에이전트에는 `ASK_AI_DEPTH=1`이 설정됩니다.

## 계정

- MasterClaude는 각 회사의 공식 CLI를 터미널에서처럼 실행할 뿐입니다. OAuth 토큰, API 키, 쿠키를 읽거나 저장하거나 전달하지 않고, 각 회사 API를 직접 호출하지 않습니다.
- 남은 한도는 `codex app-server`와 `agy usage --json`으로 읽습니다. 패널을 조작할 때만 읽고, 주기적으로 읽지 않습니다.
- 각 회사의 이용약관은 그대로 적용됩니다. 본인 계정으로 본인 작업에만 쓰고, 구독을 공유하거나 재판매하지 말고, 과도한 자동 호출은 피하세요.

## 실행 기록과 설정

- **실행 기록:** `~/.claude/ask-ai/runs/<runId>/<provider>/`에 실행마다 `prompt.md`, `result.md`, `stdout.log`, `stderr.log`, `meta.json`이 저장됩니다.
- **설정:** CLI 실행 인자, 실행 파일 경로, 기본 모델과 추론 강도는 `skills/ask-ai/providers.json`에서 바꿉니다.

## 라이선스

[MIT](LICENSE)
