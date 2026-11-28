# Changelog

All notable changes to this gem. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the gem follows
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.3.2] - 2026-11-28

Public methods for what host apps copied from private code. No change for existing callers.

### Added

- `Tree#peek_view(budget = DEFAULT_VIEW_BUDGET, logger: nil)`: the Shown that `shown_view(budget)`
  would return now, with nothing saved (no view row created or updated, no batch state changed).
  It replaces calls to the private `line_sizes`, `refit` and `within_budget`. `shown_view` and
  `peek_view` share the same private steps, so they cannot drift.
- `Compactor#compress_request(i)` and `Compactor#merge_request(level, i)`: the messages the first
  model call for that node sends, as `[{role: "system", content: COMPACT_SYSTEM}, {role: "user",
  content: "<chat>...</chat>"}, {role: "user", content: step}]` (the context message is left out
  when there is no context). Nil when the node needs no call. No model call. `compress` and
  `merge` send exactly these messages.
- `Pump.startable(tree, busy = Set.new, slots: JOBS)`: the nodes a pump pass would start now.
  `Pump::Runner` uses it.
- `test/public_api_test.rb` pins the public API that host apps call (names, visibility,
  parameters). See "Public API" in the README.

### Changed in 0.3.1 (missing from its release notes)

- 0.3.1 changed the return value of the private `Tree#refit(record, budget, total, sizes)` (models.rb)
  from the parts to `[parts, merging]`. It is not public API, but host code that calls it directly must
  take both values. Use `Tree#peek_view` instead.

## [0.3.1] - 2026-11-27

### Migration for existing installs

Add the `ric_views.merging` boolean column in a new Rails migration:

```ruby
def change
  RubyLLM::InfiniteContext::Schema.add_merging(self)
end
```

Run the migration and restart the app. The column is non-null with a default of
`false`. Fresh installs include it automatically. Until the migration runs, views
still work, but an unfinished merge batch resumes only after the view passes its
budget again. With the column, the batch can resume below that budget and finish
at half the budget.

### Added

- Chat options to tune the chats the gem builds (audit of Nov 27, IC1): `thinking:` (`false`,
  `true`, or a Hash of `effort:`, `budget:`, `display:`), `reasoning_effort:`,
  `max_output_tokens:` and `temperature:`, in `chat_options:`, `compactor_options:` and
  `InfiniteContext.compactor_chat_options`. Before, only the four build keys were accepted,
  so a Fireworks open-weight compactor thought with no limit for every summary line. Unknown
  keys and values of the wrong kind still raise.

### Fixed

- The prompt cache broke on every turn once the view was full (audit of Nov 27, IC2). Ported
  from the Rust crate's fold.rs:
  - Sawtooth batching: the budget is the high limit and budget / 2 the low one. Each message
    only appends its line until the view passes the high limit; then one batch merges down to
    the low limit. A batch that waits for parents stays open (`Fold#merging?`), saved in the
    new `ric_views.merging` column. Apps installed before 0.3.1 add it with a migration:
    `def change = RubyLLM::InfiniteContext::Schema.add_merging(self)` (until then views read
    as "not merging").
  - `most_due` measures a pair from its end, `(T - last) / 2^level`, not from its first
    message, so the newest lines fold first and the old prefix stays the same.
  - `Manager#turn` renders the view before it logs the user's message, so the message is sent
    once (as the prompt), not also as the view's last line.
  - `Manager#turn` sends the view as `CacheMark` blocks with a cache breakpoint for Anthropic
    chats (`Manager::CACHE_MARK_PROVIDERS`), and keeps the mark for the next turn. Other
    providers get one instruction string, as before. New: `CacheMark.shown_plan`.
- A merge sent the stretch it was merging back as its own prior context (audit of Nov 27, IC6):
  `Compactor#merge` now reads the lines before `TreeMath.first(level, i)`, not `last`.

## [0.3.0]

### Added

