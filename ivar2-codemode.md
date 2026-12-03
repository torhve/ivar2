# ivar2 codemode — full plan

Status: **design complete, ready to implement** (2026-12-03). One prior open question from
the 2026-12-03 draft is now answered: the sandbox exists and works. The `modules/lua/`
sandbox was rewritten to run under bubblewrap (commit `ad0c8ff`), and the async RPC runner
was prototyped on the bot host (mirk). Everything below builds on verified pieces.

Verified facts this doc relies on (all measured on mirk, `172.16.36.12`):

- bwrap 0.12 works unprivileged: `--unshare-all --unshare-user` gives user+PID+net+IPC+UTS+cgroup
  namespaces plus a seccomp filter. Config secrets, `/etc/shadow`, host `/proc` all unreachable.
  (`--disable-userns` is broken on this build — omit it; the sandbox env strips `io`/`os`, so
  nested-namespace syscalls are unreachable from script code anyway.)
- Memory: inherited `ulimit -v 25000` gives ~19 MB usable Lua heap. Measured: unique-string
  allocation dies at 19.2 MB; a 24 MB raw `mmap` returns ENOMEM; a 20 000-row JSON build uses
  under 10 % of the budget.
- CPU: `ulimit -t 3` kills compute loops; exit status 137 maps to a friendly message.
- RPC runner: a fork + FFI `execv` bwrap child talks to a cqueues coroutine over pipes. Frame
  round-trips in 0 ms while the event loop ran 60 heartbeat ticks across the 0.3 s wait. Child
  reaped on SIGCHLD, no zombie.
- cqueues signal rule (from the cqueues manual, Linux signalfd section): blocked signals are the
  only ones `signal.listen` can see. ivar2 already ships this pattern for TERM/INT/HUP
  (`ivar2.lua:908-912`): `signal.block` once, `signal.listen` once, never recreate.
- bwrap 0.12 on this host does not pass inherited file descriptors into the child. RPC therefore
  rides **stdin/stdout**, not a private fd. The spike proved both directions work that way.

## Goal, in one paragraph

The laiko voice answers chat; when codemode is enabled, the same voice may also act. Its one
model request carries exactly one tool, `lua`. When a question needs a live fact, the model calls
that tool with a Lua script. ivar2 runs the script in the bubblewrap sandbox and hands what the
script printed back to the model as the tool result; the model then writes the answer. The script
calls tools through a brokered pipe; each call costs one HTTP round-trip, never one model
round-trip. There is no command trigger: the model decides when to act, and with codemode off the
tool is never offered, so no path reaches the sandbox at all. The model never touches
`loadstring`, the FIFO, `simplehttp`, the config table, or the filesystem. The sandbox child can
die in any way it likes without touching the bot.

## Non-goals

- Separate chat commands (`!ivar`, tier 1 of the old draft), JSON-plan turns (tier 2), and the
  fenced-script act path: all superseded. One laiko voice, one `lua` tool call to act. The fence
  path retired because a tool-call tuned model reaches for its template's native call syntax when
  asked to write code as prose, and that raw syntax was landing in the channel.
- Persistent sessions, sticky VMs, write tools, private data. See "Future".
- Sandboxing anything in-process. There is no sufficient in-process Lua sandbox. See "Escapes".

## Threat model

The attacker is any nick on the public network. Trigger text and channel history are
attacker-controlled and enter the model prompt. The model is semi-trusted: its output is
attacker-influenced code that the runner executes — inside the sandbox, and nowhere else.

Worst broken turn, and the invariant to preserve when the catalog grows: a wasted model call,
up to 8 lookups of public data with model-chosen queries, and up to 3 sanitized lines in a
public channel. Any tool that breaks this (private data, writes, arbitrary fetch, code execution)
breaks the trust model with it.

The old draft listed why restricted-Lua-in-process is a lie (getfenv walks, `require`-ing
luaposix/cqueues, LuaJIT FFI, `io.popen`, `os.execute`, the 0666 control FIFO, `ivar2.config`
secrets). All of it still holds. It is the reason every layer below exists.

## Architecture

