# MasterClaude

[English](README.md) | 한국어

다른 AI 코딩 에이전트(OpenAI Codex, Google Antigravity, xAI Grok, 로컬 llama.cpp 모델)에 작업을 위임하고 결과를 수집하는 Claude Code 스킬 및 플러그인입니다. Claude가 오케스트레이터 역할을 맡아 각 에이전트의 응답을 검증한 뒤 요약합니다.

## 주요 기능

- **한 번의 요청, 여러 에이전트.** 같은 작업을 Codex, Antigravity, Grok, 로컬 모델에 병렬로 보내고, 일치점과 차이점을 검증된 요약 하나로 받습니다.
- **채팅에서 작업 AI 전환.** `모델교체`를 입력하면 선택 카드 3장(AI → 모델 → 추론 강도)이 열립니다. 이후 작업은 해당 AI가 처리하며, `모델원복`을 입력하면 Claude가 다시 직접 작업합니다. 데스크톱과 모바일 앱에서 모두 동작합니다.
- **에이전트별 모델·추론 강도 지정.** 실행마다 지정하거나 설정 파일 하나에 기본값을 둘 수 있습니다.
- **역할 프리셋.** 리뷰, 계획, 다른 의견 프롬프트를 제공하며 Markdown 파일을 추가해 확장할 수 있습니다.
- **기본 읽기 전용.** 단일 에이전트에 쓰기 권한을 명시적으로 줄 때만 파일을 수정하며, 실행 후 검증 명령을 붙일 수 있습니다.
- **사이드 패널.** 데스크톱 앱에서 `/master-claude`로 에이전트 하나를 선택하고 진행 상황을 확인한 뒤 결과를 Claude에게 검증 요청할 수 있습니다.
- **실행 기록 보존.** 모든 프롬프트, 응답, 로그를 실행 단위로 저장합니다.

## 구성

| 경로 | 설명 |
|---|---|
| `skills/ask-ai/` | 위임 스킬. `ask-ai.ps1`, CLI 어댑터 설정(`providers.json`), 역할 프롬프트(`roles/`) |
| `plugins/master-claude/` | Claude Code 데스크톱 앱용 사이드 패널(`/master-claude`) |
| `tools/` | 로컬 LLM 질의(`ask-local.ps1`), GPU 상태 로거(`gpu-log.ps1`) |

## 요구 사항

- Windows, PowerShell 5.1
- Claude Code
- 다음 CLI 중 하나 이상: `codex`, `agy`, `grok`
- 로컬 모델 사용 시: `127.0.0.1:8080`의 `llama-server`(llama.cpp). `providers.json`의 `local.server`에 실행 파일과 모델을 지정하면 요청할 때만 켜고 끝나면 끕니다.

## 설치

**스킬**

```powershell
New-Item -ItemType Directory -Force "$HOME\.claude\skills\ask-ai" | Out-Null
Copy-Item -Recurse -Force .\skills\ask-ai\* "$HOME\.claude\skills\ask-ai"
```

**패널 플러그인** (선택)

```text
/plugin marketplace add Gen7920335/MasterClaude
/plugin install master-claude@master-claude
```

패널은 `~/.claude/skills/ask-ai/ask-ai.ps1`을 호출하므로 스킬을 먼저 설치해야 합니다.

## 사용법

### 채팅에서 위임

자연어로 요청하면 스킬이 동작합니다.

```text
코덱스한테 이 함수 리뷰시켜
셋 다 돌려서 의견 비교해줘
```

### 모델교체 / 모델원복

| 명령 | 동작 |
|---|---|
| `모델교체 [작업]` | 선택 카드 3장(AI → 모델 → 추론 강도)으로 대상을 지정합니다. 이후 작업은 `모델원복` 전까지 지정한 AI가 처리합니다. |
| `모델원복` | 위임을 해제하고 Claude가 직접 작업합니다. |

선택 카드는 Remote Control을 통한 모바일 앱에서도 동작합니다.

![모바일에서 모델교체](docs/mobile.png)

### 스크립트 직접 실행

```powershell
& "$HOME\.claude\skills\ask-ai\ask-ai.ps1" -To codex,agy -Role reviewer -Files .\app.ps1 -Prompt "이 스크립트를 리뷰해줘"
```