- An opt-in `search(words, before)` tool, requested by a GXB app: in a long tree the agent
  could not find a message from its words, because zoom walks the tree one line at a time and
  reaches its per-turn cap. Search returns message ids, the date as the `date` tool gives it,
  and the label of the view line that covers each message; never text, kind or length. The
  agent then reads a hit with `zoom(id, 1)`.
  - Off by default: `Tools.for_turn(tree, turn)` still returns exactly `zoom`, `read` and
    `date`. Turn it on with `search: true` in `Tools.for_turn`, `attach`, `Manager.new`,
    `has_infinite_context` or `with_infinite_context`.
  - `search_mask:`: a callable (text in, masked text out) applied before matching, so a value
    the host screens can never match. It must replace flagged spans with spaces (a word such
    as `[masked]` would be searchable itself). A mask that raises or returns a non-String
    makes that message not match, and the count is logged. A host that screens text must
    pass one.
  - Matching in Ruby over this tree's own messages only, never in SQL (works with
    `encrypt_text`; no index, no write, no model call). NFKC and case folding; whole words;
    prefix only for words of 5 or more letters with letters only; a word with a digit or a
    symbol matches a whole space-separated token only, apart from symbols at the token's ends
    (`12345` matches in `#12345,` but never in `123456789`, `12345.678` or `id::12345`).
  - Limits: 10 results, all-word matches first, then partial matches ("N of M words"),
    newest first within each; `before:` pages back; 3 searches per turn (`search_cap:`); at
    most 20,000 messages and 2 seconds per search, with a note of which ids were searched.
  - The logger gets one line per call (a status and counts), no query words and no text.
- `Turn#searches`, the number of searches in the turn (memory only), and
  `Turn#claim_search!(cap)`, which takes one search under a lock.
- `attach` and `with_infinite_context` take `logger:` and pass it to the Manager.

### Changed

- `Manager#turn` builds the instructions from `Tree#shown_view` (the same lines as before), so
  the search tool can name the covering line of the view shown this turn.

## [0.2.3] - not yet released

### Fixed

- The view could be larger than its budget. In one app a view at `tokens: 20_000` (80,000
  bytes) was 101,096 bytes. Found by a GXB app's tree check. Four causes, all fixed:
  - A saved view was fitted only when new entries arrived. When the pump later built the
    nodes behind its lines, each line grew from the placeholder to its summary, and nothing
    merged them. Now the saved view is fitted again at every read. The fit only merges
    lines, so the saved view stays stable, and it is saved only when it changed.
  - The fold counted the text of each line, but not its `id+n|` label, its line break or
    the `<chat>` tags (about 2% over). Now the budget covers the whole rendered view.
  - While parents were not built, the fold stopped over budget with no limit. Now the
    lines shown merge the most due pairs anyway; a merged line shows the placeholder (the
    agent can zoom it) until the pump builds it. This merge is not saved, so the pump's
    order does not change.
  - A short entry with no node was counted as the 30-byte placeholder but shown word for
    word (up to 512 bytes). Now it counts at its own size.
- A last guard: if the view is still over budget, `Tree#view_lines` leaves out the oldest
  lines behind one short line ("(messages 0 to N are left out here to fit the view; zoom(id,
  1) still opens any of them)", with no `id+n|` label) and logs the counts (no text) to the
  `logger:` it is given (the Manager passes its own). What the agent receives, with the
  `<chat>` tags, is never over the budget.
- The compactor's context (`Tree#context_before`) could also pass its 24 KB budget while
  parents were pending. It now leaves out its oldest lines the same way (no forced merge,
  so the compactor never reads a placeholder for a stretch the pump has not built).
- Two readers of the same saved view could write it at the same time, and a reader with
  older node sizes could undo a newer reader's merges. A changed view is now written under
  the tree's row lock, fitted again from the row as it is then.
- The README and a code comment showed `view_lines(budget: 80_000)`; the budget is a
  positional argument: `view_lines(80_000)`.

### Added

- `Pump::Runner` hooks. `before_pass:` is called before each pass with the number of nodes
  it would start; if it returns false or raises `Pump::Hold`, the run ends before the pass
  sends anything (`held?` is true). An error in it ends the run too and is logged by class.
  `on_result:` is called once per node result with a `Pump::Result` (`level`, `index`,
  `ok`, `tries`; numbers only), also for a pass that ended with an error. A `StandardError`
  in it is logged by class and ignored; any other exception (`Interrupt`) is raised after
  every result was reported and after the pass's own error, if there is one. No result is lost.