```
ivar2: weather in Rosendal? ──► laiko model call (persona + catalog + one `lua` tool)
                                      │
                                      ▼
                        simplehttp ── llama-swap /v1/chat/completions
                        (plain text ends the turn; a tool call acts)
                                      │  finish_reason=tool_calls → code out of arguments
                                      ▼
                        runner: fork ─► execv bwrap ─► luajit sandbox.lua script.lua token
                        │                                   │
                        │  stdin: RPC RESULT frames         │ sandbox child (~19 MB, 3 s CPU,
                        │  stdout: framed CALL / output ◄───┤ no net, no fs, no env)
                        ▼                                   │
                        broker coroutine ──► registry ──► handlers (simplehttp, timeouts)
                                      │
                        script output ◄┘ cleaner: no control bytes, no template tokens,
                                      │  size cap → one role:"tool" result per call
                                      ▼
                        same request path again ──► the model writes the answer
                                      │ sanitized (control codes stripped, formats closed;
                                      │  core splits long messages, !more holds the rest)
                                      ▼
                                  say/reply → channel
```

Every call in one step gets its answer before the model is asked again, so it never sees a tool
call with a missing result. `codemode.max_rounds` (default 3) bounds the loop. A turn also carries a
wall-clock deadline (`codemode.turn_timeout`, default 120 s): a slow round or a long backoff past it
stops the turn with the same exhaustion line as the round cap.
Shipped files:

| File | Role |
|---|---|
| `modules/laiko.lua` | The only user-facing module: chat voice, the one model request, the tool loop, session memory |
| `modules/codemode/runner.lua` | fork/execv of the bwrap child, framed read/write, reaper wiring, per-turn budgets |
| `modules/codemode/frame.lua` | RPC frame parser: the host-side state machine |
| `modules/codemode/registry.lua` | The curated tool catalog. Committed, reviewed, **never hot-reloaded** |
| `modules/codemode/prompt.lua` | System prompt, the lookup catalog, and the single tool schema |
| `modules/codemode/sanitize.lua` | Send-boundary filter, model-facing cleaner, error cleaner |
| `modules/codemode/config.lua` | Sandbox and tool policy from `ivar2.config.codemode` |
| `modules/lua/sandbox.lua` | The child: `tool()`, print capture, framing (same file serves `!lua` and codemode) |

codemode has no `init.lua`: it is a library, loaded by laiko. `modules/lua/sandbox.sh` is the
legacy shell wrapper for `!lua`; the runner builds the bwrap argv and sets rlimits with FFI
`setrlimit` in the fork child right before `execv`.

## Isolation layer (already shipped)

bwrap argv the runner builds (validated on mirk 2026-12-03):

```
bwrap --die-with-parent --unshare-all --unshare-user --clearenv \
      --proc /proc --dev /dev --tmpfs /tmp \
      --ro-bind /usr /usr --symlink /usr/lib /lib --symlink /usr/lib64 /lib64 \
      --ro-bind <sandbox.lua> /sandbox.lua --ro-bind <script file> /script.lua \
      --chdir /  /usr/bin/luajit /sandbox.lua /script.lua <token>
```

- `--die-with-parent`: if the bot ever dies, every sandbox dies with it.
- `--unshare-all`: user, PID, network, IPC, UTS, cgroup namespaces. No route to the bot, the
  webserver on :9002, or the internet. Regression test: a connect to the host loopback must fail.
- `--proc /proc` is mandatory with `--unshare-pid`; without it LuaJIT and libc break. Inside,
  `/proc` shows only the sandbox's own process tree (PID 1 is bwrap's own argv).
- Bind whitelist: the child's entire filesystem is `/usr`, the two Lua files, and fresh tmpfs.
  `config/*.lua`, `cache/`, the FIFO, `/etc/shadow`: not present, not readable. Regression
  probe on mirk confirms: `config/laiko.lua` and `/etc/shadow` open → nil.
- rlimits (FFI `setrlimit` in the fork child, inherited into bwrap): `RLIMIT_CORE=0`,
  `RLIMIT_CPU=3` (soft; 1 s hard grace → SIGKILL at 4), `RLIMIT_AS=25 MB`. `RLIMIT_NPROC` is
  left alone: the child is already a distinct user namespace; `ulimit -v` is what stops fork
  bombs (each thread/proc costs address space).
- Fail closed: no bwrap binary → codemode refuses to run and says so in the channel. There is
  no bare-ulimit fallback. That was `!lua`'s old default; it kept host files readable.

Known limit accepted for v1: memory limiting is RLIMIT_AS (address space), not a cgroup. It
over-charges mmap-heavy code and under-accounts swap. Swap/task-count limits need a
`systemd-run --scope -p MemoryMax=` wrapper; that needs `Delegate=yes` on the bot unit.
Defer; the 19 MB measured ceiling is fine for the catalog's workloads.

## RPC protocol

