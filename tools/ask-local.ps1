# Ask the local llama.cpp server (OpenAI-compatible) one question and print the answer.
# Usage: .\ask-local.ps1 -Prompt "..." [-System "..."] [-InputFile path] [-MaxTokens 1024] [-Think]
param(
    [Parameter(Mandatory)] [string]$Prompt,
    [string]$System = "You are a precise assistant. Follow instructions exactly. Answer in the language of the request.",
    [string]$InputFile,
    [int]$MaxTokens = 1024,
    [switch]$Think,
    [string]$Url = "http://127.0.0.1:8080/v1/chat/completions"
)

$ErrorActionPreference = 'Stop'
$content = $Prompt
if ($InputFile) {
    if (-not (Test-Path -LiteralPath $InputFile -PathType Leaf)) { throw "-InputFile: '$InputFile' does not exist." }
    $content += "`n`n--- INPUT ---`n" + (Get-Content -Raw -Encoding UTF8 -LiteralPath $InputFile)
}
if (-not $Think) { $content += " /no_think" }

$body = @{
    messages    = @(@{ role = 'system'; content = $System }, @{ role = 'user'; content = $content })
    max_tokens  = $MaxTokens
    temperature = 0.2
    chat_template_kwargs = @{ enable_thinking = [bool]$Think }
} | ConvertTo-Json -Depth 5

$r = Invoke-RestMethod $Url -Method Post -ContentType 'application/json; charset=utf-8' `
    -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 300

# Strip a leading <think>...</think> block only; a "</think>" inside the answer itself stays.
$text = ("" + $r.choices[0].message.content) -replace '(?s)^\s*<think>.*?</think>\s*', ''
$text.Trim()
if ($r.timings) { Write-Host ("[local] {0} tok, {1:N1} tok/s" -f $r.usage.completion_tokens, $r.timings.predicted_per_second) -ForegroundColor DarkGray }