| 옵션 | 설명 |
|---|---|
| `-To` | `codex`, `agy`, `grok`, `local`, `all`. 여러 대상은 병렬 실행 |
| `-Prompt`, `-PromptFile` | 작업 내용 |
| `-Role` | `default`, `reviewer`, `planner`, `second-opinion` |
| `-Files` | 참조 파일 또는 폴더(폴더는 안의 텍스트 파일을 포함) |
| `-Model`, `-Effort` | 대상별 지정: `codex=gpt-6.2-sol,grok=grok-4.6` |
| `-Write`, `-Check` | 파일 수정 허용(단일 대상만), 실행 후 검증 명령(같은 제한 시간 적용) |
| `-Background`, `-Cancel`, `-Show` | 백그라운드 실행, 실행 중지, 이전 결과 조회 |
| `-List`, `-Models`, `-Catalog` | 대상 상태, 모델 목록, 카탈로그(JSON) |
| `-Usage` | `codex`, `agy`의 계정 한도 잔량(JSON) |

추론 강도는 모델마다 다르며 각 CLI에서 읽어옵니다(`-Models`로 확인). 예: gpt-6.2-sol `low`~`ultra`, gemini-4-neon `low`~`xhigh`, Grok `low`~`high`, 로컬 모델 `off`/`on`(thinking 모드). 패널은 고른 모델이 지원하는 강도만 보여주며 **목록 새로고침** 시 새 목록을 따릅니다.

### 패널

`/master-claude`로 엽니다. 에이전트 하나(다른 것을 누르면 바뀝니다. 여러 에이전트 동시 실행은 스킬로), 모델, 추론 강도, 역할, 파일을 지정해 실행합니다. 모델을 고르면 그 에이전트의 남은 계정 한도(Codex: 5시간·주간, agy: 모델 그룹별)가 옆에 표시됩니다. 실행은 백그라운드에서 계속되며, 완료 후 **Claude에게 검증 맡기기**를 누르면 결과 검증 요청이 입력창에 채워집니다. 데스크톱 앱 전용입니다.

![마스터클로드 패널](docs/pc-panel.png)

## 안전 기본값

- 기본은 읽기 전용입니다. 에이전트는 파일을 읽을 수 있지만 수정할 수 없습니다. Codex는 `--sandbox read-only`, Grok은 `--sandbox read-only --tools read_file,list_dir,grep`, agy는 `--mode plan`으로 실행되며, 작업 폴더 밖에 있는 `-Files`의 폴더는 agy가 읽을 수 있도록 작업 공간에 추가됩니다(`--add-dir`).
- `-Write`는 단일 대상에만 허용되며 `local`에는 허용되지 않습니다.
- 하위 에이전트에 `ASK_AI_DEPTH=1`을 설정해 재귀 위임을 막습니다.
- `-Check` 명령 자체는 에이전트가 바꿀 수 없지만, 그 명령이 사용하는 파일(테스트, `package.json`)은 바꿀 수 있습니다. 통과는 참고 근거로 보고 변경 내용을 직접 확인하세요.

## 계정과 인증

- MasterClaude는 각 회사의 공식 CLI(`codex`, `agy`, `grok`)를 하위 프로세스로 실행할 뿐이며, 터미널에서 직접 실행하는 것과 같은 경로입니다. 로그인은 각 CLI에서 직접 하세요. MasterClaude는 OAuth 토큰, API 키, 쿠키를 읽거나 저장하거나 전달하지 않고, 각 회사의 백엔드 API를 직접 호출하지 않습니다.
- 패널의 사용량은 각 CLI가 제공하는 기능으로 읽습니다: `codex app-server`(`account/rateLimits/read`)와 `agy usage --json`. 모델 선택, 실행 완료, 새로고침 버튼 같은 패널 동작 때만 읽고, 타이머로 반복해서 읽지 않습니다.
- 각 회사의 이용약관은 그대로 적용됩니다. 본인 계정으로 본인 작업에만 쓰고, 구독을 남과 공유하거나 서비스로 제공하지 말고, 과도한 자동 호출은 피하세요.

## 실행 기록

각 실행은 `~/.claude/ask-ai/runs/<runId>/<provider>/`에 저장됩니다: `prompt.md`, `result.md`, `stdout.log`, `stderr.log`, `meta.json`.

## 설정

`skills/ask-ai/providers.json`에서 CLI별 실행 인자, 실행 파일 검색 경로, 기본 모델 및 추론 강도를 변경할 수 있습니다. `roles/`에 `.md` 파일을 추가하면 새 역할로 사용할 수 있습니다.

## 라이선스

[MIT](LICENSE)