Transport: the child's stdin (host → child) and stdout (child → host), one JSON object per line.
sandbox.lua **owns stdout exclusively**. Model code never writes stdout directly: `print` is
replaced with a function that appends to an output buffer in the child. The only stdout writers
are sandbox.lua frames. The child's stderr stays inherited for developer debugging, never parsed.

Frames carry the per-run token so the host can authenticate every line. The token is 8 hex
chars, generated by the runner, passed as `arg[2]`.

Child → host (sandbox.lua writes; `<T>` = token):

```
#S <T>                                  run started (script compiled)
#C <id> <T> {"name":"quote","args":{…}}  tool call, id increments from 1
#O <T>                                  final output block follows, raw until:
#E <T> {…}                              end: {"ok":true,"truncated":false} or {"ok":false,"error":"…"}
```

Host → child (runner writes to stdin):

```
#R <id> <T> {"result":…}                tool result
#R <id> <T> {"error":"unknown tool"}    broker rejection (whitelist/schema/timeout/budget)
```

Rules:

- The broker state machine accepts `#C` only as the line following `#S` or a `#R` reply. It
  accepts `#O`/`#E` only when no call is outstanding. A line that matches no pattern, or a
  wrong-state frame, is a protocol violation: kill the child, canned error to the channel.
  Because only sandbox.lua writes stdout, a violation means sandbox.lua is confused or the
  token leaked — neither is survivable, so death is correct.
- Frame lines are read with `socket:setmaxline(8192)`; the host treats a longer line as a
  violation. Tool results written back are capped at 8 KiB by the broker before they are sent.
- Tool budget: 8 calls per turn. The 9th `#C` is answered `{"error":"tool budget exceeded"}` —
  an in-band reply, so script code can decide what to print, rather than a silent kill.
- Every `#C` is answered or the turn dies. Deadlines: 10 s per tool (answer `{"error":"tool
  timed out"}`), 30 s per turn (SIGTERM the child, SIGKILL 1 s later). The child's blocking
  stdin read can never outlive the turn.
- The host never blocks: all reads/writes are cqueues socket calls inside coroutines on
  `cqueues.running()`, with deadlines from `cqueues.monotime()`. Proven in the spike.
- EOF or read error on the child's stdout while a call is outstanding = child gone. The broker
  wakes, abandons in-flight handler replies (writes to the stdin socket after close error are
  ignored), reaps, and reports `{"ok":false,"error":"sandbox died"}`.

Inside sandbox.lua, `tool(name, args)`:

```lua
local call_id = call_id + 1
write_frame("#C " .. call_id .. " " .. encode({name=name, args=args}))
local line = read_stdin_line()      -- blocking; only sandbox.lua ever reads stdin
local resp = decode(line)           -- host guarantees valid JSON, or the child errors out
if resp.error then return {error = resp.error} end
return resp.result
```

The script's environment is the existing `!lua` sandbox env (LuaJIT 5.1 subset: base without
`load`/`loadstring`/`require`/`io`/`os` beyond clock/date/difftime/time, string/math/table/
coroutine libraries) plus `tool`. cjson is compiled into the sandbox side as an upvalue.
The env must contain no `debug`, no `string.dump` reachable value that matters (no loader
exists), no metatable escape (the string metatable is already locked, `__metatable = {}`).
Test: script `return debug` and `return io, os.execute` each → nil / nil.

## Runner (host side)

The runner owns three loop-level singletons, installed once when the module loads:

1. **Reaper.** `signal.block(SIGCHLD)` + one `signal.listen(SIGCHLD)` + a loop coroutine that
   wakes on it and drains `posix.sys.wait.wait(-1, WNOHANG)`, routing each reaped pid to its
   turn state. **No other code in the bot may ever `signal.listen(SIGCHLD)`** — the cqueues
   manual is explicit that one signalfd wins per signal on Linux. The rule lives as a comment
   at the module's top and in this file. (The bot's TERM/INT/HUP listener already follows this
   rule; SIGCHLD was never used before.)
2. **Global child semaphore.** At most 2 live sandbox children bot-wide. A third request queues
   depth 1, then "one at a time".
3. **Idle timer reuse.** Turn timeouts use `ivar2:Timer`, the existing wrapper around
   `cqueues.sleep` on the running controller — same pattern as every other module.

Per-turn lifecycle:

```
check gates → POST model (simplehttp, timeout 60 s, max bytes 32 KiB)
→ extract script (first ```…``` block or whole body; reject > 16 KiB or empty)
→ write script to a private temp file (umask 077 dir under cache/, not os.tmpname)
→ socket pair(s) + fork → child: dup2 pipes to fd 0/1, setrlimit, execv bwrap (or _exit 127)
→ parent closes child-end fds immediately
→ broker + watchdog coroutines on cqueues.running()
→ on #E or death: read output buffer, sanitize, send, delete temp file, close sockets,
  release semaphore, audit line
```

Crash-safety rules the runner follows:

- Fork children exec immediately. No Lua state, no cqueues internals, no locks survive past the
  `execv` boundary; the only code between fork and exec is `dup2`/`setrlimit`/`execv` FFI calls,
  each checked, with `_exit(127)` on failure.
- Every socket the runner creates is closed exactly once on every path (success, timeout,
  violation, model error, kill switch). A `pcall` wraps the whole broker coroutine; its error
  handler still closes, kills the child, releases the semaphore, and logs.
- A broker error must never propagate to the queue loop the way a plain error would: the turn
  coroutine is `cqueue:wrap`-ed (same idiom as `ivar2:Timer`), and the bot's existing
  `queue:step()` error logging (`ivar2.lua:957`) is the last line of defense, not the plan.
- Model API failure (non-200, bad JSON, timeout) ends the turn with a canned string. The reply
  body is never echoed to the channel.

## Model interface

One model request path, on the laiko route. Each step either ends the turn with plain text or
returns one or more calls to the single `lua` tool. A step that calls the tool runs every script
in it, appends one `role: "tool"` result per call (paired by `tool_call_id`), and asks again.
`codemode.max_rounds` bounds the loop; the turn's wall-clock deadline bounds the total time. On
exhaustion the bot ships the last script's proven output and says plainly why — the rounds ran out
or the time budget did.

Inside the sandbox, `tool()` remains the iterative interface: N dependent lookups cost N pipe
messages, not N model calls at 10–15 s each on llama-swap. The outer loop exists only for what a
script cannot do — decide a second lookup after reading the first result, or phrase the answer.

Native tool calling, one tool, for two reasons:

- The chat template owns the call grammar. A tool-call tuned model reaches for its template's own
  token syntax when it is asked to write code as prose, and a server given no `tools` array has
  nothing to parse, so raw template text reached a channel. Given a real `tools` array, the same
  models answer with `finish_reason: "tool_calls"` and clean JSON, and still answer ordinary chat
  in prose. Checked against both shipped models, 2026-12-03.
- One tool means one call shape. tuse ships exactly this: a single `lua` tool whose one argument
  is `code`, with every capability described as a Lua global inside the script. Every entry added
  to a `tools` array multiplies the shapes a template can get wrong.

Prompt design, following the tuse agent's codemode prompt (same trick, smaller world):

- State the identity first, mirroring laiko's persona ("a human chatter on IRC ... short,
  informal, one line"): codemode and laiko are one bot voice, so the prompt keeps that voice and
  adds the toolbelt. Answer in the language the request is written in.
- Present **one capability**, not a tool zoo: the one `lua` tool. Lookups are presented as Lua
  globals, in the tool description and in the prompt: call `tool(name, {args})` inside the code
  and it blocks until answered. The catalog is one line per tool, written for the model: what it
  returns, an example call, what it rejects.
- Show the shape of a script once, as indented `code`, never inside a fence. Nothing runs a fenced
  block any more, so a fenced example teaches the model to hand back dead text. The example sits
  after the catalog rules, so it is the most recent thing before the user's line.
- State the output contract: the script prints the fact that was asked for; the model then tells
  the user, in the language of the request. Long messages are split by core for `!more`; dangerous
  control codes are stripped.
- State the tool contract: `tool(name, args)` returns a table; on failure it returns `{error=…}` —
  check `.error` before using a field. Report a failed lookup plainly, in the error's own words.
  Inventing a number to cover a failed call is forbidden.
- State the budget: at most 8 tool calls per script; prefer short multi-step scripts; do not loop
  without a bound; 3 CPU-seconds.
- The unknown-tool reply the broker sends is steering, tuse-style:
  `{"error":"unknown tool 'weather2'; available: quote, weather, dict, transit"}`.

The final answer is the model's prose over the tool result, not the script's stdout. That is the
price of the change from the retired fence path, which shipped printed output verbatim. Facts
still come from the sandbox — arithmetic and lookups both happen there — but the model restates
them, so a wrong restatement stays possible. The prompt's "use the error's own words, never invent
a number" is now a softer defence than the print-only channel was.