- `RubyLLM::InfiniteContext.render_view(lines)`: the view as the agent receives it.
- `Tree#shown_view(budget, logger:)`: the lines shown with the parts behind them and the
  number of lines left out. `CacheMark.shown_blocks(shown, ...)` plans the cache blocks
  against those parts, and sends no mark when lines were left out.
- `MIN_VIEW_BUDGET` (256 bytes). A smaller view budget raises `ArgumentError`.

### Changed

- Views now merge a little earlier than before (labels and line breaks count), so a saved
  view can change shape at the first read after the upgrade. It only merges; no line splits.
- A view read loads the sizes of the nodes at the recent end of the view only, not of every
  node, so it does not grow slower with the log.

## [0.2.2] - not yet released

### Fixed

- `zoom(id, n)` with `n` of 2 or more recorded the wrong line as opened. It recorded the
  left child it showed (the line `id+n/2`), not the line it opened (`id+n`). So the repeat
  guard treated `zoom(id, 2)` and `zoom(id, 1)` as the same line: after `zoom(id, 2)`, the
  agent could not open message `id` (the even message of the pair) in that turn, and after
  `zoom(id, 1)` it could not open the pair. Zooms with `n` of 4 or more did not block each
  other, but the "already opened" message named the child, not the line. Now a zoom records the
  line it opened. A repeat of the same zoom is still refused, both children and both
  messages of a pair can be opened in the same turn, and the per-turn cap counts each opened
  line once. Found by a GXB app's tree check.
- The counters had the same error. For `n` of 2 or more, the zoom event (`level`, `i`) and
  the node's `dig_count` and `last_dug_at` were recorded on the left child, not on the line
  opened. Now they are recorded on the line opened: `zoom(id, n)` counts node
  `(log2(n), id / n)`. Zoom events written by 0.2.0 and 0.2.1 are one level too low for `n`
  of 2 or more: an event at `(level, i)` with `leaf_idx` nil was really an open of
  `(level + 1, i / 2)`. Message zooms (`zoom(id, 1)`, `leaf_idx` set) were recorded
  correctly. Because the pump stores short messages as level-0 nodes, the even message of
  each pair also got the dig counts of its pair. A node's `dig_count` can mix both kinds of
  open, so it cannot be corrected by itself; to correct old counters, rebuild `dig_count`
  and `last_dug_at` from the zoom events with the mapping above.

## [0.2.1] - not yet released

### Fixed

