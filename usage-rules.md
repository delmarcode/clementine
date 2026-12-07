# Clementine usage rules

Clementine runs an app's agents durably on the app's own Postgres and
Oban. The app keeps three pieces of glue, and Clementine owns the rest:
the `agent_runs` table, the worker, claims, heartbeats, the reaper, and
the drain at shutdown.

## The glue

- One child after Oban, whose `repo` is Oban's repo:
  `{Clementine, repo: MyApp.Repo, oban: Oban, queue: :agents, agents: [MyApp.Agents.Triage], host: MyApp.Agents.Host}`.
- One migration calling `Clementine.Migration.up(version: 6)`. Each
  version stamps the table, and the runtime refuses to start against a
  table behind the code's version, naming the migration to write
  (`Clementine.Migration.up(from: 5, version: 6)`). Stop every node on
  version 5 before migrating to 6: v5 code starts against a v6 table and
  then fails every trace insert on the dropped `alias` column.
- Agent modules, each listed in `agents:`:
  `use Clementine.Agent, key: "triage", model: "claude-sonnet-5-5", instructions: "...", tools: [...]`.
  Every run row stores the key, so never rename a key that has runs. An
  agent whose runs are turns on a thread says `turn: true` and writes
  `history/1`.

## Models

- Name a model by the vendor's id (`"claude-sonnet-5-5"`, `"gpt-6.1-sol"`),
  never an alias. Clementine ships its fact sheet (`Clementine.Models.get!/1`).
- Put the agent's choices on the agent, not in config: `use
  Clementine.Agent, key: "triage", model: "claude-sonnet-5-5", effort:
  :high, max_tokens: 16_000, cache: [ttl: :one_hour]`. Two agents that
  share a choice share a module attribute.
- Where a model runs is a platform: its endpoint and credential go under
  `config :clementine, :platforms` (`anthropic: [api_key: {:system,
  "ANTHROPIC_API_KEY"}]`, `bedrock: [region: "us-east-1", api_key: ...]`,
  `foundry: [resource: ..., api_key: ..., deployments: %{...}]`), never
  on a model. An agent off its vendor's own platform says so with one
  line, `platform: :bedrock`. A short-lived token (Bedrock's 12-hour
  API keys, Entra ID, Vertex OAuth) is an `{module, function, args}`
  called per request. `Clementine.Platform` has every key.
- Leave out what the model's default already says; `max_tokens`
  defaults to `min(16_000, the model's max_output)`, effort to the
  model's own.
- A model Clementine does not ship, or a fact the app knows better (its
  prices), goes under `config :clementine, :models`, keyed by id
  (`docs/MODELS.md`). Never infer a fact from an id.
- The sheets carry the vendors' list prices, tiers included (Haiku 5.5
  over 100,000 prompt tokens, the GPT-6 family over 272,000). Override
  `prices:` only where the app pays something else, and then whole:
  every rate, its own `over:` or none, and a `source` and `read` date.
  Never derive a cache read price from the input price.