System prompt is static (persona + catalog + rules + example). Only prior turns and the request
vary, so the prompt prefix stays cache-friendly for the llama.cpp backend. Message order: system
prompt, prior turns, request, then the tool chatter of the current turn. Tool calls and results
never enter rolling memory: an assistant `tool_calls` line without its matching result would poison
every later request, and the answer already carries the facts.

A failed script needs no repair loop of its own. The cleaned error comes back as the tool result,
and the model decides what to do next: fix the script, try another lookup, or tell the user
plainly. `sanitize.model_text` writes that result — control bytes out, template tokens out, length
capped — because showing a model its own wire format teaches it to leak that format.

Cost gate: reuse the `sk-lorelai` llama-swap priority key pattern from laiko/lai so interactive
LLM traffic queues together, and count model calls (not triggers) against the rate limiter, so
queued spam cannot burn quota.

## Shared conversation memory (laiko)

One memory, both bot faces. laiko keeps a rolling chat-completions session per
`nick:destination` (system prompt + last 7 messages, in memory only) and publishes a small API on
the bot instance:

```lua
ivar2.laiko.key(nick, destination)      -- > session key
ivar2.laiko.tail(skey, n)               -- > plain {role, content} copies, oldest first, no system
ivar2.laiko.append(skey, role, content) -- > record one line, trims to the same cap
```

Nothing inside the module calls that API any more: the act path reads and writes the store
directly. `tail` and `append` stay for the FIFO console, where an operator reads or fixes a live
conversation. When a script ran, the answer is recorded as `[tool] <text>`, so a later turn can
tell a lookup from memory; error notes never enter memory. `!new` (laiko) resets; a bot restart
clears everything; nothing is persisted.

The system prompt states the same facts, so "what do you remember / when does this reset?" gets
the true answer: the recent question-and-answer exchange in this channel or DM, nothing else.

laiko answers in channels only when addressed as `laiko:` or `laiko,` at the line start
(case-insensitive). DMs are answered only when the operator sets `laiko_dm = true` in config;
with it unset or false (the default) private messages are ignored entirely. Unaddressed
channel chatter is never read by either face.

The framed sandbox (codemode scripts) additionally drops `getfenv`/`setfenv` from the script
environment, closing the Lua 5.1 registry-reach escape class. Legacy `!lua` keeps them.

## Tool registry

`modules/codemode/registry.lua` is a code-review gate. Adding or changing a tool, its
description, or its validator is a committed change with review — never a config entry, never
hot-reload. The top-of-file comment says so. Each entry:

```lua
quote = {
  description = '... in Yahoo Finance symbol format: US tickers (NVDA, BRK.B), crypto '
    .. '(BTC-USD), indices with a caret (^GSPC, ^IXIC), Oslo Bors with .OL (NHY.OL, '
    .. 'OSEBX.OL). Call: tool("quote", {symbol="NVDA"}). Returns {symbol, price, '
    .. 'change_percent} as display strings, or {error="..."}.',
  params = { symbol = { type = 'string', pattern = '^%^?%a[%a%d%.%-]*$', max_len = 10 } },
  timeout_ms = 5000,
  handler = function(args, ctx, reply) -- returns a table, or nil + reply() when async
    ... validates symbol, GETs the source-constant yfapi URL (caret sent as %5E, measured:
    ... raw ^ is HTTP 400), replies with plain display strings or a canned error ...
  end,
}
```

The description is the curation surface: it is the only thing steering the model, and the review
rule is "the handler must do what the sentence says".

Rules for every entry (testable by reading the file):

1. **Read-only, public data.** `class='write'` does not exist in v1. No karma, no triggers, no
   watchdog actions, no message sending, no module access, no timers.
2. **Arg validation is independent of the schema.** Each handler validates in its first five
   lines: length caps, character-class allowlists, unexpected-character rejection. The JSON
   Schema is for the prompt and shape; the handler body is the lock.
3. **No tool accepts a URL or a filesystem path.** Base URLs are source constants. Model input
   reaches at most a query parameter after URL-encoding and a `^[%w %-%.]+$`-style check. Grep
   test: every `simplehttp` URL in `tools/` is a source constant plus an encoded fragment.
4. **Handlers receive `args` plus `{nick, channel, time}`.** Nothing else. No `ivar2.config`
   value may reach output. HTTP keys (omdb, openweathermap) stay module-internal.
5. **Canned errors.** Handler failures return per-class strings ("weather service unreachable").
   Upstream bodies and raw `error.message` never travel — `ai.moon`/`lai.moon` echo those today;
   codemode must not join them.