- `Pump::Runner` could wait forever. The main thread waited for one result from every worker
  thread, and a worker sent its result only after a normal end or a `StandardError` inside
  the Rails executor. A worker that ended any other way (an exception that is not a
  `StandardError`, an error in the executor's own hooks, a killed thread) or that never ended
  (stuck on a lock) left the pump waiting with no error. Found in production in one of GXB's
  apps, where five workers sat on a lock with no network traffic. Now:
  - Every worker sends exactly one result, whatever ends it. A `StandardError` in the
    executor's hooks and a killed worker are logged, and the node is tried again.
  - An exception that is not a `StandardError` (`NoMemoryError`, `SystemStackError`,
    `Interrupt`) is raised in the calling thread after the pass, like `ProtocolError`.
  - Each pass has a limit, `pass_timeout:` (15 minutes by default, `nil` for none). Past it,
    the log gets each stuck worker's location (file, line and method only), the stuck
    threads are stopped, and the run raises `RubyLLM::InfiniteContext::PumpTimeout` (or a
    fatal error that a worker reported before the limit). From that point no worker starts
    to store a node, and a store already running gets 5 seconds to finish before the kill.
    A thread that ignores the kill is left behind and logged. A model call that was already
    sent cannot be taken back.
  - A node counts as built only when the Rails executor has finished too. A logger that
    raises no longer stops a worker from reporting.
  - If every worker has ended and a result is still missing, the run raises
    `RubyLLM::InfiniteContext::PumpWorkerLost` at once.
  - If the calling thread leaves a pass early (an `Interrupt` there, for example), the
    workers of that pass are stopped.
- The pump loads RubyLLM's lazy constants once, before its first worker starts, so the
  workers do not autoload them at the same time. The README ("Threads") shows how to do the
  same for your own builder in a rake task or another process that does not eager-load.
- `PumpJob` has no retry: a stopped pump fails the job once.

## [0.2.0] - not yet released

### Added

- `RubyLLM::InfiniteContext.encrypt_text = true`: Active Record Encryption (non-deterministic)
  on `ric_entries.text` and `ric_nodes.text`. It works if the models load before or after the
  setting, declares `encrypts` once, and cannot be turned off again in the same process. The
  gem never searches these columns in SQL, so every feature works with it on. The README shows
  the setup, the rules, and how to declare it yourself with `to_prepare`.
- `RubyLLM::InfiniteContext.required_protocol = :chat_completions`: every chat the gem builds
  or uses (the compactor, the pump and `PumpJob`, each turn of `attach` and the
  `Model` concern, and chats passed in by the caller) must use that protocol. Any other
  protocol, none, a chat whose protocol cannot be read, or a fallback to another provider
  raises `RubyLLM::InfiniteContext::ProtocolError` before a request is sent. `BatchImport`
  (`submit` and `collect!`) always raises `ProtocolError` under this rule, before it logs or
  submits anything: provider batch jobs are not chat completions calls. Load old threads with
  `tree.append` and `Pump::Runner` instead.
- `rake test:encrypted` runs the library tests again with encryption on; `rake` runs both.

### Changed

- `Manager#turn` builds the chat before it logs the user's message, so a chat that fails to
  build leaves no half turn in the log.
- The pump stops and raises on a `ProtocolError` instead of logging it and retrying.

## [0.1.0] - 2026-11-09

First version. The gem is not on rubygems.org yet.

### Added

- The log, the summary tree and the saved views: `ric_entries`, `ric_nodes`, `ric_views`,
  `ric_zoom_events` and `ric_trees` (json columns and row locks, so SQLite and Postgres both
  work). Install with `rails g ruby_llm:infinite_context:install`.
- The compactor, with up to 5 tries to fit a node under 512 bytes, and the pump that builds
  the tree in parallel (`Pump::Runner`, `PumpJob` for ActiveJob).
- Saved views that fit a byte budget the caller picks, with the sawtooth merge. Budgets are
  bytes everywhere; `tokens:` and `20_000.tokens` (after
  `using RubyLLM::InfiniteContext::Tokens`) convert once at the API edge at 4 bytes per token.
- The `zoom`, `read` and `date` tools, with a repeat-zoom guard and a per-turn cap.
- Counters: `dig_count`, `last_dug_at` and the zoom-event table. No rewrites yet.
- Tool call and result are summarized as a pair.
- Prompt-cache marks for providers with explicit breakpoints (Anthropic).
- `RubyLLM::InfiniteContext.attach` (also `Manager.attach`) and the `Model` concern with
  `has_infinite_context`.
- `provider:`, `protocol:`, `assume_model_exists:` and `context:` pass-through for the chats the
  gem builds (`chat_options:`, `compactor_options:`, `compactor_chat_options`). RubyLLM 2.1.1
  sends an OpenAI-provider chat to the Responses API by default; Fireworks and other
  OpenAI-compatible services need `protocol: :chat_completions`. See the README.
- `BatchImport` for compressing an existing long thread at batch prices with `RubyLLM::Batch`.
- A public, synthetic benchmark in `bench/` (not part of the gem package), and a spend guard
  for paid benchmark rounds. Paid runs are disabled in this release; the guard has only been
  tested over a fake network.

### Differences to know about

- `has_infinite_context` is a plain concern: the model needs `acts_as_chat` as well. The record
  names the model, and each turn builds a fresh chat from it. The record's own message history
  is not sent; the tree is the memory.
- The `20_000.tokens` literal needs `using RubyLLM::InfiniteContext::Tokens`. The `tokens:`
  keyword does not.
- The agent tools are `zoom`, `read` and `date`.
- The action on repeated digs ships as `:none` only. The counters are there so a later release
  can decide from data.

### Known limits

- Token budgets use a rough 4 bytes per token. For exact budgets, pass bytes.
- Nothing in this release has been run against a live model provider by its authors' test
  suite; the suite uses a fake network.
