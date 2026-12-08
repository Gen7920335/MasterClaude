import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register, Timer } from 'claude-code'

import type { Card, Catalog, Form, HistoryItem, RunView, Usage } from '../types'

// MasterClaude: a pane over the ask-ai skill (~/.claude/skills/ask-ai/ask-ai.ps1).
// The pane starts a run with `-Background` (its own hidden process, so it outlives
// this module) and then only reads the run folder: run.json, <provider>/meta.json,
// <provider>/stdout.log, stderr.log (written line by line while the agent runs) and
// result.md. Nothing here calls a model; "verify" puts a request for Claude in the
// prompt box, which the person sends.

const PANE = 'master-claude'
const TITLE = '마스터클로드'
const CLIS = ['codex', 'agy', 'grok', 'local'] as const
const UNSET = '__unset__' // shown as "선택하세요": a run needs every picked AI's model and effort chosen
const CLI_DEFAULT = '__cli_default__' // offered only when no model list could be read: run without -Model
const USAGE_PROVIDERS = ['codex', 'agy'] // the others report no account limits
const USAGE_MAX_AGE_MS = 60_000
const LOG_LINES = 5
const HISTORY_SIZE = 8

const emptyForm: Form = { targets: ['codex'], models: {}, efforts: {}, role: 'reviewer', prompt: '', files: '', cwd: '', write: false }

// catalog-3: adds the efforts of each model (modelEfforts) and codex's default per model.
const catalogAtom = atom({ plugin: 'master-claude', key: 'catalog' } as const, null as Catalog | null, { shape: 'catalog-3' })
// form-3: adds cwd (working folder).
const formAtom = atom({ plugin: 'master-claude', key: 'form' } as const, emptyForm, { shape: 'form-3' })
// run-3: run details (role, mode, folder, timing), per-agent live log and exit code, run error.
const runAtom = atom({ plugin: 'master-claude', key: 'run' } as const, null as RunView | null, { shape: 'run-3' })
// usage-1: account limits per provider, shown beside its model picker.
const usageAtom = atom({ plugin: 'master-claude', key: 'usage' } as const, {} as Record<string, Usage>, { shape: 'usage-1' })
// history-2: list of past runs with their per-agent status, read from the runs folder.
const historyAtom = atom({ plugin: 'master-claude', key: 'history' } as const, [] as HistoryItem[], { shape: 'history-2' })
const expandedAtom = atom({ plugin: 'master-claude', key: 'expanded' } as const, '', { shape: 'expanded-1' })
const noteAtom = atom({ plugin: 'master-claude', key: 'note' } as const, '', { shape: 'note-1' })
// active-1: the run this pane started last. Kept apart from the run shown, which a click in the history
// replaces while that run still works: a new run is refused while this one is still going.
const activeAtom = atom({ plugin: 'master-claude', key: 'active' } as const, '', { shape: 'active-1' })

let poller: Timer | undefined
let busy = false
let lastRunJson = ''
// Bumped whenever the shown run changes or polling stops: a poll that was already on its way for an
// older run sees the number moved and drops its result instead of drawing it over the new run.
let pollGen = 0
let starting = false // a run is being started: a second press waits for it
const RUN_ID = /^\d{8}-\d{6}-[0-9a-f]{6}$/

// Text the person is typing lives here, not in $.state: a state write redraws the whole
// pane, and a redraw sets each field back to its `value`, which drops keys typed while
// the redraw was on its way and breaks Korean IME composition. It is saved to the form
// when a run starts.
type Draft = { prompt: string; files: string; cwd: string }
let draft: Draft | undefined

async function getDraft($: EngineInterface): Promise<Draft> {
  if (!draft) {
    const f = await read($, formAtom)
    draft = { prompt: f.prompt ?? '', files: f.files ?? '', cwd: f.cwd ?? '' }
  }
  return draft
}

async function scriptPath($: EngineInterface): Promise<string> {
  const home = (await $.env.get('USERPROFILE')) ?? ''
  return `${home}\\.claude\\skills\\ask-ai\\ask-ai.ps1`
}

async function askAi($: EngineInterface, args: string[], timeoutMs = 60_000) {
  const script = await scriptPath($)
  return $.process.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script, ...args], { timeoutMs })
}

function lastJsonLine(text: string): unknown {
  const lines = text.trim().split(/\r?\n/).reverse()
  for (const line of lines) {
    const t = line.trim()
    if (t.startsWith('{')) {
      try { return JSON.parse(t) } catch { /* keep looking */ }
    }
  }
  return undefined
}

async function readText($: EngineInterface, path: string): Promise<string> {
  try { return String(await $.fs.read(path)) } catch { return '' }
}

async function readJson<T>($: EngineInterface, path: string): Promise<T | undefined> {
  const t = (await readText($, path)).replace(/^﻿/, '')
  if (!t) return undefined
  try { return JSON.parse(t) as T } catch { return undefined }
}