6. **Handlers run in the broker coroutine under `pcall` and their own timeout.** A handler error
   becomes `{"error":"tool failed"}` to the child and a logged event with the real reason.

v1 catalog (wrappers, not new logic): `quote` (stonks), `weather` (betayr; takes `place`
explicitly — never the persist default-place store), `dict` (ordbok/clue), `transit` (entur).

## Output path

One sanitizer, called at the send boundary, shared with any future tier:

1. Collapse CR/CRLF to `\n`; strip CTCP payloads (`\x01…`) and these bytes:
   NUL, SOH, BEL, reset (22), recolor (28), italic (29), underline (31).
   `\x02` bold and `\x03` color pass through — the same formatting every other module
   sends — with color parameters capped to 5 digit/comma chars, and the output is
   force-closed (`\x02`/`\x03` appended once at the end) so styles cannot leak into
   later bot messages.
2. Length is NOT the sanitizer's job: one `say()` goes through core's `irc.split`,
   which cuts at the protocol limit and parks the remainder in `ivar2.more` for
   `!more` — the same overflow every hand-written module (stonks multiquote) uses.
3. Empty result (after strip/trim) → silent or the error line; child death →
   "the sandbox stopped unexpectedly" (never stderr).
4. A reply that hands over code never ships. Template wire format (`<|...|>`) is discarded and the
   model asked once for a usable reply; a fenced script gets the same treatment where the tool was
   offered. `sanitize` also strips template tokens from everything it cleans, as the last net.

The child-side buffer for printed output is capped in sandbox.lua at 16 KiB (stop buffering,
set truncated flag) so a print-loop cannot exhaust the 19 MB. Test: `while true do print("x") end`
→ one 3-line sanitized reply, no OOM, normal `#E` with `truncated=true`.

## Configuration (as shipped)

One model route, one config source. The act path shares laiko's request, so the model comes from
laiko config, and the codemode section is sandbox and tool policy only.

- **Model and voice** (`laiko_*`): `laiko_api_url` / `laiko_api_key` / `laiko_model`, plus
  `laiko_dm = true` to answer DMs (off by default; channels answer when addressed either way).
  Fixed request settings: thinking enabled at `low` effort, server default temperature and max
  tokens, 60 s HTTP deadline. The chatter persona is tuned to these; no override.
- **Sandbox and tools** (`codemode`): `enabled` switches the whole act path and fails closed when
  absent. `max_rounds` (default 3, range 1-8) bounds the model → scripts → model cycles per turn.
  `turn_timeout` (default 120 s, range 1-900) bounds the whole turn's wall clock.
  `channels` is an optional allowlist; nil means every channel.

Sandbox limits, tool timeouts, the script size cap and the per-script tool budget are fixed in
`modules/codemode/runner.lua` and `modules/laiko.lua`, not in config: they belong to the trust
model, not to taste. Keys from the old two-request design (`endpoint`, `api_key`, `model`,
`reasoning`, `temperature`, `max_tokens`, `timeout`, `max_attempts`, `history_lines`) are read,
reported once at WARN level, then ignored — an old config still boots, and does not look like it
works.

## Rate limits and abuse (as shipped)

- Script steps: one per host per 15 s, checked when a turn starts acting. Later rounds of the same
  turn pass: the turn is already running and `codemode.max_rounds` bounds it. A gated user gets an
  honest cooldown line — going quiet on someone who named the bot is its own bug. No hourly
  quotas, no circuit breaker, no global concurrency cap (watch-list items).
- Chat has no gate.
- Channel allowlist via `codemode.channels`: in a channel off the list the tool is never offered,
  so the model cannot act there at all. Chat answers wherever addressed.
- One turn costs at most `max_rounds` model calls, `max_rounds` × 8 lookups of public data, and
  `max_rounds` sandbox children, and it cannot outlive `turn_timeout` seconds (default 120) however
  generous the round count is. That is the abuse ceiling for one attacker nick.
- Kill switch: `codemode = {enabled = false}` in config, then `reloadmodule laiko`. codemode is a
  library, not a module — `disablemodule codemode` has no target; disabling `laiko` removes the
  whole voice.

## Invariants: "never crash the bot"

Each is testable; each gets a test.

1. No model-derived string reaches `loadstring`, `dofile`, `require`, `setfenv`, or the FIFO,
   in the bot process. Greppable: none of these appear in `modules/codemode/` at all (the
   runner uses luaposix/FFI for spawn; JSON is `cjson`, not Lua eval).