- An `agent/1` that picks a model per run (an eval's `--model`) passes
  `model: run.metadata["model"] || __model__()`. `use`'s choices are for
  `use`'s model: the runtime fills them in when `agent/1` leaves the
  model to `use` or names the same one, and a different model runs on
  its own defaults and whatever `agent/1` sets. `use`'s `platform:`
  carries to a model of the same vendor; a model of another vendor goes
  to its vendor's default platform unless `agent/1` names one.
- A model the vendor shipped today goes under `config :clementine,
  :models` with `based_on:` a shipped sheet (`docs/MODELS.md`), rather
  than as a bare declaration that knows none of the base's facts.
- A boot error naming a model says what it takes instead; change the
  agent, not Clementine. A boot warning (a deprecated model, a date
  passed, sheets more than 120 days old) never fails boot: plan the move
  before the vendor's date.
- Before moving an agent to another model, and after upgrading
  Clementine, run `mix clementine.models`: each agent's model, the
  newest in its line, and what differs. `--check` compares the sheets
  with the vendors' Models APIs; `--json` is for CI
  ([docs/MODELS.md](docs/MODELS.md#adopting-a-new-model)).
- An agent whose model comes from data (a stored row) names it in
  `agent/1`. List the models such agents may pick under `config
  :clementine, :offer`, as ids or `{id, choices}`, or as a function that
  reads the app's own offer from config (`{MyApp.Models, :offer, []}`),
  so boot checks them and the report shows them.
- To run an agent module in process (an eval, a test), pass the module:
  `Clementine.run(MyApp.Agents.Triage, prompt, run: run)` completes its
  `agent/1` from `use` as the runtime does. A bare `Agent.new/1` with no
  model raises before anything runs.

`mix clementine.install` writes the glue, and `mix clementine.gen.agent
Triage` adds an agent with a tool and a test. Never copy a worker, a
lifecycle, or a reaper into the app.

Metrics are `Clementine.Telemetry.metrics/0`: pass it whole to the
app's reporter (a PromEx plugin's `Event.build/2`, or
`TelemetryMetricsPrometheus`), and never hand-copy Clementine's metric
definitions into the app. Its series are labeled by agent key, provider
(the model's vendor), platform (where it ran), and model, and keep the
bare `clementine_` names every app exports. Compare models across apps
and platforms by `provider` and `model`.

## Subject, actor, turn, lane

- A run's **subject** is what it is about: `subject: {"ticket", ticket.id}`,
  stored as text. Its **actor** is whose authority it acts with:
  `actor: {"user", user.id}`. The host resolves both at every claim
  (`resolve_subject/2`, `resolve_actor/2`); a refusal cancels the run as
  unstartable. A run with no actor is the system's.
- A **turn** is a run on a thread: its subject is the thread, it reads
  the thread as history, and the host appends what it said. The agent
  declares it (`turn: true`), and `start/3` copies it to the row. Any
  other run is a **task**.
- The **lane** is the key under which active runs (queued, running, or
  waiting) are exclusive, held by the `agent_runs_lane_index`. A turn's
  lane is its thread, whichever agent: one active turn per thread. A
  task's lane is its agent and subject: tasks of different agents on one
  subject, and a turn and a task, run side by side. A run with no subject
  has no lane and blocks nothing.
- Busy means refused: a start in a busy lane returns
  `{:error, :active_run_exists}`. Queueing is a loop's job, not the
  runtime's: a thread that must answer every message gets
  `Clementine.Thread`, below.

## The API: `Clementine.Runs`

```elixir
{:ok, run} = Clementine.Runs.start(MyApp.Agents.Triage, prompt, subject: {"ticket", ticket.id}, actor: {"user", user.id})
:ok = Clementine.Runs.resume(run.id, {:approved, %{by: user.id}})
{:ok, :finished} = Clementine.Runs.cancel(run.id)
%Clementine.Runs.AgentRun{status: "completed", result: %{"output" => output}} = Clementine.Runs.get(run.id)
```

- `start/3` takes the agent module, `subject:`, `actor:`, and
  `metadata: %{}`, stored as given. It returns `:unknown_agent` or
  `:blank_prompt` for bad input, `:subject_required` for a turn without
  a subject id, and `:active_run_exists` for a busy lane. Inside the
  caller's transaction the run and its job commit with it.
- `resume/2` takes `{:approved, meta}` or `{:denied, meta}` for a waiting
  run; a denial's `meta[:message]` reaches the model. It returns
  `{:error, :not_found | :not_waiting}`, `{:error, :delegating}` for a run
  waiting on the agents it asked (it resumes when they end), or the
  host's refusal. The claim that follows resolves the subject and actor
  again.
- `cancel/1` returns `{:ok, :finished}` for a queued or waiting run and
  `{:ok, :flagged}` for a running one. The flag reaches the run's process
  on whichever node runs it, which aborts the model call in flight and
  ends the run `cancelled`, unless it was already ending. A run that has
  ended returns `{:error, :already_terminal}`. Check who may cancel before
  calling it.
- `purge/1` erases a subject's runs: `purge({"conversation", id})`
  deletes every run whose subject that is and every descendant of a loop
  among them (a child's subject may differ from its loop's), with their
  inbox rows and traces, and returns `{:ok, count}`. While any of them is queued,
  running or waiting, loops included, it returns `{:error, :active}` and
  deletes nothing: cancel the thread's loop first and purge once it has
  ended, from `run_committed/2`. It works inside the caller's
  transaction, so delete the subject's own row in the same unit; the
  refusal is a return, not a rollback. Only Clementine writes
  `agent_runs`, and this is how an app erases what a deleted thread's
  prompts and replies left in `input` and `result`.
- Call `resume/2` and `cancel/1` outside a transaction: inside one they
  raise.
- `get/1` returns the run or `nil`. Read `agent_runs` freely; only
  Clementine writes it.
- `trace/1` returns the run's trace, oldest first: a
  `Clementine.Trace.Entry` for each execution (`:execution`: the
  provider, platform, and model, the tools offered, the agent's
  fingerprint, the system prompt), each model call (`:model_call`: the
  provider, platform, and model, usage, the cache TTL it was priced at,
  its cost, timing, what it said), each tool
  call (`:tool_call`: name, arguments, result, timing, the approval it
  waited on, and the tool policy's verdict), each answer of the tool
  policy (`:policy`), each skill loaded (`:skill_load`: its name, the
  tools it brought, and a hash of the body it read), and each child a
  `delegate` call started (`:delegate`: its agent, its run id, how it
  ended). It commits with the run's end, so `run_finished/2` can
  read it. Read tool names in order from it rather than storing your
  own: `for %{kind: :tool_call, payload: %{"name" => name}} <- trace,
  do: name`. Like `get/1` it checks nothing: check the subject or actor
  before showing it.
- `cost(run_id)` is what a run's model calls cost, a `Clementine.Cost`
  (integer `micros` of the models' currency), frozen on each call at
  the prices of the moment; `children: true` adds every run below it
  (delegates, a loop's turns), and `subject_cost(subject)` totals a
  subject. Prices are the model's sheet's, or your override's
  (`docs/MODELS.md#prices`); a model without them costs `nil`, never
  zero. A tiered model prices each call by its own prompt, so never
  price a run's summed `usage` as one call: sum the calls' costs. A cost
  goes with its trace on `purge/1`: copy `cost(run.id)` into your own
  table from `run_finished/2` if spend must outlive it.
- The queries: `active?(agent, subject)` is a task's lane (does the agent
  have an active run on the subject); `active(subject)` is the thread's
  active turn, of whichever agent, or `nil`; `latest(subject, opts)` is
  the newest run on it, active or ended; `list(opts)` takes `subject:`,
  `agent:`, `turn:`, `actor:`, `kind:` (`:rollout` by default), and
  `limit:`, newest first. `AgentRun.active?/1` and `terminal?/1` read a
  run's status.

```elixir
Clementine.Runs.active?(MyApp.Agents.Triage, {"conversation", id})   # a screen in flight?
Clementine.Runs.active({"conversation", id})                         # the turn in flight, or nil
Clementine.Runs.list(subject: {"conversation", id}, turn: true)      # the thread's turns
Clementine.Runs.list(actor: {"user", id})                            # an account's runs
```

## A turn: `turn: true` and `history/1`

An agent that converses is a turn agent: `turn: true`, and `history/1`
on its module, the messages before the run's prompt, oldest first. The
runtime sends them to the model, then the prompt.

```elixir
defmodule MyApp.Agents.Chat do
  use Clementine.Agent, key: "chat", turn: true, model: "claude-sonnet-5-5", instructions: "Be brief."

  # The thread before this turn's message, stored when it arrived.
  @impl true
  def history(run), do: MyApp.Chat.messages(run.subject_id, before: run.metadata["message_id"])
end
```

- A turn agent with no `history/1` fails the build. A task agent may
  define one too; it defaults to `[]`.
- Return `Clementine.LLM.Message` structs: `UserMessage`,
  `AssistantMessage`, `ToolResultMessage`, and `SystemMessage`. Anything
  else cancels the run as unstartable. Leave out the run's own prompt;
  where the cutoff falls is the app's rule.
- Replay the thread in the order the model saw it: each turn's prompt,
  then every message the turn returned. Never sort by when rows were
  written: a message that arrived during a turn goes after its reply.
- Trim with `Clementine.History.window(messages, max: n)`, never "the
  last n messages": a window that moves every turn voids the thinking
  of Claude Fable 5.1, Mythos 5.1, Opus 5.5, Sonnet 5.5, and Haiku 5.5
  and misses the prompt cache on every turn. Clementine drops thinking
  whose conversation changed, so an edit is never refused; it costs
  reasoning, and emits `[:clementine, :llm, :thinking_dropped]` (guide:
  "Models that bind their thinking").
- The conversation is the app's data, in its own table. Store the
  user's message when it arrives, and name it in the turn's metadata
  (`"message_id"`): `history/1` reads what came before it. In
  `run_finished/2`, store every run's `result.messages`, whatever ended
  it, in the order the runs ended, after the message it answers: a
  completed turn's, and the steps a failed, cancelled, or interrupted
  one settled (its tool calls, a sent email), which the next turn must
  see. A thread's retry is a second run of the same turn, which
  continues from the first one's steps and returns only its own, so the
  thread holds each step once: `[message, first run's messages, retry's
  messages]`. `history/1` returns the same messages on every attempt:
  the thread before the message, never the message or an earlier
  attempt's steps. Key a turn's messages by its message, not `run.id` (the
  retry is a new run with the same metadata), with idempotency keys per
  run, so a retry's messages stay with their turn when another message
  arrived meanwhile. Never append `[input_message | messages]`: the
  retry would store the prompt twice, and a cancel or an interrupt
  carries no `input_message`. Store them as `jsonb` through
  `Clementine.LLM.Message.to_map/1`, and read them back with
  `from_map/1`.
- One turn is one run with subject `{"conversation", id}`, so a second
  turn while one is in flight, of this agent or another, returns
  `{:error, :active_run_exists}`.
- `history/1` runs when a run starts, with `run.subject` and `run.actor`
  resolved. A run that resumes after an approval continues from its
  checkpoint and does not call it.
- A turn agent whose `run_finished/2` stores the conversation says
  `trace: :facts`: its trace keeps tool names, arguments, timing, and
  usage, and none of the text the app already holds. A task agent keeps
  the default, `trace: :content`, because its trace is the only record of
  what it read and said.

## Skills: `skills:`

A procedure the agent needs only for some tasks, with the tools it
needs, is a skill, not more system prompt and not more `tools:`:

```elixir
defmodule MyApp.Skills.Refunds do
  use Clementine.Skill,
    name: "refunds",
    description: "Review or issue a refund. Use when the customer asks for money back.",
    tools: [MyApp.Tools.LookupOrder, MyApp.Tools.IssueRefund]

  @impl true
  def body(_context), do: MyApp.Skills.read!("refunds.md")
end
```

`use Clementine.Agent, ..., skills: [MyApp.Skills.Refunds]`, or in
`agent/1`, `skills: Enum.map(rows, &Clementine.Skill.new(name: &1.name,
description: &1.description, body: &1.body, tools: ...))`.

- The model sees a `use_skill` tool listing each skill's name and
  description. A load returns the body and offers the skill's tools from
  the next model call on; the system prompt never changes. Write the
  description so the model knows when to load the skill from it alone.
- `body/1` runs at load, in a task bounded like a tool call (a cancel
  stops it), with the tools' context (`subject`, `actor`, `metadata`,
  ...). Keep it quick; a raise, an exit, a throw, or no answer in time
  is an error the model reads, and the skill stays unloaded.
- `agent/1` decides which skills a run may load, with its subject and
  actor resolved: tenancy and authority go there, never in the body.
- A skill's tools are ordinary tools: `approval:` parks the run (or asks
  `authorize_tool/3`, for `{:policy, term}`), and the resume offers the
  loaded skills' tools again. Keep offering a skill
  while runs that loaded it may be parked: a resume whose agent dropped
  it fails as `:incompatible_checkpoint`.
- Every tool the agent may offer, its own (`tools:` and `deferred:`) and
  each skill's, has a name of its own, and none is named `use_skill`. A
  skill's tools load in full when it loads, so none is also `deferred:`.
  The build fails otherwise,
  and a run whose `agent/1` sets `skills` past `Agent.new/1` fails as
  `:invalid_skills` before anything runs. Two skills may share a tool
  module.

## Asking other agents: `delegates:`

A run that needs another agent's answer before it can go on asks it
with `delegate`, not a tool that calls `Runs.start/3`, and not a loop of
its own:

```elixir
use Clementine.Agent,
  key: "planner",
  model: "claude-sonnet-5-5",
  instructions: "Plan the launch. Ask the researcher for facts you lack.",
  delegates: [MyApp.Agents.Researcher, MyApp.Agents.Writer]
```

- The model sees a `delegate` tool taking `agent` (an enum of the
  delegates' keys, each listed with its `description:`) and `prompt`.
  Give every delegate `use Clementine.Agent, ..., description: "..."`,
  a sentence on when to ask it. Each call starts a run of that agent, a
  child with the parent's subject and actor, `parent_id` the parent's,
  tag `{:delegate, tool_use_id}`, and metadata
  `%{"delegated_by" => parent_key}`. The child sees only the prompt.
- The parent parks `waiting` and resumes on a new job when the last
  child ends; each call's result is its child's output (text as is,
  anything else JSON-encoded) or, for a child that failed, was cancelled,
  or was interrupted, an error the model reads. The children of one
  batch start in the transaction that parks the parent, after the
  batch's other calls and any approval they need.
- A delegate runs tasks: a turn agent is refused at the call. A child
  needs its lane on the subject, so a delegate with an active task there
  (or a second call to one agent in a batch) is refused when the parent
  parks. An agent already above the parent in its chain of asks (the
  parent included) is refused too, subject or not: no cycles.
- List the delegates in the child spec's `agents:` too. `agent/1` may
  offer different ones by subject or actor; no tool is named `delegate`.
  Only `Clementine.Runs` offers `delegate`: `Clementine.run/3`,
  `stream/3`, and `AgentServer` leave the agent's delegates out.
- `cancel/1` of a waiting parent returns `{:ok, :flagged}`: it cancels
  the live children, and the parent ends `cancelled` after the last of
  them, so purging the subject from the parent's `run_committed/2` (or
  the thread loop's) finds nothing active. Cancelling one child settles
  its call as cancelled. A child the reaper interrupts resumes the
  parent, and the reaper resumes a parent whose children all ended
  without its hearing. `resume/2` refuses a waiting parent with
  `{:error, :delegating}`.
- Deploy Clementine's delegation support one deploy before any agent
  offers `delegates:`: older nodes drop a child's end for a rollout
  parent and cannot read its checkpoint.
- Fan-out a product controls (start N, decide on each answer, keep
  answering the user meanwhile) is a loop's job, not `delegate`:
  `delegate` blocks the run that asks until every child ends.

## A thread: `Clementine.Thread` and `Runs.send/3`

A thread that must answer every message, in order, gets a loop: a
standing run that holds the thread's lane and starts one turn at a time.
`Clementine.Thread` is the controller; list it in `agents:` beside the
turn agent, start one loop per thread in the transaction that creates
the thread, and send each message to it in the transaction that stores
the message.

```elixir
{:ok, loop} =
  Clementine.Runs.start_loop(Clementine.Thread, %{"agent" => "chat"},
    subject: {"conversation", conversation.id},
    actor: {"user", user.id}
  )

{:ok, :appended} =
  Clementine.Runs.send(
    loop.id,
    %{"prompt" => content, "id" => message.id, "metadata" => %{"message_id" => message.id}},
    dedup_key: message.id
  )
```

- `start_loop/3` is insert-or-get on the lane: a second start of the
  same controller on the same subject returns
  `{:ok, :already_exists, loop}`. The thread's loop is
  `Runs.active(subject, kind: :loop)`; store nothing on the thread.
- The args are the thread's policy: `"agent"`, the turn agent's key;
  `"busy"`, `"queue"` (the default) or `"interrupt"`, what a message does
  while a turn runs; `"on_failure"`, `"retry"` (the default) after
  `"retry_after_ms"` (a minute) or `"surface"`; `"retry_interrupted"`
  (`true`), one immediate retry of a turn whose node died before it had
  effects. A retry continues the turn: under the same tag, it reads the
  message and then the steps the failed run kept, and the model goes on
  from the last tool result, so nothing that ran runs again. It retries
  a failed turn on a retryable error (an overloaded provider, an outage,
  a stalled stream), with or without effects, never a refusal, a cut,
  or `:empty`; an interrupted one only with `effects?: false` (the
  reaper keeps no steps); never a cancel. At most once per turn. A
  thread stores its policy at its start: a new default reaches only
  threads started after the deploy.
  Bad args end the loop `failed` in its first step.
- `send/3` appends the message, wakes the loop, and enqueues its step in
  one transaction. Inside the caller's transaction they commit with it
  and the job steps the loop at the commit; outside one the step runs at
  once, in a task on this node, and `send/3` returns before the turn
  exists. The reply carries no run id: the turn is
  `Runs.child(loop.id, {:turn, message.id})` once it starts, and the host
  hears it as `run_transition(run, :claimed)` and then its events.
- `Clementine.Thread.waiting(loop.id)` is the ids of the messages the
  thread holds but has not started a turn for, in the order it will
  answer them: the queue behind the current turn, then what no step has
  drained from the inbox (a message sent without an id under the counter
  id the thread will give it). The current turn's message is not in it,
  nor a failed turn waiting out its retry, which is that turn retried
  under its own id; a thread that is ending or has ended holds nothing.
  `Runs.pending/2` is the raw inbox and empties as steps drain it, so it
  is not what a thread holds.
- `dedup_key:` makes a redelivery `{:ok, :duplicate}`. `if_idle: true`
  refuses with `{:error, :busy}` unless no turn is live, nothing waits in
  the inbox, and no cancel is pending, for a prompt that should only
  start a turn on a quiet thread; the check runs under the loop's row
  lock, so the controller never sees a refused message. A loop that has
  ended answers `{:ok, :dead_lettered}`.
- A message is `"prompt"` plus, optionally, `"id"` (the turn's tag id, a
  nonblank string or an integer), `"metadata"` (a plain-JSON map stored
  on the turn's row, which its tools see as `context.metadata`), and
  `"actor"` (`[type, id]`, both nonblank, this
  one turn's authority). The thread checks a message the way the turn's
  row would, at the message, so one the row would refuse is dead-lettered
  on its own and never waits in the queue behind a running turn. The
  thread holds no transcript: the turn agent's `history/1` reads the
  thread, and `run_finished/2` stores what the turn said with the turn's
  id.
- `Runs.cancel/1` on the turn (`Runs.active(subject)`) stops it and the
  thread answers the next message; on the loop, it ends the thread,
  cancels the turn in flight, and keeps queued messages as dead letters.
  A turn waiting out its retry delay has no run: send the thread
  `%{"stop" => message_id}` (`send/3`), which drops the retry, or
  cancels the turn if it runs (and it is not retried). A stop button can
  always send that.
  Both outside a transaction. Deleting the thread is `Runs.cancel(loop.id)`,
  then `Runs.purge(subject)` once the loop has ended.
- A turn's end is one rule, whichever way it comes. A turn cancelled in
  the step that spawned it (interrupt mode's double-send, or a halt
  behind a spawn) never exists: no row, no `run_finished/2`, no
  `stream_end`. The controller hears its `Cancelled` end inline, and a
  client in interrupt mode renders the superseded message's turn as
  never having started. A cancel of a turn with a row is one flag, and
  its `Cancelled` completion arrives on a later step; a completion
  retires the tag and any flag on it. A halt cancels turns with rows and
  ends the loop at once when there are none.
- A policy the thread lacks is a controller of your own:
  `use Clementine.Loop, key: "..."`, listed in `agents:` and started and
  fed the same way; the Durable Loops guide wires one.

## The host module: which callback

One optional module, `@behaviour Clementine.Host`, named in `host:`. Every
callback is optional.

| Callback | When | Transaction |
| --- | --- | --- |
| `run_event/2` | each event while a run executes | none, in a process of its own |
| `run_transition/2` | each change short of the end | after it commits |
| `run_finished/2` | the end | inside it |
| `run_committed/2` | the end | after it commits |

The host hears a run in order: `:claimed`, its events, then the change
that stops the execution (`:suspended`, `:requeued`, or the end). Every
event arrives before the change that follows it, and
`:approval_requested` right after `:suspended`.

When a run ends, ask whether losing the work matters. Both hooks see
every end, as `Clementine.Result.Completed`, `Failed`, `Cancelled`, or
`Interrupted`, after a completed run's output is stored in `run.result`.
A `Cancelled` carries the stored reason: `%{"code" => "cancelled"}` from
`cancel/1`, and `%{"code" => "unstartable", "detail" => why}` for a run
the runtime could not build at a claim.

**It matters: `run_finished/2`.** It runs inside the transaction that ends
the run, so its writes commit with the run's end or not at all. Use it
for database writes, and for the Oban job that sends mail, calls a
webhook, or does anything else that leaves the database.

```elixir
@impl true
def run_finished(run, %Clementine.Result.Completed{output: output}) do
  MyApp.Tickets.record_triage!(run.subject_id, output)
  Oban.insert!(MyApp.Workers.TriageMail.new(%{"ticket_id" => run.subject_id}))
end

def run_finished(_run, _result), do: :ok
```

**It may be lost: `run_committed/2`.** It runs once, after the commit,
and never for an end that rolled back. Use it for PubSub broadcasts,
LiveView refreshes, and telemetry. A node that dies between the commit
and the call loses it. A `Clementine.RunView` closes on the run it hands
over (`RunView.close(view, run)`); nothing else is needed.

```elixir
@impl true
def run_committed(run, _result) do
  Phoenix.PubSub.broadcast(MyApp.PubSub, "ticket:#{run.subject_id}", {:run_ended, run.id})
end
```

**Streaming: `run_event/2`.** Each `Clementine.Event` (`:text_delta`,
`:tool_use_start`, `:tool_result`, `:approval_requested`, and the rest of
`Clementine.Event.types/0`) arrives in order, in a process of its own,
never inside a transaction. Broadcast it and return.

```elixir
@impl true
def run_event(run, %Clementine.Event{type: :text_delta, payload: %{content: text}}) do
  Phoenix.PubSub.broadcast(MyApp.PubSub, "conversation:#{run.subject_id}", {:text, run.id, text})
end

def run_event(_run, _event), do: :ok
```

The run waits for the callback once it is 64 events behind, and a
callback still stuck five seconds later hears no more of that
execution. Events are advisory: what a UI shows from them must also
follow from the stored conversation and the run's end.

**Status: `run_transition/2`.** Every change short of the end, after it
commits: `:claimed`, `:suspended`, `:resumed`, `:requeued`, or
`:cancel_requested`, with the run as the change committed it
(`run.status`, `run.lease_epoch`, `run.cancel`, and the rest): never read
the row again for them. It is best-effort, like `run_committed/2`, and
the end never reaches it: broadcast the end from `run_committed/2`.

```elixir
@impl true
def run_transition(run, transition) do
  Phoenix.PubSub.broadcast(MyApp.PubSub, "conversation:#{run.subject_id}", {:status, run.id, transition})
end
```

`authorize_resume/2` decides who may approve or deny a waiting run.
Without it, every resume is allowed.

```elixir
@impl true
def authorize_resume(run, {_verdict, %{by: user_id}}) do
  if MyApp.Tickets.may_approve?(user_id, run.subject_id), do: :ok, else: {:error, :forbidden}
end
```

`authorize_tool/3` is the tool policy: it decides each call to a tool
declared `approval: {:policy, term}`, before the call's batch runs
anything. It gets the run with `run.subject` and `run.actor` resolved,
the call as a `Clementine.ApprovalRequest` (`tool_name`, and the `args`
that would run), and the tool's `term`, and answers `:allow` (run it),
`:require_approval` (park the run for `resume/2`, as `:required`
does), or `{:deny, reason}` (the call runs nothing and the model reads
`reason`, a string).

```elixir
@impl true
def authorize_tool(run, %Clementine.ApprovalRequest{args: args}, :refund) do
  cond do
    not MyApp.Accounts.may_refund?(run.actor) -> {:deny, "You may not issue refunds."}
    args["amount_cents"] > 50_00 -> :require_approval
    true -> :allow
  end
end

def authorize_tool(_run, _request, _term), do: {:deny, "No policy covers this tool."}
```

- It fails closed: a raise, an exit, a throw, no answer in time, or any
  other answer denies the call and logs why, with the exception's type
  and frames or the answer's shape, never the run's data. End with a
  catch-all clause. Without the callback, a `{:policy, term}` tool gates
  every call like `:required`.
- An approval does not outrank it: an approved call is asked once more
  when the run resumes, and a deny wins. A call the approver denied is
  not asked again.
- It covers every tool the run offers, deferred ones and a loaded
  skill's included. `use_skill` and `delegate` carry no approval: offer
  skills and delegates by actor in `agent/1`. A delegated child is asked
  about with its own run, which carries the parent's subject and actor.
- It runs in a task, bounded like a tool call, one call at a time
  before the batch's tools: keep it fast and read-only. A call still
  waiting when its batch parks is asked again on each resume, so N calls
  that each need approval ask N(N+3)/2 times in all.
- The trace keeps each answer as a `:policy` entry when it is given, and
  the call's `:tool_call` entry records the verdict it settled under, in
  `"policy"`, beside `"approval"`.

`resolve_subject/2` turns the stored `{type, id}` into what the agent works
on, at every claim. Agents read it as `run.subject` and tools as
`context.subject`; `{:error, reason}` cancels the run, and so does a
subject type it has no clause for, so end with a catch-all.

```elixir
@impl true
def resolve_subject("ticket", id) do
  case MyApp.Tickets.get(id) do
    nil -> {:error, :ticket_not_found}
    ticket -> {:ok, ticket}
  end
end

def resolve_subject(_type, _id), do: {:ok, nil}
```

`resolve_actor/2` is the same contract for the stored actor: whose
authority the run acts with, as `run.actor` and `context.actor`. Refuse
it for an account that may no longer act (suspended, gone), and the run
is cancelled instead of started, or instead of resumed. A check that the
thread belongs to the actor is a comparison of `run.subject` and
`run.actor` in `agent/1` or a tool.

```elixir
@impl true
def resolve_actor("user", id) do
  case MyApp.Accounts.get_user(id) do
    %{suspended_at: nil} = user -> {:ok, user}
    nil -> {:error, :user_not_found}
    _suspended -> {:error, :user_suspended}
  end
end

def resolve_actor(_type, _id), do: {:ok, nil}
```

Tools see `context.run_id`, `context.agent_key`, `context.turn`,
`context.subject`, and `context.actor` (with `subject_type`,
`subject_id`, `actor_type`, and `actor_id` as stored), and
`context.metadata`, the run's metadata as `start/3` stored it or, on a
loop's child, as the `{:run, ...}` action set it. An agent adds to that
through `agent/1`'s `tool_context:` (a `working_dir` and `capabilities`
for the built-in file and shell tools, a sandbox handle for its own)
under the runtime's keys, which always win. A built-in file or shell
tool in a durable run resolves paths only under a `working_dir` (or
`workspace_root`) set that way: there is no fallback to the app's own
directory, unlike the in-process path, and without one the tool returns
an error.

## Many tools: `deferred:`

An agent with more tools than a model chooses among well (tens, or
several MCP servers' worth) lists the ones it rarely needs as
`deferred:`, beside `tools:`:

```elixir
use Clementine.Agent, key: "support", model: "claude-sonnet-5-5", instructions: "...",
  tools: [MyApp.Tools.LookupOrder], deferred: [MyApp.Tools.IssueRefund, MyApp.Tools.CancelOrder]
```

- On an Anthropic model, deferred tools go to the API's tool search: the
  model sees `tools:` up front and loads the deferred tools it needs by
  searching their names, descriptions, and argument names, so write
  those to be found. Any other provider gets them as ordinary tools.
- Once found, a deferred tool is an ordinary tool: `approval:` (with
  `authorize_tool/3` for `{:policy, term}`), `retry:`, and the tool
  context apply, and a gated one parks the run.
- A tool is in `tools:` or `deferred:`, never both; the build fails.
- The search is part of the turn: `result.messages` carries it as
  `Content.ServerToolUse` and `Content.ServerToolResult`, which
  `to_map/1` and `from_map/1` round-trip. Store and replay them with the
  rest; the API reads them to keep the tools the search loaded.
- Removing a deferred tool, by a deploy or by an `agent/1` that offers
  some actors less, costs edited history. On replay, earlier searches
  lose their references to it (all of them, on a request with no search
  tool), so the thread keeps working, but the edit restarts the prompt
  cache and may void earlier thinking on models that verify it.

## Structured output: `output_schema:`

An agent whose answer code reads gives the answer's JSON schema:

```elixir
use Clementine.Agent, key: "grader", model: "claude-sonnet-5-5", instructions: "...",
  output_schema: %{"type" => "object", "properties" => %{"verdict" => %{"type" => "string"}},
                   "required" => ["verdict"], "additionalProperties" => false}
```

- A completed run's `output` is the decoded answer, a map with string
  keys: what `run_finished/2` receives, what `run.result["output"]`
  stores, and what a loop's `{:completed, tag, result}` carries. Match
  on it; never parse text. Without `output_schema:`, `output` is text.
- The run uses its tools freely; only the final answer is constrained,
  through the provider's own structured output. The answer is the text
  the final turn writes last: prose before a tool search in that turn
  is not part of it.
- The root is an object; the build fails otherwise. Put
  `"additionalProperties": false` on every object, and for OpenAI list
  every property in `required` (type an optional one
  `["string", "null"]`). The provider refuses a schema outside its
  subset, and the run fails with its error.
- On a Chat Completions server that enforces `response_format` with a
  grammar over the whole completion (vLLM, SGLang, Ollama, llama.cpp),
  the model cannot call tools. Leave `structured_outputs` off that
  model's declaration (the default) and describe the answer in the
  agent's instructions; see `docs/MODELS.md`.
- An answer that does not decode or match fails the run:
  `Result.Failed` with a `Clementine.Error` of code `:invalid_output`,
  whose `raw["output"]` is the text the model wrote. There is no retry
  inside the run; retry from a loop or your own code.

## Refusals, cut-off answers, and empty ones

- A run whose final turn the provider refused fails with
  `Clementine.Error` code `:refused`; one whose final answer was cut off
  (`max_tokens`, the context window) fails `:truncated`, and so does a
  cut inside a tool call's input, whose turn runs none of its calls. A
  run that wrote no text and called no tools fails `:empty`. None is
  retryable. A completed run's `stop_reason` is `"end_turn"`,
  `"stop_sequence"`, or `"empty"` (`run.result["stop_reason"]`).
- Never read a failed run as "nothing found" or "nothing to do". An
  extractor or a screener records the work as incomplete, with the
  code. Have an extractor say in words or a tool when there is nothing
  to record: an empty run is `:empty`, not "none".
- On `:refused`, retry on another model first: that usually answers
  it (Anthropic's advice). `error.raw["stop_details"]["category"]`
  names the policy area; `"reasoning_extraction"` needs a prompt change
  (stop asking for the model's reasoning in its answer), not a retry.
  Then a person.
- In a chat, show `:refused` as the assistant declining, not a crash,
  and take down the text it streamed before it. Keep the user's message
  in the thread: two user messages in a row are valid.
- On `:truncated`, raise the model's `max_tokens` or ask for less.
  Nothing completes a cut-off answer.
- A final turn that wrote no text after tool calls completes with
  `stop_reason: "empty"` and `output: ""`, its turn an assistant message
  of no content at the end of `messages`. Store it like any turn: it
  closes the exchange, so the next turn does not repeat its calls. A
  chat shows that the assistant did not reply, never silence.
- A failed run keeps the steps it completed: `Result.Failed`'s
  `messages` are its finished tool calls and their results, closed by
  an assistant message of no content, without the turn that failed
  (`[]` when no step finished). Store them like a completed turn's, or
  the next turn repeats what the tools did, and store a retry's after
  them: it continued from them and returns only its own steps.
- A cancelled or interrupted run keeps its settled steps the same way
  (`messages`); store them too. A cancel or a wait ceiling that ends a
  queued or parked run keeps what its checkpoint shows settled (a send
  before an approval park; the parked call reads "Not run"). Only the
  reaper's interrupt of a dead node's run has none.
- A drain does not end a run that can go on: a tool call that may act
  runs out within Oban's `shutdown_grace_period` (less a few seconds
  for the end's write), and the run is requeued with a checkpoint of
  what it settled and continues on the next node. Only a call that
  outlives that grace is killed, and its run ends `interrupted`. A
  grace of three seconds or less leaves none.
- A retry of an attempt that had effects but whose row holds no kept
  steps (an older version ended it, or the reaper) fails
  `:continuation_unavailable` without running. Deploy the version that
  brings continuations with the agents queue drained: an older node
  ignores `"continue"`.
- A thread retries a turn that failed on a retryable error by
  continuing it from its kept steps, so an email sent before the
  provider failed goes once and the customer is still answered. It
  never retries a refused, cut-off, or empty turn, a cancel, or a turn
  the reaper ended after it had effects.

## Prompt caching

- Caching is on, with no code: every client sends what its provider
  needs. Never add cache markers or keys yourself.
- Keep `instructions:` the same from run to run. A date, a user's
  name, or anything else per run there makes every run write the cache
  afresh; put it in the input.
- `usage.input_tokens` is the whole input; `cache_read_tokens` and
  `cache_write_tokens` are parts of it, never added to it.
- Change caching on the agent: `cache: false` for an agent whose
  prompts are never sent twice, `cache: [ttl: :one_hour]` for a Claude
  agent whose runs often wait between steps (approvals, slow replies).
  The model's sheet says which TTLs it offers; `docs/MODELS.md` has what
  each provider takes.

## Models that bind their thinking

- Store `AssistantMessage.binding` and `SystemMessage`s with the turn
  (`to_map/1` does), and hide system messages from what people see.
  Keep an agent's instructions and tools stable within a thread.
- A thread whose every turn emits `[:clementine, :llm, :thinking_dropped]`
  (`clementine_llm_thinking_dropped_total`) is replayed out of order.
- For the text Claude Fable 5.1, Mythos 5.1, Opus 5.5, Sonnet 5.5, and
  Fable 5 write between tool calls, set
  `thinking: :adaptive, display: :updates` on the agent (or
  `thinking: :between_tools` on Sonnet 5.5), render `:thinking_delta`
  events (a new `index` is a new update), and show non-empty thinking
  blocks of stored turns.
- Test threads turn by turn with `Clementine.LLM.Anthropic.Fake` (the
  installer's `expect_claude_turn/2`). It fails a turn whose request
  lost an earlier turn's thinking, or holds a blank text block; pass
  `strict: false` only for a turn that changes the thread on purpose.
  Never set `prefix_mismatch: :drop_block` by default.

## Never

- Never send mail, call a service, broadcast, or write files in
  `run_finished/2`. A rollback cannot take them back, and a retried end
  repeats them. Insert an Oban job there instead.
- Never put work that must happen in `run_committed/2` or
  `run_transition/2`. Only `run_finished/2` commits with the run.
- Never do slow work in any callback. `run_finished/2` holds the run's
  transaction open, `run_committed/2` and `run_transition/2` run in the
  run's worker, the reaper's sweep, or the caller of `resume/2` or
  `cancel/1`, `run_event/2` runs once per token, and `authorize_tool/3`
  before each call it decides. Slow work is an Oban job inserted in
  `run_finished/2`.
- Never write the database from `run_event/2`. Store the conversation
  from the run's result in `run_finished/2`.
- Never write `agent_runs`, `agent_run_inbox`, or `agent_run_trace`, or
  insert, cancel, or retry a run's or a loop's Oban job yourself.
  `send/3` steps a loop. A column of your own on `agent_runs` (a tool
  trace, say) is the same mistake: read `Runs.trace/1`.
- Never copy `Clementine.Migration.content_columns/0` to a warehouse:
  they hold prompts, replies, tool arguments and results, and your
  `metadata`. Exclude them, and keep the facts (`fact_columns/0`): the
  trace's columns hold each model call's provider, platform, model,
  cache TTL, tokens, and cost, and each tool call's name and outcome. Keep `subject_id`,
  `actor_id`, and `tag_id` ids (never an email address or a Message-ID),
  or exclude them too, and exclude `agent_fingerprint` if your
  instructions differ by person.
- Never call `Clementine.Runs.resume/2` or `cancel/1` inside a
  transaction.
- Never call `Clementine.Lifecycle.*` (the protocol, the Ecto adapter,
  its codec, or its migration recipe) from an app on `Clementine.Runs`.
  `Clementine.RunView.close/2` takes the run; `Result.Cancelled.reason`
  is the stored reason.

## Not configurable

The child takes `repo`, `oban`, `queue`, `agents`, and `host`, and nothing
else is configurable. Run ids are UUIDs. A failed or interrupted run is
never retried (`max_attempts: 1`), because it may already have acted. The
reaper sweeps every minute with fixed thresholds and interrupts runs whose
node died. There is no option to look for: a need the runtime does not
meet is a change to Clementine.

## Testing

Oban runs in `:manual` testing mode, so the reaper does not start and
`send/3` steps nothing inline. Execute a run with
`perform_job(Clementine.Runs.Worker, %{"run_id" => run.id})`, and a
loop's step with `perform_job(Clementine.Runs.StepWorker, %{"run_id" =>
loop.id})` (a thread's first step runs `init/1`; the next starts the
turn a `send/3` asked for, which `Runs.child/2` then finds). Script the
model with `MyApp.AgentsCase`'s `expect_turn/1`, `text_events/1`, and
`tool_events/3`, or `expect_claude_turn/2`, whose options script what a
real response carries: `stop_reason: "refusal"` (or `"max_tokens"`,
`"pause_turn"`) and `stop_details:`, `usage:` with cache tokens, and
`api_errors: [529]`; a `{:error, "overloaded_error"}` step ends the
turn mid-stream, and `{:unfinished_tool_use, id, name, json}` cuts it
inside a call. Test each agent's refusal, cut-off answer, and empty
answer this way. Every host callback, `run_event/2`
included, has returned by the time `perform_job/2` does, so a test that
subscribed first finds the broadcasts in its mailbox.

To test a stop, run `perform_job/2` in a `Task`, wait until the model is
answering, and call `cancel/1` from the test. Script that answer as a
stream that arrives over time (an HTTP stub such as Bypass): a list from
`expect_turn/1` is already whole, so the run completes it.