const ANSI = /\x1B\[[0-9;?]*[ -/]*[@-~]/g

// The last `n` non-empty lines of a log, reading only its tail.
async function tailLines($: EngineInterface, path: string, n: number): Promise<string[]> {
  try {
    const st = await $.fs.stat(path)
    if (st.kind !== 'file' || st.size === 0) return []
    const offset = Math.max(0, st.size - 8000)
    const text = await $.fs.read(path, { offset, length: 8000 })
    const all = text.replace(ANSI, '').split(/\r?\n/)
    // A log ends with a newline: drop the empty piece after it, or one over-long last line would be taken
    // for the cut first line below and dropped.
    while (all.length > 1 && all[all.length - 1] === '') all.pop()
    // The first line may be cut, so drop it, unless it is the only one (one line longer than the tail).
    const lines = offset > 0 && all.length > 1 ? all.slice(1) : all
    return lines.map(l => l.trimEnd()).filter(l => l.trim() !== '').slice(-n)
  } catch {
    return []
  }
}

function openPath($: EngineInterface, path: string) {
  void $.process.run(['explorer.exe', path], { timeoutMs: 10_000 }).catch(() => undefined)
}

// The efforts a model takes: its own list from the catalog, else the provider's.
// An empty list means the model has no effort setting (agy's orchestrators).
function effortsFor(cat: Catalog, provider: string, model: string | undefined): string[] {
  const own = model ? cat.modelEfforts?.[provider]?.[model] : undefined
  return own ?? cat.efforts[provider] ?? []
}

// After a refresh or a model change, drop picks the lists no longer hold, so the form never keeps
// a model that is gone or an effort the chosen model does not take.
function reconcileForm(cat: Catalog, f: Form): Form {
  const models = { ...f.models }
  const efforts = { ...f.efforts }
  for (const t of Object.keys(models)) {
    const m = models[t]
    const list = cat.models[t] ?? []
    // A model the list no longer has (or any model at all when the list is empty: then only the CLI default is offered).
    if (m && m !== UNSET && m !== CLI_DEFAULT && !list.includes(m)) models[t] = UNSET
    if (m === CLI_DEFAULT && list.length) models[t] = UNSET
  }
  for (const t of Object.keys(efforts)) {
    const allowed = effortsFor(cat, t, models[t] && models[t] !== UNSET && models[t] !== CLI_DEFAULT ? models[t] : undefined)
    if (efforts[t] !== UNSET && !allowed.includes(efforts[t] ?? '')) efforts[t] = UNSET
  }
  // A role whose file was removed falls back, so the next run does not fail on it.
  const roles = cat.roles.length ? cat.roles : ['default']
  const role = roles.includes(f.role) ? f.role : roles.includes('default') ? 'default' : roles[0] ?? 'default'
  return { ...f, models, efforts, role }
}

// What the script printed is checked before it is stored: a stray JSON line from a failed run must
// not reach the pane, which would then fail to draw.
function isCatalog(v: unknown): v is Catalog {
  const c = v as Catalog
  return !!c && Array.isArray(c.providers) && typeof c.models === 'object' && !!c.models && typeof c.efforts === 'object' && !!c.efforts && Array.isArray(c.roles) && typeof c.runsDir === 'string'
}
function isUsage(v: unknown): v is Usage {
  const u = v as Usage
  return !!u && Array.isArray(u.lines) && Array.isArray(u.info) && typeof u.at === 'string' && u.lines.every(l => l && typeof l.label === 'string' && typeof l.remaining === 'number')
}

let catalogLoading = false

async function loadCatalog($: EngineInterface) {
  if (catalogLoading) return // one refresh at a time
  catalogLoading = true
  await update($, noteAtom, () => '모델 목록을 불러오는 중…')
  try {
    const r = await askAi($, ['-Catalog'], 120_000)
    const out = lastJsonLine(r.stdout)
    if (r.exitCode !== 0 || !isCatalog(out)) throw new Error((r.stderr || r.stdout).slice(-300) || `exit ${r.exitCode}`)
    const cat = out
    await update($, catalogAtom, () => cat)
    await update($, formAtom, f => reconcileForm(cat, f))
    await update($, noteAtom, () => '')
    void loadHistory($)
    const form = await read($, formAtom)
    for (const t of form.targets) if (form.models[t] && form.models[t] !== UNSET) void loadUsage($, t, true)
  } catch (err) {
    await update($, noteAtom, () => `목록을 못 불러왔어요: ${String(err).slice(0, 200)}`)
  } finally {
    catalogLoading = false
  }
}

const usageLoading = new Set<string>()

// Reads one provider's account limits (codex asks its app-server, agy runs `agy usage`).
async function loadUsage($: EngineInterface, name: string, force = false) {
  if (!USAGE_PROVIDERS.includes(name) || usageLoading.has(name)) return
  usageLoading.add(name) // before any await, so two calls at once start one read
  try {
    const old = (await read($, usageAtom))[name]
    if (!force && old && !old.error && Date.now() - new Date(old.at).getTime() < USAGE_MAX_AGE_MS) return
    const r = await askAi($, ['-Usage', name], 60_000)
    const out = lastJsonLine(r.stdout)
    const u = isUsage(out) ? out : undefined
    const value: Usage = u ?? { provider: name, at: new Date().toISOString(), lines: [], info: [], note: '', error: (r.stderr || r.stdout).trim().slice(-200) || `exit ${r.exitCode}` }
    await update($, usageAtom, all => ({ ...all, [name]: value }))
  } catch (err) {
    await update($, usageAtom, all => ({ ...all, [name]: { provider: name, at: new Date().toISOString(), lines: [], info: [], note: '', error: String(err).slice(0, 200) } }))
  } finally {
    usageLoading.delete(name)
  }
}

type RunJson = { targets: string[] | string; done: boolean; cancelled: boolean; prompt: string; role?: string; mode?: string; cwd?: string; files?: string[] | string; started?: string; timeout?: number; error?: string }
type MetaJson = { status: string; seconds: number; timeout?: number; model: string; effort: string; exit?: number | null; warning?: string }

// A finished run never shows an agent as still waiting or running (its worker ended before the agent
// did, or before it started it).
function cardStatus(meta: MetaJson | undefined, run: RunJson): string {
  const s = meta?.status ?? 'waiting'
  if (run.done && (s === 'waiting' || s === 'running')) return run.cancelled ? 'cancelled' : 'error'
  return s
}

function asList(v: string[] | string | undefined): string[] {
  if (!v) return []
  return Array.isArray(v) ? v : [v]
}

function isStale(run: RunJson): boolean {
  const started = Date.parse(run.started ?? '')
  return !run.done && !isNaN(started) && Date.now() - started > (2 * (run.timeout ?? 600) + 300) * 1000
}

// Whether a run is still going, read from its run.json (not from what the pane shows). A run whose
// run.json cannot be read counts as not going: its folder is gone, and it must not block new runs.
async function isLive($: EngineInterface, runsDir: string, runId: string): Promise<boolean> {
  const run = await readJson<RunJson>($, `${runsDir}\\${runId}\\run.json`)
  return !!run && !run.done && !isStale(run)
}

async function refreshRun($: EngineInterface, runId: string, isCurrent: () => boolean = () => true): Promise<RunView | undefined> {
  const cat = await read($, catalogAtom)
  if (!cat) return undefined
  const dir = `${cat.runsDir}\\${runId}`
  const run = await readJson<RunJson>($, `${dir}\\run.json`)
  if (!run) return undefined
  const cards: Card[] = []
  for (const name of asList(run.targets)) {
    const meta = await readJson<MetaJson>($, `${dir}\\${name}\\meta.json`)
    const status = cardStatus(meta, run)
    const live = status === 'running' || status === 'waiting'
    let log = ''
    if (live) {
      // The answer's own lines first; progress and warnings (stderr) while it has written none yet.
      const out = await tailLines($, `${dir}\\${name}\\stdout.log`, LOG_LINES)
      log = (out.length ? out : await tailLines($, `${dir}\\${name}\\stderr.log`, LOG_LINES)).join('\n')
    }
    const result = live ? '' : (await readText($, `${dir}\\${name}\\result.md`)).trim()
    const error = live || status === 'ok' ? '' : (await tailLines($, `${dir}\\${name}\\stderr.log`, 6)).join('\n')
    let hasLog = false
    try { const st = await $.fs.stat(`${dir}\\${name}\\stderr.log`); hasLog = st.kind === 'file' && st.size > 0 } catch { /* none */ }
    cards.push({
      name, status, log, result, error, hasLog,
      seconds: meta?.seconds ?? 0, timeout: meta?.timeout ?? run.timeout ?? 0,
      model: meta?.model ?? '', effort: meta?.effort ?? '', exit: meta?.exit ?? null, warning: meta?.warning ?? '',
    })
  }
  // A worker that died before it could record its error leaves only its own stderr behind.
  let error = run.error ?? ''
  if (!run.done && !error) error = (await tailLines($, `${dir}\\worker-stderr.log`, 4)).join('\n')
  // Not done long after it must have ended (agents plus -Check each get the time limit): its worker was
  // killed or the PC restarted. Polling stops; "중지" closes the run (ask-ai -Cancel sees the worker gone).
  const stale = isStale(run)
  if (stale && !error) error = '작업 프로세스가 끝난 것 같아요. 중지를 누르면 정리됩니다.'
  const view: RunView = {
    runId, done: !!run.done, cancelled: !!run.cancelled, prompt: run.prompt ?? '',
    role: run.role ?? '', mode: run.mode ?? '', cwd: run.cwd ?? '', files: asList(run.files).join(', '),
    started: run.started ?? '', timeout: run.timeout ?? 0, error, stale, cards,
  }
  // Write only when something changed: every write redraws the pane.
  const json = JSON.stringify(view)
  if (!isCurrent()) return undefined // another run is shown now
  if (json !== lastRunJson) {
    lastRunJson = json
    await update($, runAtom, () => view)
  }
  return view
}

async function loadHistory($: EngineInterface) {
  const cat = await read($, catalogAtom)
  if (!cat) return
  let entries: { name: string; kind: string }[] = []
  try { entries = await $.fs.list(cat.runsDir) } catch { return }
  const ids = entries.filter(e => e.kind === 'dir' && RUN_ID.test(e.name)).map(e => e.name).sort().reverse().slice(0, HISTORY_SIZE)
  const items: HistoryItem[] = []
  for (const runId of ids) {
    const run = await readJson<RunJson>($, `${cat.runsDir}\\${runId}\\run.json`)
    if (!run) continue
    const cards = []
    for (const name of asList(run.targets)) {
      const meta = await readJson<MetaJson>($, `${cat.runsDir}\\${runId}\\${name}\\meta.json`)
      cards.push({ name, status: cardStatus(meta, run), seconds: meta?.seconds ?? 0 })
    }
    items.push({ runId, started: run.started ?? '', prompt: run.prompt ?? '', cards })
  }
  const before = JSON.stringify(await read($, historyAtom))
  if (JSON.stringify(items) !== before) await update($, historyAtom, () => items)
}

function stopPolling($: EngineInterface) {
  pollGen++
  poller?.cancel()
  poller = undefined
  $.ui.status(undefined)
}

function startPolling($: EngineInterface, runId: string) {
  poller?.cancel()
  const gen = ++pollGen
  const isCurrent = () => gen === pollGen
  let misses = 0
  poller = $.clock.every(2000, () => {
    if (busy) return
    busy = true
    void (async () => {
      try {
        const view = await refreshRun($, runId, isCurrent)
        if (!isCurrent()) return
        if (!view) {
          // The run folder is gone or unreadable: stop after a few tries instead of polling forever, and
          // say so, or the pane would keep showing the run as going. Opening the pane again, or the run
          // from the history, reads it again.
          if (++misses >= 5) {
            stopPolling($)
            lastRunJson = ''
            await update($, runAtom, r => r && r.runId === runId
              ? { ...r, stale: true, error: '실행 기록(run.json)을 읽지 못해 확인을 멈췄어요. 패널을 다시 열거나 최근 실행에서 이 실행을 누르면 다시 읽습니다.' }
              : r)
          }
          return
        }
        misses = 0
        const finished = view.cards.filter(c => !['running', 'waiting'].includes(c.status)).length
        if (view.stale) { stopPolling($); return }
        if (view.done) {
          stopPolling($)
          const summary = view.cards.map(c => `${c.name} ${statusWord(c.status)}`).join(', ')
          $.ui.toast(`마스터클로드 완료: ${summary}`)
          void loadHistory($)
          for (const c of view.cards) void loadUsage($, c.name, true) // the run used some of the limits
        } else {
          $.ui.status(`마스터클로드: ${finished}/${view.cards.length} 완료`)
        }
      } finally {
        busy = false
      }
    })()
  })
}

function statusWord(s: string): string {
  return ({ ok: '완료', running: '실행 중', waiting: '대기', error: '오류', timeout: '시간 초과', cancelled: '중지됨', unavailable: '사용 불가' } as Record<string, string>)[s] ?? s
}

function statusColor(s: string): 'success' | 'error' | 'warning' | 'inactive' {
  if (s === 'ok') return 'success'
  if (s === 'running' || s === 'waiting') return 'warning'
  if (s === 'cancelled' || s === 'unavailable') return 'inactive'
  return 'error'
}

function fmtTime(sec: number): string {
  const s = Math.round(sec)
  return s >= 60 ? `${Math.floor(s / 60)}분 ${String(s % 60).padStart(2, '0')}초` : `${s}초`
}

function fmtClock(iso: string): string {
  const d = new Date(iso)
  if (isNaN(d.getTime())) return ''
  const p = (n: number) => String(n).padStart(2, '0')
  return `${p(d.getMonth() + 1)}/${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`
}

// A 10-cell bar of what is left of a limit.
function bar(remaining: number): string {
  const n = Math.max(0, Math.min(10, Math.round(remaining / 10)))
  return '█'.repeat(n) + '░'.repeat(10 - n)
}

function usageColor(remaining: number): 'success' | 'warning' | 'error' {
  return remaining < 15 ? 'error' : remaining < 40 ? 'warning' : 'success'
}

// "14:30" today, "12/11 14:30" on another day.
function fmtReset(iso: string | null): string {
  if (!iso) return ''
  const d = new Date(iso)
  if (isNaN(d.getTime())) return ''
  const p = (n: number) => String(n).padStart(2, '0')
  const time = `${p(d.getHours())}:${p(d.getMinutes())}`
  return d.toDateString() === new Date().toDateString() ? time : `${p(d.getMonth() + 1)}/${p(d.getDate())} ${time}`
}

const roleNames: Record<string, string> = { default: '일반', reviewer: '코드 리뷰어', planner: '설계자', 'second-opinion': '반대 의견' }

async function startRun($: EngineInterface, typedPrompt?: string) {
  // A second press (or Enter and the button together) while a run is starting would start a second
  // run: two writers in one folder when writing is allowed.
  if (starting) return
  starting = true
  try { await startRunOnce($, typedPrompt) } finally { starting = false }
}

async function startRunOnce($: EngineInterface, typedPrompt?: string) {
  const d = await getDraft($)
  if (typedPrompt !== undefined) d.prompt = typedPrompt
  // Save what was typed, once, now that a run starts.
  await update($, formAtom, f => ({ ...f, prompt: d.prompt, files: d.files, cwd: d.cwd }))
  const form = await read($, formAtom)
  const cat = await read($, catalogAtom)
  if (!cat) { await update($, noteAtom, () => '먼저 모델 목록을 불러와야 해요.'); return }
  // One run at a time: a second one started while the first still works could edit the same folder.
  // Both the run this pane started and the one shown are read again from disk: the shown one may be
  // an old run opened from the history while the started one still works.
  const ids = new Set([await read($, activeAtom), (await read($, runAtom))?.runId ?? ''].filter(Boolean))
  for (const id of ids) {
    if (await isLive($, cat.runsDir, id)) { await update($, noteAtom, () => '진행 중인 실행이 있어요. 끝나거나 중지한 뒤 시작하세요.'); return }
  }
  if (!form.prompt.trim()) { await update($, noteAtom, () => '맡길 작업을 입력하세요.'); return }
  if (form.targets.length === 0) { await update($, noteAtom, () => 'AI를 하나 이상 고르세요.'); return }
  if (form.write && (form.targets.length !== 1 || form.targets[0] === 'local')) {
    await update($, noteAtom, () => '쓰기 허용은 AI 하나(로컬 제외)만 고를 때 쓸 수 있어요.'); return
  }
  const isSet = (v: string | undefined) => !!v && v !== UNSET
  const realModel = (t: string) => (isSet(form.models[t]) && form.models[t] !== CLI_DEFAULT ? form.models[t] : t === 'local' ? cat.models.local?.[0] : undefined)
  const hasEfforts = (t: string) => effortsFor(cat, t, realModel(t)).length > 0
  const missing = form.targets.flatMap(t => [
    ...(t !== 'local' && !isSet(form.models[t]) ? [`${t} 모델`] : []),
    ...(hasEfforts(t) && !effortsFor(cat, t, realModel(t)).includes(form.efforts[t] ?? '') ? [`${t} 추론 강도`] : []),
  ])
  if (missing.length) { await update($, noteAtom, () => `선택하세요: ${missing.join(', ')}`); return }

  const cwd = form.cwd.trim() || await $.session.cwd()
  try {
    const st = await $.fs.stat(cwd)
    if (st.kind !== 'dir') throw new Error('not a folder')
  } catch {
    await update($, noteAtom, () => `작업 폴더가 없어요: ${cwd}`); return
  }

  await update($, noteAtom, () => '실행을 시작하는 중…')
  const inbox = `${cat.runsDir}\\_inbox\\${Date.now()}-${Math.random().toString(36).slice(2, 8)}.md`

  const args = ['-Background', '-PromptFile', inbox, '-To', form.targets.join(','), '-Role', form.role, '-Cwd', cwd]
  const models = form.targets.filter(t => t !== 'local' && form.models[t] !== CLI_DEFAULT).map(t => `${t}=${form.models[t]}`)
  const efforts = form.targets.filter(hasEfforts).map(t => `${t}=${form.efforts[t]}`)
  if (models.length) args.push('-Model', models.join(','))
  if (efforts.length) args.push('-Effort', efforts.join(','))
  if (form.files.trim()) args.push('-Files', form.files.trim())
  if (form.write) args.push('-Write')

  try {
    await $.fs.write(inbox, form.prompt)
    const r = await askAi($, args, 60_000)
    const out = lastJsonLine(r.stdout) as { runId?: string } | undefined
    if (!out?.runId) throw new Error((r.stderr || r.stdout).trim().split(/\r?\n/).slice(-3).join(' ') || `exit ${r.exitCode}`)
    const runId = out.runId
    await update($, activeAtom, () => runId)
    await update($, expandedAtom, () => '')
    await update($, noteAtom, () => '')
    stopPolling($) // the run shown before may still be polled
    // Taken right after the stop, before any await: a run opened from the history meanwhile wins.
    const gen = pollGen
    lastRunJson = ''
    await refreshRun($, runId, () => gen === pollGen)
    if (gen === pollGen) startPolling($, runId)
    void loadHistory($)
  } catch (err) {
    await update($, noteAtom, () => `실행 실패: ${String(err).slice(0, 300)}`)
  } finally {
    try { await $.fs.remove(inbox) } catch { /* the run keeps its own copy */ }
  }
}

// "중지": asks the run to stop; a failure is shown, and the run is read again (a run whose worker was
// gone is closed by the script at once).
async function cancelRun($: EngineInterface, runId: string) {
  // Taken before the wait: another run opened meanwhile bumps it, and this reply then changes nothing.
  const gen = pollGen
  try {
    const r = await askAi($, ['-Cancel', runId], 30_000)
    if (r.exitCode !== 0) throw new Error((r.stderr || r.stdout).trim().split(/\r?\n/).slice(-2).join(' ') || `exit ${r.exitCode}`)
  } catch (err) {
    await update($, noteAtom, () => `중지 요청 실패: ${String(err).slice(0, 200)}`)
    return
  }
  if (gen !== pollGen) return
  const view = await refreshRun($, runId, () => gen === pollGen)
  if (gen !== pollGen) return
  if (view && !view.done && !poller) startPolling($, runId)
  if (view?.done) { stopPolling($); void loadHistory($) }
}

// Shows a run and polls it while it goes. `collapse`: close the opened card (a click in the history).
// A run whose run.json cannot be read is polled too, so a short failure recovers and a lasting one
// is reported (see startPolling).
async function showRun($: EngineInterface, runId: string, collapse = true) {
  stopPolling($) // the run shown before may still be polled
  const gen = pollGen // before any await, so a later click wins over this one
  if (collapse) await update($, expandedAtom, () => '')
  if (gen !== pollGen) return
  lastRunJson = ''
  const view = await refreshRun($, runId, () => gen === pollGen)
  if (gen !== pollGen) return
  if (view ? !view.done && !view.stale : (await read($, runAtom))?.runId === runId) startPolling($, runId)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    await $.command.register({ name: 'master-claude', description: '마스터클로드 패널 열기 (Codex, agy, Grok, 로컬 LLM에 작업 맡기기)' })
    void (async () => {
      if (!(await read($, catalogAtom))) await loadCatalog($)
      else void loadHistory($)
      const run = await read($, runAtom)
      if (run && !run.done) startPolling($, run.runId) // a run that was going before a reload
    })()
    void $.ui.open({ id: PANE, title: TITLE })
    return started
  })

  on('command.run', { command: 'master-claude' }, async $ => {
    const opened = await $.ui.open({ id: PANE, title: TITLE })
    void loadHistory($)
    // A run shown as going that nothing polls (its reads failed, or polling stopped): read it again.
    void (async () => {
      const run = await read($, runAtom)
      if (run && !run.done && !poller) await showRun($, run.runId, false)
    })()
    const surfaces = await $.session.surfaces()
    const where = surfaces.length ? surfaces.join(', ') : '없음'
    const placed = opened?.isPlaced ? '표시됨' : '표시 안 됨'
    return { text: `마스터클로드 패널을 열었어요. (연결된 화면: ${where} / 패널: ${placed})` }
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const els = $.ui.resolve(e)
    const { Box, Text, Button, Input, Select } = els
    const cat = await read($, catalogAtom)
    const form = await read($, formAtom)
    const run = await read($, runAtom)
    const history = await read($, historyAtom)
    const expanded = await read($, expandedAtom)
    const note = await read($, noteAtom)
    const usage = await read($, usageAtom)
    const d = await getDraft($)
    const sessionCwd = await $.session.cwd()

    const setForm = (fn: (f: Form) => Form) => { void update($, formAtom, fn) }
    const avail = (name: string) => cat?.providers.find(p => p.name === name)?.available ?? false

    const Long = (props: { k: string; text: string }) =>
      'Markdown' in els ? <els.Markdown key={props.k} text={props.text} /> : <Text>{props.text}</Text>

    if (!cat) {
      return (
        <Box flexDirection="column" gap="sm">
          <Text dimColor>{note || 'AI 목록을 불러오는 중…'}</Text>
          <Button key="reload" onPress={() => void loadCatalog($)}>다시 불러오기</Button>
        </Box>
      )
    }

    const providerRow = (
      <Box flexDirection="row" gap="sm" flexWrap="wrap">
        {CLIS.map(name => {
          const picked = form.targets.includes(name)
          return (
            <Button
              key={`t-${name}`}
              variant={picked ? 'primary' : 'secondary'}
              dimColor={!avail(name)}
              // One AI at a time: pressing another replaces the choice.
              onPress={() => { setForm(f => ({ ...f, targets: [name] })); const m = form.models[name]; if (m && m !== UNSET) void loadUsage($, name) }}
            >
              {name}{avail(name) ? '' : ' (꺼짐)'}
            </Button>
          )
        })}
      </Box>
    )

    // Usage beside the pickers once a model is chosen: one line per limit (agy has several groups).
    const usagePanel = (name: string) => {
      const chosen = name === 'local' || (form.models[name] !== undefined && form.models[name] !== UNSET)
      if (!chosen) return null
      const u = usage[name]
      // Reopened later: read again once the numbers are old (a failed read waits for the button).
      if (USAGE_PROVIDERS.includes(name) && (!u || (!u.error && Date.now() - new Date(u.at).getTime() > USAGE_MAX_AGE_MS))) void loadUsage($, name)
      let rows
      if (name === 'grok') rows = [<Text key="note" dimColor>계정 사용량 정보 없음 (Grok CLI 미제공)</Text>]
      else if (name === 'local') rows = [<Text key="note" dimColor>로컬: 사용량 제한 없음</Text>]
      else if (!u) rows = [<Text key="loading" dimColor>사용량 불러오는 중…</Text>]
      else if (u.error) rows = [
        <Text key="err" color="warning" wrap="truncate-end" maxLines={2}>사용량을 못 읽었어요: {u.error}</Text>,
        <Button key={`ur-${name}`} plain dimColor onPress={() => void loadUsage($, name, true)}>다시 읽기</Button>,
      ]
      else {
        // Label flush left, then the bar, the percentage right-aligned in 4 columns, then the reset time in a column of fixed width (empty
        // for a limit with none), so the bars line up whether a line has a reset time, a short one
        // ("14:30") or a long one ("12/11 14:30").
        const resets = u.lines.map(l => fmtReset(l.resets))
        const resetCols = Math.max(0, ...resets.map(r => r.length))
        rows = [
          ...u.lines.map((l, i) => (
            <Box key={`u-${l.label}`} flexDirection="row" gap="sm">
              <Box flexGrow={1} flexShrink={1}>
                <Text dimColor wrap="truncate-end">{l.label}</Text>
              </Box>
              <Text color={usageColor(l.remaining)}>{bar(l.remaining)}</Text>
              {/* Its own right-aligned column: spaces are narrower than digits in a proportional font,
                  so padding the text would still shift a "100%" row's bar to the left. */}
              <Box width={4} flexShrink={0} justifyContent="flex-end">
                <Text>{Math.round(l.remaining)}%</Text>
              </Box>
              {resetCols > 0 && (
                <Box width={resetCols} flexShrink={0}>
                  <Text dimColor>{resets[i]}</Text>
                </Box>
              )}
            </Box>
          )),
        <Box key="foot" flexDirection="row" justifyContent="space-between" gap="sm">
          <Text dimColor wrap="truncate-end">{[...u.info, `${fmtClock(u.at)} 기준`].join(' · ')}</Text>
          <Button key={`ur-${name}`} plain dimColor onPress={() => void loadUsage($, name, true)}>새로고침</Button>
        </Box>,
        ]
      }
      return (
        <Box key={`usage-${name}`} flexDirection="column" flexGrow={1} flexShrink={1}>
          {rows}
        </Box>
      )
    }

    const modelRows = form.targets.map(name => {
      const models = cat.models[name] ?? []
      const model = form.models[name] ?? UNSET
      const chosenModel = model !== UNSET && model !== CLI_DEFAULT ? model : name === 'local' ? models[0] : undefined
      // The efforts follow the chosen model (gemini-4-neon: up to xhigh, gpt-6.2-sol: up to ultra).
      const efforts = effortsFor(cat, name, chosenModel)
      const effort = form.efforts[name] && efforts.includes(form.efforts[name]) ? form.efforts[name] : UNSET
      // With no model list (no Codex model cache yet, say), still allow a run on the CLI's own default.
      const modelOptions = models.length ? models.map(m => ({ value: m })) : [{ value: CLI_DEFAULT, label: 'CLI 기본 모델' }]
      return (
        // Usage sits in the free space right of the pickers.
        <Box key={`m-${name}`} flexDirection="row" gap="md" alignItems="flex-start">
          <Box flexDirection="row" gap="sm" alignItems="center" flexShrink={0}>
            <Text>{name}</Text>
            {name === 'local'
              ? <Text dimColor>{models[0] ?? '서버 꺼짐'}</Text>
              : <Select
                  key={`model-${name}`}
                  options={[...(model === UNSET ? [{ value: UNSET, label: '모델 선택하세요' }] : []), ...modelOptions]}
                  value={model}
                  onSelect={v => { setForm(f => reconcileForm(cat, { ...f, models: { ...f.models, [name]: v } })); void loadUsage($, name) }}
                />}
            {efforts.length === 0
              ? <Text dimColor>강도 설정 없음</Text>
              : <Select
                  key={`effort-${name}`}
                  options={[...(effort === UNSET ? [{ value: UNSET, label: '강도 선택하세요' }] : []), ...efforts.map(x => ({ value: x, label: name === 'local' ? `생각 ${x}` : x }))]}
                  value={effort}
                  onSelect={v => setForm(f => ({ ...f, efforts: { ...f.efforts, [name]: v } }))}
                />}
          </Box>
          {usagePanel(name)}
        </Box>
      )
    })

    const runDir = run ? `${cat.runsDir}\\${run.runId}` : ''

    const cards = run?.cards.map(c => {
      const open = expanded === c.name
      const live = c.status === 'running' || c.status === 'waiting'
      // A failed agent shows why first (stderr), then whatever it printed before it failed.
      const body = c.status === 'ok' ? c.result : [c.error && `오류:\n${c.error}`, c.result].filter(Boolean).join('\n\n')
      const timing = live
        ? `${fmtTime(c.seconds)}${c.timeout ? ` / 제한 ${fmtTime(c.timeout)}` : ''}`
        : `${fmtTime(c.seconds)}${c.exit !== null ? ` · 종료 코드 ${c.exit}` : ''}`
      return (
        <Box key={`card-${c.name}`} flexDirection="column" borderStyle="round" paddingX={1} gap="xs">
          <Box flexDirection="row" justifyContent="space-between">
            <Text bold>{c.name} <Text dimColor>{[c.model, c.effort].filter(x => x && !x.startsWith('(')).join(' · ')}</Text></Text>
            <Text color={statusColor(c.status)}>{statusWord(c.status)} <Text dimColor>{timing}</Text></Text>
          </Box>
          {c.warning !== '' && <Text color="warning" wrap="truncate-end" maxLines={3}>파일 일부를 못 넣었어요: {c.warning}</Text>}
          {live && (c.log
            ? <Text dimColor wrap="truncate-end" maxLines={LOG_LINES}>{c.log}</Text>
            : <Text dimColor>출력 기다리는 중…</Text>)}
          {!live && body !== '' && (open
            ? <Long k={`full-${c.name}`} text={body} />
            : <Text dimColor={c.status !== 'ok'} wrap="truncate-end" maxLines={6}>{body}</Text>)}
          {!live && (
            <Box flexDirection="row" gap="sm" flexWrap="wrap">
              {body !== '' && (
                <Button key={`exp-${c.name}`} dimColor onPress={() => void update($, expandedAtom, x => (x === c.name ? '' : c.name))}>
                  {open ? '접기' : '전체 보기'}
                </Button>
              )}
              {c.result !== '' && <Button key={`res-${c.name}`} dimColor onPress={() => openPath($, `${runDir}\\${c.name}\\result.md`)}>결과 파일 열기</Button>}
              {c.hasLog && <Button key={`log-${c.name}`} dimColor onPress={() => openPath($, `${runDir}\\${c.name}\\stderr.log`)}>로그 열기</Button>}
            </Box>
          )}
        </Box>
      )
    })

    const runInfo = run && [
      roleNames[run.role] ?? run.role,
      run.mode === 'write' ? '쓰기 허용' : '읽기 전용',
      run.cwd && `폴더 ${run.cwd}`,
      run.files && `파일 ${run.files}`,
      run.started && `시작 ${fmtClock(run.started)}`,
      run.timeout ? `제한 ${fmtTime(run.timeout)}` : '',
    ].filter(Boolean).join(' · ')

    const historyRows = history
      .filter(item => item.runId !== run?.runId)
      .map(item => (
        // Never name a variable `h` in this file: JSX compiles to calls of the global `h`.
        <Button key={`hist-${item.runId}`} plain onPress={() => void showRun($, item.runId)}>
          <Text dimColor>{fmtClock(item.started)}</Text> {item.prompt.replace(/\s+/g, ' ').slice(0, 48)}{' '}
          <Text dimColor>{item.cards.map(c => `${c.name} ${statusWord(c.status)}${c.seconds ? ` ${fmtTime(c.seconds)}` : ''}`).join(', ')}</Text>
        </Button>
      ))

    return (
      <Box flexDirection="column" gap="sm">
        {providerRow}
        {modelRows}
        <Select
          key="role"
          label="역할"
          options={(cat.roles.length ? cat.roles : ['default']).map(r => ({ value: r, label: roleNames[r] ?? r }))}
          value={form.role}
          onSelect={v => setForm(f => ({ ...f, role: v }))}
        />
        <Input
          key="cwd"
          label="작업 폴더"
          placeholder={sessionCwd}
          value={d.cwd}
          onInput={v => { d.cwd = v }}
          onSubmit={v => { d.cwd = v }}
        />
        <Input
          key="files"
          label="파일"
          placeholder="참고할 파일 경로 (쉼표로 여러 개, 선택)"
          value={d.files}
          onInput={v => { d.files = v }}
          onSubmit={v => { d.files = v }}
        />
        <Input
          key="prompt"
          rows={3}
          placeholder="맡길 작업을 적으세요"
          submitLabel="실행"
          value={d.prompt}
          onInput={v => { d.prompt = v }}
          onSubmit={v => void startRun($, v)}
        />
        <Box flexDirection="row" gap="sm" flexWrap="wrap">
          <Button key="run" variant="primary" onPress={() => void startRun($)}>실행</Button>
          <Button key="write" onPress={() => setForm(f => ({ ...f, write: !f.write }))}>
            {form.write ? '쓰기 허용: 켜짐' : '읽기 전용'}
          </Button>
          <Button key="reload" dimColor onPress={() => void loadCatalog($)}>목록 새로고침</Button>
        </Box>
        {note !== '' && <Text color="warning">{note}</Text>}

        {run && (
          <Box flexDirection="column" gap="sm" marginTop={1}>
            <Text bold wrap="truncate-end" maxLines={2}>{run.prompt}</Text>
            <Text dimColor wrap="truncate-end" maxLines={2}>{runInfo}</Text>
            {run.error !== '' && <Text color="error" wrap="truncate-end" maxLines={4}>실행 오류: {run.error}</Text>}
            {cards}
            <Box flexDirection="row" gap="sm" flexWrap="wrap">
              {!run.done && (
                <Button key="cancel" onPress={() => void cancelRun($, run.runId)}>중지</Button>
              )}
              {run.done && (
                <Button
                  key="verify"
                  variant="primary"
                  onPress={() => void $.prompt.fill({ text: `마스터클로드 실행 ${run.runId} 결과를 검증해줘. (& "$HOME\\.claude\\skills\\ask-ai\\ask-ai.ps1" -Show ${run.runId})` })}
                >
                  Claude에게 검증 맡기기
                </Button>
              )}
              <Button key="folder" dimColor onPress={() => openPath($, runDir)}>실행 폴더 열기</Button>
            </Box>
          </Box>
        )}

        {historyRows.length > 0 && (
          <Box flexDirection="column" gap="xs" marginTop={1}>
            <Text bold>최근 실행</Text>
            {historyRows}
          </Box>
        )}
      </Box>
    )
  })
}