2. Every child is reaped. One SIGCHLD listener, WNOHANG drain loop, pid→turn table. Test: 20
   turns → zero zombies in `ps`.
3. Every external wait has a deadline (model 60 s, tool 10 s, turn 30 s, RPC line 30 s,
   child exit 32 s). Test: fake hanging tool; turn ends at wall clock.
4. Every host-side buffer is bounded: script in ≤16 KiB, model reply ≤32 KiB, RPC line ≤8 KiB,
   tool result ≤8 KiB, printed output ≤16 KiB, reply ≤1200 bytes.
5. The fork child either `execv`s or `_exit`s; nothing else can run in it.
6. Every coroutine the module starts is wrapped so its errors are logged by the existing
   `queue:step()` error channel and never escape into another module's flow.
7. `reloadmodule laiko` mid-turn: the running turn coroutine finishes on its old
   instance (its child is still bounded by the turn wall); the next request runs the
   new code with fresh config. No half-swapped state is observable to users.

## Invariants: "never leak"

1. The child cannot read secrets: bind whitelist (tested on mirk), `--clearenv` (no config path
   in env), no network (no exfiltration channel). Regression probe runs in CI when bwrap exists.
2. The channel cannot receive secrets: tools return public-data text only; sanitizer caps and
   strips; canned error strings contain no upstream data, no paths, no keys.
3. Audit log (`/var/log/ivar2-codemode.jsonl`, mode 0600, outside `cache/images/`'s public
   webserver prefix): nick, channel, prompt SHA-256, full script, tool names+args, per-step
   durations, outcome. No model API key, no secrets by construction; NIXIRC makes channel text
   public anyway, so the log adds forensics, not exposure.
4. Prompt injection is assumed, not prevented: the catalog, budgets, sanitizer, and rate limits
   bound it. History window ≤10 messages, 15 min idle reset, so injected instructions expire.
5. Nothing the sandbox prints is ever re-fed anywhere except (a) the sanitizer→channel path and
5. Nothing the sandbox prints is ever re-fed anywhere except (a) the sanitizer→channel path and
   (b) the tool result that goes back to the model — length-capped, control bytes stripped, and
   template tokens removed by `sanitize.model_text`, so the model is never shown its own wire
   format.

## Failure modes

| Event | Detection | Action | User sees |
|---|---|---|---|
| Model timeout / bad JSON | simplehttp error, 60 s deadline | end turn | "the model did not answer" |
| Model route answers 429 or 5xx, or nothing at all | status check | up to 4 attempts with backoff; the server's own message goes to the log | "the model did not answer" |
| Model route answers any other 4xx | status check | one attempt, no backoff: the request is wrong, not the moment | "the model route refused the request (HTTP 400)" |
| Model writes code as text | wire-format or fence detector | discard, nudge once, then honest line | "the model wrote tool markup instead of an answer" |
| Script syntax error | `#E ok=false` from compile error in sandbox.lua | cleaned error back as the tool result; model decides | the model's own line |
| Script runtime error | `#E ok=false` with cleaned first line | same | the model's own line |
| Script prints nothing | empty output in `#E` | tool result says so; model retries or answers | the model's own line |
| Model keeps asking for scripts | rounds reach `codemode.max_rounds` | stop the loop | last proven output + "(ran out of script rounds)" |
| Turn outlives the budget | wall clock passes `codemode.turn_timeout` | stop the turn | last proven output + "(ran out of time)" |
| Compute loop | SIGXCPU 137 | reap; tool result says so | the model's own line |
| Memory bomb | `not enough memory` in buffered output | cleaner maps the message into the tool result | the model's own line |
| Tool budget exceeded | 9th `#C` → in-band error | script continues | the model's own line |
| Handler timeout/error | 10 s deadline / pcall | in-band `{"error":…}` | the model's own line |
| Upstream hangs | simplehttp timeout | canned error to child | depends on script |
| Child crashes mid-call | stdout EOF at broker | kill in-flight, reap, abort | "the sandbox stopped" |
| Child floods stdout | >8 KiB line / `setmaxline` | protocol kill | "the sandbox stopped" |
| Child never exits after `#E` | exit timer 2 s | SIGTERM→SIGKILL | normal reply already sent |
| Bot dies | `--die-with-parent` | kernel tears down children | — |

## `!lua` upgrade (same runner)

