export type Provider = { name: string; label: string; available: boolean; detail: string }

export type Catalog = {
  providers: Provider[]
  models: Record<string, string[]>
  /** Provider-wide efforts, used when a model's own list is unknown. */
  efforts: Record<string, string[]>
  /** Efforts each model takes, as its CLI reports them (an empty list: the model has no effort setting). */
  modelEfforts?: Record<string, Record<string, string[]>>
  /** A model's own default effort, where the CLI says (codex). */
  defaultEffort?: Record<string, Record<string, string>>
  defaults: Record<string, { model: string | null; effort: string | null }>
  roles: string[]
  runsDir: string
}

export type Form = {
  targets: string[]
  models: Record<string, string>
  efforts: Record<string, string>
  role: string
  prompt: string
  files: string
  cwd: string
  write: boolean
}

export type Card = {
  name: string
  status: string
  seconds: number
  timeout: number
  model: string
  effort: string
  exit: number | null
  /** Files that did not fit the provider's inline limit ('' when all fit). */
  warning: string
  /** Last lines of the live log while running; empty once finished. */
  log: string
  result: string
  error: string
  /** The agent wrote a stderr.log ("로그 열기" is shown only then). */
  hasLog: boolean
}

export type RunView = {
  runId: string
  done: boolean
  cancelled: boolean
  prompt: string
  role: string
  mode: string
  cwd: string
  files: string
  started: string
  timeout: number
  /** Why the run stopped early ('' when it did not). */
  error: string
  /** Not done long past its time limit: its worker is gone (polling stops). */
  stale: boolean
  cards: Card[]
}

/** Account usage of one provider, from `ask-ai.ps1 -Usage <provider>`. */
export type Usage = {
  provider: string
  /** ISO time it was read. */
  at: string
  /** One line per limit: remaining is a percentage (0-100), resets an ISO time or null. */
  lines: { label: string; remaining: number; resets: string | null }[]
  info: string[]
  note: string
  error: string
}

export type HistoryItem = {
  runId: string
  started: string
  prompt: string
  cards: { name: string; status: string; seconds: number }[]
}

declare module 'claude-code' {
  interface PluginState {
    'master-claude': {
      catalog: Shaped<Catalog | null>
      form: Shaped<Form>
      run: Shaped<RunView | null>
      history: Shaped<HistoryItem[]>
      usage: Shaped<Record<string, Usage>>
      expanded: Shaped<string>
      note: Shaped<string>
      /** The run this pane started last ('' for none). */
      active: Shaped<string>
    }
  }
}