`modules/lua/init.lua` stops calling `os.execute` (which blocks the event loop up to 3 s per
call — a live bug worth fixing on its own) and uses `runner.spawn(script, {tools=false})`.
`tools=false` means no `tool()` in the env and stdin left closed. Markers: `!lua` keeps its
existing RUN:/`:END <token>` contract through the same framing layer — one runner, one protocol,
two envs. The `!lua` trigger itself is maintainer-ish today but reachable by anyone on channel;
gate it with the existing `verifyOwner` hostmask check from `modules/admin.lua` while wiring the
runner change. (Independent decision: owner-gate or delete the `lua>` prefix pattern.)

## Testing

Unit (busted, no bwrap needed):
- Framing: state machine fed random bytes, wrong-state frames, oversized lines → kill, never hang.
- Registry: every tool's validator — length, charset, unicode, empty, 10 KiB args.
- Sanitizer: CR/LF/CTCP/embedded `\x01ACTION`, 10 KiB lines, multibyte boundaries.
- Script gate: per-host 15 s cooldown, and the multi-round exemption inside one turn.
- Tool loop: mock model returning (script, script, answer) → exactly 3 model calls, 2 children,
  results in model order; round cap fires at `max_rounds` and ships the proven output.
- Empty and half replies: empty content errors honestly; a starved answer (`finish_reason: length`)
  ships what it has plus the truncation note; never silently nothing.
- Send boundary: wire-format text is discarded and nudged once; code-as-text with the tool offered
  the same; neither ever reaches the channel.
- Sessions: mask change starts a silent fresh conversation; `!new` resets without leaking the old
  session into eviction bookkeeping; over-cap sessions evict the oldest.

Integration (skipped when `bwrap` missing):
- Real child round-trip: echo tool in registry, script that calls it twice, asserts both results.
- Isolation probe: open `config/*` and `/etc/shadow` → nil; connect loopback → fail; `/proc/1`
  shows only sandbox procs.
- Chaos set: infinite print, infinite loop, `error("x")`, 9+ tool calls, protocol garbage (via a
  test-only sandbox variant), kill switch mid-turn, SIGTERM the child mid-call.
- Zombie check: `ps` diff after N turns == 0.
- Loop-free time: heartbeat coroutine ticks during a 2 s tool sleep.

On-host smoke (manual, after rollout): address the bot with "what is NVDA and the weather in
Rosendal" and watch one request do two lookups, then answer from both results.

## Deployment notes

Live on the test bot (`mirk`) with `codemode = {enabled = true, max_rounds = 3}` and the
`laiko_*` route pointing at `llama.taranis.dev` behind llama-swap. Two models are in play:
`inkling-2-mini-basalt` for chatter (it emits native tool calls correctly) and
`qwen3.8-flash-next-iq3_xxs-basalt` for the loop. Both are served from one box.

Deploy is rsync plus `echo "reloadmodule laiko" > ivartest`. codemode is a library, so the reload
target is always `laiko`. A running turn finishes on the old instance; the next request runs the
new code.

Watch-list before this goes to the main channel: p50/p95 turn latency with a thinking model in the
loop, and how often the model burns a round on a lookup that returns nothing.

## Future (explicitly not now)
- **Sticky sandbox** across model turns (tuse-style persistent globals, 60 s idle TTL): the
  follow-up script runs in the same child. Bigger audit story, model-written state lives across
  turns. Only worth it if one-shot scripts prove clumsy in the audit log.
- **cgroup limits** (`systemd-run --user --scope -p MemoryMax= -p MemorySwapMax=0 -p TasksMax=`)
  replacing RLIMIT_AS. Needs `Delegate=yes` on the bot unit or the user-slice placement decision.
- **JSON-plan tier** as a cheaper alternative to the loop for simple lookups: one structured
  answer, no second model call. Shares `registry.lua`; same broker-side rules.
- **More tools**: each must keep the invariant sentence from the threat model true, in review.
- **Owner-gated write tools** (e.g. `set_default_place`): blocked until there is an ACL
  precedent (ircservices.lart.no or `verifyOwner` allowlist) to attach to.

## Open questions

1. ~~`!code` vs `!ivar` naming~~ — resolved: no command trigger. The model's own tool call is the
   act trigger, so an unaddressed sentence never costs a model call and no command line exists to
   reach the sandbox.
2. Whether `!lua` stays public (fast, useful) or becomes owner-only now that its runner is
   shared with model-driven code. Both are defensible; recommend owner-only.
3. Whether audit logs keep full scripts (forensics) or only hashes (privacy). Full scripts
   recommended: everything in them is already public channel data or model output.
