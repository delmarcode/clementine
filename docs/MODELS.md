# Models: Fact Sheets, Agents, and Adopting a New One

An agent names its model by the vendor's own id and makes its own
choices for it. Clementine ships a fact sheet for each current Anthropic
and OpenAI model, and reads it to decide what each request sends and
what it withholds, so an app never encodes what a model accepts. An app
overrides a fact it knows better (its prices), or declares a model
Clementine does not ship (an open model on OpenRouter, a fine-tune on a
self-hosted server), under `config :clementine, :models`.

The code: `Clementine.Model` (the sheet), `Clementine.Models` (the read
side, and the merge of an app's config), `Clementine.Models.Anthropic`
and `Clementine.Models.OpenAI` (the sheets), `Clementine.Platform` (where
a model is served: endpoints and credentials), `Clementine.LLM.Policy` (an
agent's choices checked against a sheet), `Clementine.LLM.Reasoning`
(the choices on each wire), `Clementine.LLM.Router`, the three
clients (`Clementine.LLM.Anthropic`, `Clementine.LLM.OpenAI`,
`Clementine.LLM.ChatCompletions`), `Clementine.Models.Warnings` (what
boot warns about), and `mix clementine.models` (the adoption report).

## The agent names its model and its policy

```elixir
defmodule MyApp.Agents.Screener do
  use Clementine.Agent,
    key: "triage",
    model: "claude-sonnet-5-5",
    effort: :high,
    max_tokens: 16_000

  @impl true
  def agent(run) do
    Clementine.Agent.new(
      # An eval's --model for this run, else the declared one.
      model: run.metadata["model"] || __model__(),
      instructions: MyApp.Prompts.triage(run.subject)
    )
  end
end
```

There is no alias, no job registry, and no default model. The agent is
the job: its key labels its runs, its traces, and its metrics, and two
agents that share a choice share a module attribute. `use` defines
`__model__/0`.

`use`'s choices are for `use`'s model. The runtime fills them in when an
`agent/1` leaves the model to `use` or names the same one: each choice
`agent/1` leaves unset, and `provider_options` key by key. `agent/1`
overrides a key `use` gives but cannot remove one; a key some runs go
without belongs in `agent/1`, not on `use`. When
`agent/1` picks another model for a run (an eval's `--model`), none of
them applies, since an effort or a TTL one model takes another may
refuse; that run takes the model's defaults and whatever `agent/1`
sets. An error says where the refused choice came from: `use`,
`Agent.new/1`, or the model `agent/1` picked for the run.

`Clementine.run/3` and `stream/3` take the module as well as a struct
(`Clementine.run(MyApp.Agents.Triage, prompt, run: run)`), and complete
its agent the same way. Either form is checked whole before anything
runs; an agent with no model raises there rather than at the first
call.

Where each check runs: `use` at compile time, with compile-time config,
so a model only `config/runtime.exs` declares compiles and is checked at
boot; `Agent.new/1` as far as the choices it has allow (a
`thinking: :enabled` whose `budget_tokens` `use` gives passes there);
boot, for every agent's `use`; the start of every run, whole; and each
request.

| Choice | Default | Checked against the sheet |
|---|---|---|
| `model` | required (here or on `use`) | a shipped sheet or a declaration |
| `platform` | the vendor's own (`:anthropic`, `:openai`), else the first the model lists that Clementine can send to | the model's `platforms`; boot checks its credentials ([Platforms and credentials](#platforms-and-credentials)) |
| `max_tokens` | `min(16_000, max_output)`: thinking counts toward it, so 8,192 is too low on a thinking model | `max_output` |
| `effort` | the model's `default_effort`, sent explicitly, so a vendor's recalibrated default never moves an agent | `thinking.efforts`, and `thinking.max_effort` for the thinking setting |
| `thinking` | `:adaptive` where the model takes it, else the model's own default | `thinking.types`; a refusal names what to use instead |
| `display` | the model's own (`:omitted` from Claude 4.7 on, `:summarized` before) | `:omitted`, `:summarized`, `:updates` (sends its beta), with adaptive or enabled thinking |
| `cache` | `true`: the model's shortest TTL on its platform | `cache.ttls`, and the model's prices per TTL |
| `provider_options` | `[]` | per vendor: Anthropic's `budget_tokens` (implies `thinking: :enabled`; at least 1,024 and below `max_tokens`) and `prefix_mismatch`; OpenAI's `summary` (`:concise` only after GPT-5; the reference deprecates `generate_summary`, which Clementine no longer takes); OpenRouter's `max_tokens`, `exclude`, `enabled` |

`Clementine.LLM.call/5` and `stream/5` take the same keys as per-call
opts, for scripts and evals.

What the clients do with the facts: send no `thinking` field where the
model's default is what the agent asked for; send `thinking: :off` as
`disabled` on a model that thinks by default, and refuse it at build on
one that always thinks (Opus 5.5, Fable 5.1), naming a lower effort or
`:between_tools`; send `prompt_cache_options` only where the sheet's
TTLs are OpenAI's; send `defer_loading` only where
`features.tool_search`; check thinking bindings only where
`thinking.binding == :prefix`; send a skill's load as a
mid-conversation system message only where
`features.mid_conversation_system`, and its tools defined inside it only
where `features.inline_tools` too; send `response_format` on Chat
Completions only where `features.structured_outputs`.

## The sheets

```elixir
Clementine.Models.get!("claude-sonnet-5-5")
#=> %Clementine.Model{
#=>   id: "claude-sonnet-5-5", vendor: :anthropic, line: :sonnet,
#=>   display_name: "Claude Sonnet 5.5", released_on: ~D[2026-09-28],
#=>   lifecycle: %{status: :active, retires_not_before: ~D[2027-09-28], ...},
#=>   context: 1_000_000, max_output: 128_000,
#=>   thinking: %{default: :adaptive, types: [:adaptive, :between_tools],
#=>               efforts: [:low, :medium, :high, :xhigh, :max], default_effort: :high,
#=>               max_effort: %{between_tools: :high}, binding: :prefix, display: :omitted},
#=>   rejects: [:temperature, :top_p, :top_k, :prefill, :forced_tool_choice, :budget_tokens],
#=>   features: %{tool_search: true, structured_outputs: true, mid_conversation_system: true,
#=>               inline_tools: true, streaming: true},
#=>   cache: %{min_prefix: 512, ttls: [:five_minutes, :one_hour]},
#=>   prices: %Clementine.LLM.Pricing{currency: "USD", input: 2_000_000, output: 10_000_000,
#=>             cache_read: 100_000, cache_write: %{five_minutes: 2_500_000, one_hour: 4_000_000},
#=>             over: nil, source: "https://platform.claude.com/docs/en/about-claude/pricing", ...},
#=>   platforms: [anthropic: %{...}, bedrock: %{id: "anthropic.claude-sonnet-5-5", lifecycle: :partner}, ...],
#=>   source: "https://platform.claude.com/docs/en/models/sonnet-5-5/overview", read: ~D[2026-11-01]
#=> }
```

`Clementine.Model` documents every fact. Each sheet carries the page it
was read from and the date; the vendor modules list the pages behind
the facts. Shipped today, read 2026-11-01:

| Vendor | Active | Deprecated | Retired |
|---|---|---|---|
| Anthropic | `claude-fable-5-1`, `claude-mythos-5-1`, `claude-opus-5-5`, `claude-sonnet-5-5`, `claude-haiku-5-5`, `claude-opus-5`, `claude-sonnet-5`, `claude-fable-5`, `claude-mythos-5`, `claude-opus-4-8`, `claude-opus-4-7`, `claude-opus-4-6`, `claude-sonnet-4-6`, `claude-opus-4-5` (and `-20251101`), `claude-haiku-4-5` (and `-20251001`) | `claude-mythos-preview` (no date set), `claude-sonnet-4-5` (and `-20250929`), retiring 2026-11-30 | `claude-opus-4-1-20250805`, `claude-opus-4-20250514`, `claude-sonnet-4-20250514`, and every older id the deprecations page lists (Claude 3.x, 2.x, 1.x, Instant), each naming its replacement |
| OpenAI | `gpt-6.1-terra`, `gpt-6.1-sol`, `gpt-6-sol`, `gpt-6-luna`, `gpt-6-astra`, `gpt-5.6-sol`, `gpt-5.6-terra`, `gpt-5.6-luna`, `gpt-5.5`, `gpt-5.5-pro` (does not stream, so no agent runs it), `gpt-5.4`, `gpt-5.4-pro`, `gpt-5.4-mini`, `gpt-5.2`, `gpt-5.2-pro` | `gpt-5`, `gpt-5-mini`, `gpt-5-nano`, `gpt-5-pro` (shut down 2026-12-11), `gpt-4.1`, `gpt-4.1-mini` (2027-01-14), `gpt-5.1`, `gpt-5.4-nano` (2027-04-01) | `o4-mini`, `gpt-4.1-nano` (shut down 2026-10-23) |

The read side:

- `Clementine.Models.get/1` and `get!/1`: one model, with the app's
  override merged in.
- `list/1`: every model, filtered by `line:`, `vendor:`, `lifecycle:`
  (a status), or `platform:`.
- `newest/2`: the active model in a line released last
  (`Clementine.Models.newest(:sonnet)`), or the last one a platform
  serves (`newest(:sonnet, platform: :bedrock)`).
- `for_platform/2`: a model's facts on one platform, with that
  platform's id (`Clementine.Model.platform_id/1`) and deltas.

A request goes to the agent's `platform:`, else the vendor's own
(`:anthropic`, `:openai`), else, for a model an app declares, the first
platform it lists that Clementine can send to. The platform entries on
Claude sheets follow one scheme, the endpoint each platform's Messages
client sends to: `bedrock:` is Bedrock's Messages endpoint
(`anthropic.<id>`), so a model Bedrock serves only through InvokeModel
(Opus 4.6, Sonnet 4.6, the 4.5 snapshots, older) has no entry;
`foundry:` is the default deployment name, and takes no mid-conversation
system messages; `vertex:` is the dateless id from the 4.6 generation on
and `<alias>@<date>` before it, and `claude_on_aws:` the Claude API's
id, both facts no request reaches until OPS-199.

## Boot, build, and the clock

`Clementine.Agent.new/1` checks an agent's model and choices against
the sheet, so `use Clementine.Agent` with a typo fails the build. Boot
checks them again for every agent in the child spec's `agents:`, since
config can change after a build, checks every model the app offers
(below) as an agent's model with the model's own defaults, and checks
`config :clementine, :models` when Clementine starts.

| Finding | Outcome |
|---|---|
| a model no sheet and no declaration knows | error, naming the nearest known ids |
| a model on no platform Clementine can send to, or whose platform has no credential configured | error |
| a thinking setting the model refuses (`:off` on Opus 5.5 or Fable 5.1, `:adaptive` on Haiku 4.5, `budget_tokens` on Claude 4.7 and later) | error, naming what it takes instead |
| an effort the model lacks, or above a thinking setting's cap (`:between_tools` above `:high`) | error, naming the levels |
| `max_tokens` over `max_output` | error, naming the ceiling |
| a cache TTL the model does not offer on its platform, or a per-TTL price without the agent's TTL | error, naming the TTLs |
| a price list partial, finer than six decimals, or in a second currency | error |
| a sheet whose status is `:retired` in this Clementine release | error, naming the replacement |
| a deprecated model, a date that has passed (a not-sooner-than date, a shutdown date), or sheets read more than 120 days ago | a warning, never an error (below) |

**Boot is clock-independent.** Every error comes from the sheets and the
app's config, never from the date. A node that restarts after a
vendor's shutdown date still boots, its non-AI parts included; the
vendor's own error ends the run that reaches the model, and the next
Clementine release marks it retired.

What compares a date with today only warns, and is logged, never
raised (`Clementine.Models.Warnings`); `mix clementine.models` prints
the same:

- when Clementine starts: the stale sheets, and every model the app
  offers (below);
- when `{Clementine, ...}` starts: every agent in its `agents:` that
  declares a model;
- on an agent module's first `Clementine.run/3` or `Clementine.stream/3`
  in the node, unless the runtime logged it already: that agent's model.
  An app that runs agents only in process (evals, scripts) gets each
  one's warnings once, on its first run. The flag is per node, so a test
  that asserts such a warning calls `Clementine.Models.Warnings.reset/0`
  in its `setup`, or it passes or fails by which test ran the agent
  first.

| Warning | When |
|---|---|
| deprecated | the sheet's status is `:deprecated`; it names the vendor's retirement or shutdown date and replacement (gpt-5, Sonnet 4.5) |
| not-sooner-than date passed | the day after `retires_not_before`, the date the vendor promised the model until: it may now retire it with notice (Haiku 4.5, from 2026-10-16) |
| shutdown date reached | from the day of `retires_on`, a retirement or shutdown date the vendor set: its own error ends the runs that reach the model (gpt-5, from 2026-12-11) |
| stale sheets | the newest `read` date among one vendor's sheets that Clementine ships is more than 120 days old (this release's, 2026-11-01 for both, from 2027-03-02): upgrade Clementine, or run `mix clementine.models --check` |

A retired model gives none of these: boot refuses it.

Boot reads no network. The vendors' Models APIs are read only by
`mix clementine.models --check`.

At request time a provider error the facts did not predict ends the run
as `invalid_request`, as before: a sheet is a best effort, and the API
stays the judge.

## An offer: models an app picks per run

An app that builds agents from data, where a tenant picks the model for
its agent and a stored row holds the id, declares no model on `use
Clementine.Agent`; `agent/1` names the row's. The app's offer, the ids a
row may hold, stays the app's (it validates rows against it). Point
Clementine at it, as a list or a function that returns one. An entry is
a model id, which runs on the model's defaults, or `{id, choices}`, with
the choices its agents make for that model (`Clementine.LLM.Policy`),
`platform:` among them:

```elixir
# config/config.exs
config :my_app, :models,
  offered: [
    {"claude-opus-5-5", max_tokens: 64_000, platform: :bedrock},
    {"claude-sonnet-5-5", max_tokens: 64_000},
    "gpt-6-astra"
  ]

config :clementine, :offer, {MyApp.Models, :offer, []}
```

`MyApp.Models.offer/0` returns that list as it stands. Clementine calls
it when it starts, before the app's own processes, and
`mix clementine.models` calls it with nothing started, so it reads
config, not a Repo or a process; an error it raises names
`config :clementine, :offer`.

Boot (`{Clementine, ...}`) then checks each entry as an agent's model
and choices: an unknown or retired id, a choice the model refuses, or a
platform with no credential fails boot. The credential checked is the
one of the platform the entry resolves to, so an app that reaches
Claude only through Bedrock or Foundry offers Claude ids with
`platform:` and configures no Claude API key. Clementine warns for each
offered model when it starts, as for an agent's, and
`mix clementine.models` reports each entry beside the agents
(`Clementine.Models.offer/0`).

## Overrides and declarations

`config :clementine, :models` is a map from model id to facts. A key
Clementine ships is an override, merged over its sheet; any other key
is a model the app declares.

```elixir
config :clementine, :models, %{
  # Override: a negotiated rate. Everything else stays shipped.
  "claude-opus-5-5" => [
    prices: [
      currency: "USD", input: 3.60, output: 18.00, cache_read: 0.18,
      cache_write: [five_minutes: 4.50, one_hour: 7.20],
      source: "contract 2026-10", read: ~D[2026-10-15]
    ]
  ],

  # Declaration: an open model on OpenRouter.
  "deepseek/deepseek-v3.2" => [
    vendor: :deepseek,
    context: 163_840,
    max_output: 16_000,
    thinking: [default: :adaptive, types: [:adaptive], efforts: [:low, :medium, :high]],
    features: [structured_outputs: true],
    platforms: [openrouter: []]
  ],

  # Declaration: a fine-tune on a platform the app names (`tinker:`
  # under config :clementine, :platforms, below).
  "qwen3-triage-ft" => [
    vendor: :qwen,
    context: 128_000,
    max_output: 16_000,
    platforms: [tinker: [id: "tinker://run:train:0/sampler_weights/000080"]]
  ]
}
```

An override merges key by key into `lifecycle`, `thinking`, `features`,
`cache`, and each entry of `platforms`, and replaces any other fact
(`prices` whole). A declaration needs `vendor`, `context`, `max_output`,
and `platforms`. The rest default to a model that does not think, binds
nothing, takes no system message in place, has no structured outputs,
and caches on its own. Without structured outputs, a Chat Completions
platform sends no `response_format` (the agent's instructions describe
its answer, and the engine checks it); on `:anthropic` or `:openai`,
whose clients send the schema as given, an agent with an
`output_schema:` is refused. Say what is true of it:

- A model that reasons: `thinking: [default: :adaptive, types:
  [:adaptive], efforts: [...]]`, and `default_effort:` if it has one.
- A Claude model Clementine lacks (5.1 or later):
  `thinking: [binding: :prefix]`, and
  `features: [mid_conversation_system: true, inline_tools: true]`, and
  `features: [structured_outputs: true]`, or an agent with an
  `output_schema:` is refused on `:anthropic`. Better, declare it
  `based_on:` the sheet it succeeds (below), which carries all of these.
  What a platform never takes stays off there whatever a declaration
  says (`Clementine.Platform.withheld/1`): the same declaration sends
  inline tools on `:anthropic`, a skill's tools in `tools` on Bedrock,
  and folds the load into the system prompt on Foundry.
- An OpenAI model Clementine lacks, on `:openai`: its efforts and
  default, `cache: [min_prefix: 1024, ttls: [:thirty_minutes,
  :twelve_hours]]` from GPT-5.6 on, and `features: [structured_outputs:
  true]`, or an agent with an `output_schema:` is refused; `based_on:`
  the nearest shipped sheet carries them.
- A Claude model behind OpenRouter or a proxy:
  `cache: [ttls: [:five_minutes, :one_hour]]`, so `cache_control`
  markers go.
- An OpenAI GPT-5.6 or later model on OpenRouter or Bedrock:
  `cache: [ttls: [:thirty_minutes]]`. Clementine sends it no TTL, and the
  platform bills writes at thirty minutes; `cache: false` sends
  `prompt_cache_options.mode: "explicit"`, which turns caching off.
- A server whose grammar enforces `response_format` over the whole
  completion (vLLM, SGLang, Ollama, llama.cpp) would leave the model no
  way to call a tool: leave `structured_outputs` off.

A platform entry takes `id:` (default: the model's id), `features:` and
`cache:` deltas, and `lifecycle: :partner` (the platform sets its own
retirement dates). Endpoints and credentials are the platform's, never
the model's.

### A new model the day it ships

A vendor's new model needs no Clementine release. Declare it with
`based_on:` the shipped sheet it succeeds: the declaration starts from
that sheet's facts (thinking, efforts, binding, rejects, features,
cache, platforms), overrides what it names, and goes by the new id.

```elixir
config :clementine, :models, %{
  "claude-sonnet-6" => [
    based_on: "claude-sonnet-5-5",
    display_name: "Claude Sonnet 6",
    released_on: ~D[2027-01-12],
    thinking: [default_effort: :medium]
  ]
}
```

What names the base model stays behind: its `display_name`,
`released_on`, `lifecycle`, `prices`, `source`, and `read`. Give the
declaration its own `released_on:`, as above: without one it counts as
older than every dated model in its line, so `Clementine.Models.newest/2`
and `mix clementine.models` never name it the newest. It keeps the
base's platforms, each under the new id as that platform's scheme gives
it: `anthropic.claude-sonnet-6` on Bedrock's Messages endpoint, and
`claude-sonnet-6` itself elsewhere (a new Claude model is dateless on
Vertex). A platform entry in the declaration overrides that. A retired
sheet is no base: `based_on:` one fails and names its replacement.
A bare declaration, without `based_on:`, knows none of a Claude model's
facts: no efforts, no binding, no tool search, no TTLs. When the next
Clementine release ships the model's sheet, delete the declaration.

A declaration may name an effort level Clementine does not
(`thinking: [efforts: [..., :ultra]]`): it goes to the wire as written,
and ranks where the sheet lists it. Thinking types, TTLs, platforms,
and rejected features stay closed, because each needs the client to do
something new; a vendor's new one waits for a Clementine release.

## Platforms and credentials

A platform is where a model is served: an endpoint, a credential, the
id the model goes by there, and what the model cannot do there
(`Clementine.Platform`). The app configures each platform it sends to,
never on a model:

```elixir
config :clementine, :platforms,
  anthropic: [api_key: {:system, "ANTHROPIC_API_KEY"}],
  openai: [api_key: {:system, "OPENAI_API_KEY"}],
  bedrock: [region: "us-east-1", api_key: {MyApp.Bedrock, :token, []}],
  foundry: [
    resource: "myapp-prod",
    api_key: {:system, "ANTHROPIC_FOUNDRY_API_KEY"},
    # Foundry's model field is the deployment name an admin chose; it
    # defaults to the model id.
    deployments: %{"claude-sonnet-5-5" => "sonnet-chat"}
  ],
  tinker: [
    protocol: :chat_completions,
    base_url: "https://tinker.thinkingmachines.dev/services/tinker-prod/oai/api/v1",
    api_key: {:system, "TINKER_API_KEY"}
  ]
```

An agent moves to another platform with one line, and nothing else
changes: its requests, its trace's and metrics' `platform`, and the
platform `Clementine.Cost.of/3` takes all follow it.

```elixir
use Clementine.Agent, key: "triage", model: "claude-sonnet-5-5", platform: :bedrock
```

| Platform | Wire | Endpoint | Credential | Model id |
|---|---|---|---|---|
| `:anthropic` | Messages | `https://api.anthropic.com/v1/messages` | `api_key:`, sent as `x-api-key` | the vendor id |
| `:openai` | Responses | `https://api.openai.com/v1/responses` | `api_key:`, a bearer | the vendor id |
| `:bedrock` | Messages for Claude; Chat Completions for the open models it serves | `https://bedrock-mantle.{region}.api.aws/anthropic/v1/messages`; `.../v1/chat/completions` on the same host | `api_key:`, an Amazon Bedrock API key: `x-api-key` on Messages, a bearer on Chat Completions | `anthropic.<id>` for Claude |
| `:foundry` | Messages, Claude only | `https://{resource}.services.ai.azure.com/anthropic/v1/messages` | `api_key:`, sent as `api-key`, or `access_token:`, a Microsoft Entra ID token sent as a bearer | the deployment name (`deployments:`), default the model id |
| `:openrouter` | Chat Completions | `https://openrouter.ai/api/v1/chat/completions` | `api_key:`, a bearer | OpenRouter's `vendor/model` slug |
| `:vertex` | Chat Completions, for the open models Vertex serves | built from `project:` and `region:` | `access_token:`, an OAuth token | `publisher/model` |
| `:openai_compatible` | Chat Completions | `base_url:` | an optional `api_key:` | the server's |
| an app's own name | `protocol: :chat_completions` or `:messages` | `base_url:` | an optional `api_key:` | the server's |

Every Messages platform takes `anthropic-version: 2023-06-01` and the
Claude API's body. Where a platform speaks two wires, the model's vendor
picks one. `base_url:` replaces a default endpoint: on Messages it is
the part before `/v1/messages`, on Responses and Chat Completions the
part before `/responses` or `/chat/completions`, and on Bedrock the
Mantle host both wires share. Bedrock takes `region:` or `base_url:`,
Foundry `resource:` or `base_url:`, Vertex `project:` and `region:` or
`base_url:`.

A credential is a literal string, `{:system, "ENV_VAR"}`, or
`{module, function, args}` called on every request. A short-lived one
takes the last form, with a function that caches the token and mints a
new one before it expires: an Amazon Bedrock short-term API key lasts
12 hours at most (AWS's `aws-bedrock-token-generator` mints them), a
Microsoft Entra ID token and a Google OAuth token about an hour. Boot
checks that the platform each agent's model goes to is configured with
its credential (present, not resolved: `{:system, ...}` passes before
the variable is set), except under a test's mock client. The app config
keys these replaced (`anthropic_api_key`, `anthropic_base_url`,
`openai_api_key`, `bedrock_region`, `vertex_access_token`, ...) fail
boot, naming their place under `:platforms`.

**No error carries a credential**, whatever its shape or malformation:
not `Clementine.Error`'s `message` or `raw`, the stored
`agent_runs.error`, a log line, or telemetry metadata.

- A credential is checked each time a request resolves it. Whitespace
  at its ends is trimmed, so a secret file's trailing newline (a
  Kubernetes secret made with `--from-file`) is no part of the key.
  What is left must be printable ASCII with no spaces; anything else (a
  control character, a line break inside it, a non-ASCII character)
  fails the request with an error that names the platform and where the
  value came from, never the value. A literal credential is checked at
  boot too, since every request would fail it; `{:system, ...}` and
  `{m, f, a}` are resolved per request only.
- A transport failure is named by its reason's atom
  (`Request failed: :econnrefused`, `raw: {:request_failed,
  :econnrefused}`), never by a transport exception's message, which can
  quote a header's value.
- Every credential the request sent is scrubbed (`**redacted**`) from
  the provider's answer before Clementine acts on it: an error body (a
  streamed one decoded first where it is JSON, so an escaped key is
  caught), and every event of a stream, not only its errors, object
  keys included. A field of a shape the API does not document ends the
  call as an error naming the field's type; a raise on such an answer is
  named by its module, never its message; a chunk that is not JSON, or
  tool input that is not an object, is named by where it failed or by
  its JSON type, never quoted. A refusal's category shows only when it
  is a plain identifier. Stacktraces Clementine keeps or emits carry
  each frame's arity, never its arguments. Clementine scrubs whole values and never cuts a key itself; a
  masked form a provider quotes (OpenAI's 401 shows a key's first and
  last characters) is left as the provider wrote it.
- No provider request follows a redirect: Req carries `x-api-key` and
  `api-key` to a new host. A 3xx is the request's answer, a
  non-retryable error saying so, with no body kept (it names where it
  points), and a `base_url:` proxy must answer in place.
- **A tool's errors.** A tool or a verifier that raises or exits
  with a Req or Mint transport exception reaches the model, the trace,
  the run, and the logs as the exception's type and
  reason (`Tool crashed: Req.HTTPError: invalid_header_value`), never
  its message, which can quote the tool's own credential. Clementine
  does not know a tool's secrets: anything else a tool returns, or puts
  in another exception's message, goes to the model as the tool wrote
  it.

**Not built.** Bedrock and Foundry are reached with bearer credentials
only: AWS SigV4 signing, Bedrock's InvokeModel and Converse APIs (and
their ARN-versioned ids), and IAM role assumption are not built, so
Bedrock serves what its Messages endpoint serves (Claude Opus 4.7 and
later, and Haiku 4.5). Claude on Vertex and Claude Platform on AWS
arrive with OPS-199.

**What a platform withholds** is in the model's facts on it
(`Clementine.Models.for_platform/2`), which the clients read. What a
platform never takes, on any model, is the platform's
(`Clementine.Platform.withheld/1`), set off over any sheet or
declaration; what one model lacks on one platform is its sheet's entry
for that platform.

- Foundry has no mid-conversation system messages (Anthropic's platform
  table, read 2026-11-01), so a skill's load folds into the system
  prompt and `tools` there.
- Bedrock and Vertex take mid-conversation system messages, but
  Anthropic's mid-conversation system messages page documents a tool
  defined inside one (the `inline-tools-2026-09-15` beta) on the Claude
  API only. A skill's tools therefore join `tools` there
  (`inline_tools: false`), which costs the cache and, on a model that
  binds its thinking, the earlier turns' thinking at the load, as on
  Foundry. `[:clementine, :llm, :thinking_dropped]` reports that drop
  with `cause: :fold`, and Clementine logs it at info rather than as a
  warning. Bedrock documents tool changes by reference
  (`mid-conversation-tool-changes-2026-07-01`), which Clementine does
  not send.
- Neither Bedrock nor Foundry has server-side `fallbacks`, the Models
  API, or Message Batches, none of which Clementine sends. Foundry's
  deployments hosted on Azure also refuse code execution, Agent Skills,
  and the Files API, which Clementine does not send either.

**Prices.** A call costs its model's prices wherever it runs. Foundry
bills at the Claude API's rates. Bedrock prices Claude itself, and
Anthropic's pricing page defers to AWS's: its regional endpoints cost
10% more than its global ones. An app that runs a model on Bedrock and
pays something else overrides that model's `prices:`; one price per
model holds across platforms, so the same model on two platforms at
two prices is not modeled.

## Adopting a new model

`mix clementine.models` is the adoption report. For every agent the app
runs, it shows the agent's model, the platform its requests go to, the
model's lifecycle, the newest active model in its line that platform
serves, and the facts that differ between the two. For the installer's sample app:

```
$ mix clementine.models
agent    model              platform   lifecycle                              newest in line     differs on the newest
chat     claude-sonnet-5    anthropic  active, retires not before 2027-06-30  claude-sonnet-5-5  binding none->prefix; thinking +between_tools -off; cache read 0.1x->0.05x; min prefix 1024->512
weather  claude-sonnet-5-5  anthropic  active, retires not before 2027-09-28  -                  -

Clementine's model sheets were read 2026-11-01. mix clementine.models --check compares them with the vendors' Models APIs.
```

- **Which agents.** Every module that implements `Clementine.Agent` in
  the project and in each dependency that depends on Clementine, read
  from the compiled code: a superset of the child spec's `agents:`, with
  no database and nothing started. Run it in dev: under `MIX_ENV=test`
  the agents in `test/support` get rows too. Each agent's model is its
  `use`'s (`__model__/0`), with its choices, resolved and checked as
  boot resolves and checks them. An agent that picks its model in
  `agent/1` gets a row saying so; the models it may pick come from the
  offer (above), one row per entry, resolved with its choices.
  `--model ID` adds a row for any other id.
- **Newest in line.** The active model in the line released last that
  the row's platform serves; `-` when the row's model is that one, `no
  line` when it names no line. A model the app declares counts only with
  a `released_on:` (a `based_on:` declaration leaves the base's date
  behind), so give a declared successor one to see it here.
- **What differs.** Whether the model binds its thinking, the thinking
  types it takes, the cache read multiplier, the minimum cached prefix,
  the context window, the input and output prices (the app's override,
  where it has one), and the price tier. A retired model is compared
  with nothing; its lifecycle names its replacement.
- **Warnings** follow the table: the ones boot logs (above).
- **`--json`** prints the same as JSON, for CI. Run `mix compile` first,
  so compiler output does not precede the JSON on stdout. The task
  exits 1 when boot would refuse an agent's or an offered model (an
  unknown or retired id, a choice the sheet refuses, a platform with no
  credential configured), or when `--check` finds a difference or
  cannot read a vendor's API, an `api_key:` that gives no usable key
  included. Warnings never change the exit status.

`--check` reads Anthropic's and OpenAI's Models APIs with the
credentials of the `anthropic:` and `openai:` platforms
([Platforms and credentials](#platforms-and-credentials)), resolved as
a request resolves them, at each platform's `base_url` (or default):
`<base_url>/v1/models` on Anthropic's (`https://api.anthropic.com/v1/models`)
and `<base_url>/models` on OpenAI's (`https://api.openai.com/v1/models`).
It reports where the sheets differ, sheet then API. A vendor whose
platform has no `api_key:` is skipped: Bedrock, Vertex, Foundry, and
the Chat Completions platforms have no Models API it reads, so an app
that reaches Claude only through one of them gets a note that nothing
was compared, and exit 0. An `api_key:` that gives no usable key (an
unset variable, a function that raises, throws, or returns no string)
fails its vendor, as a request would. A key is trimmed and checked as
every request checks it ([Platforms and credentials](#platforms-and-credentials)),
and one with non-printable characters is refused, never sent. No output,
text or JSON, carries a key, a credential function's arguments, or what
it raised, and no redirect is followed.

| | Anthropic | OpenAI |
|---|---|---|
| ids the sheets lack | every active or deprecated id it lists; a retired one the sheets never shipped is counted, not flagged | ids OpenAI (or `system`) owns that it created after the sheets were read; older ids (embeddings, audio, images) and the organization's fine-tunes are counted, not flagged |
| lifecycle | `lifecycle`, `deprecated_at`, `retires_at` | `shutdown_date` |
| capabilities | thinking types, effort levels, structured outputs | none in the API |
| ceilings | `max_input_tokens` (context), `max_tokens` (max output) | none in the API |
| prices | none in the API | none in the API |

A model the app declares is compared by its declared facts, so
`--check` also says where a `based_on:` declaration differs from what
the vendor lists.

OpenAI's `created` is when OpenAI made the model, which can be weeks
before it launched. A model OpenAI created before the sheets were read
and launched after is counted among the ids not shipped, not flagged:
`--check` misses it, and `--json` lists it under `unshipped`. The fix
is a list of the ids OpenAI listed when the sheets were read, which
needs a live read Clementine's releases have not yet made.

### A new model ships: what an app does

1. Learn of it: a Clementine release ships its sheet, or `mix
   clementine.models --check` (in CI, with `--json`) reports an id the
   sheets lack. Until the release, declare it the same day under
   `config :clementine, :models`, `based_on:` the sheet it succeeds
   ([A new model the day it ships](#a-new-model-the-day-it-ships)).
2. Run `mix clementine.models`: it shows which agents could move, to
   which model, and what moving changes.
3. Change `model:` on one agent. The build and boot say if its
   `thinking`, `effort`, `max_tokens`, or TTL no longer fit, and name
   the fix.
4. Run its evals with the new id first, where it has them (an
   `agent/1` that reads `run.metadata["model"]`).
5. A turn agent moving onto a model that binds its thinking needs
   nothing more: the binding check drops stale thinking rather than
   failing, and the Anthropic fake refuses an invalidating edit in the
   app's tests (the runtime guide's
   [Models that bind their thinking](../guides/runtime.md#models-that-bind-their-thinking)).
6. A tenant-facing app adds the id to its offer, and moves its rows when
   it chooses: ids are pinned snapshots that never rename.

When the vendor deprecates the old model, boot warns, and warns again
once its dates pass; the agent keeps running until the vendor's own
error says otherwise. The Clementine release that marks the model
`:retired` fails boot for any agent or offer still naming it, naming the
replacement.

## Structured output

An agent's `output_schema:` goes to the provider as its own structured
output, which constrains the model's text answer to the schema (tool
calls are unaffected):

| Client | Request field |
|---|---|
| Anthropic | `output_config.format`: `{"type": "json_schema", "schema": ...}`, beside the `effort` |
| OpenAI | `text.format`: `{"type": "json_schema", "name": "output", "schema": ..., "strict": true}` |
| Chat Completions | `response_format`: `{"type": "json_schema", "json_schema": {"name": "output", "schema": ..., "strict": true}}`, only where the sheet says `features.structured_outputs` |

The Anthropic and OpenAI clients send the schema as given, so an agent
with an `output_schema:` on a model whose sheet has no structured
outputs there (gpt-5.4-pro, gpt-5.2-pro) fails at build, at boot, and at
the run's start, naming the fix, rather than with a 400 mid-run.

The engine checks the answer either way (`Clementine.OutputSchema`), so
a declared model without structured outputs still answers in shape when
its instructions describe the answer (one markdown fence around the
JSON is tolerated). A grammar-enforcing server (vLLM, SGLang, Ollama,
llama.cpp) would take an agent's tools away, so a declared model leaves
`structured_outputs` off unless its server constrains only the answer.

A refusal and a cut-off answer read the same on every provider: the
refusal text is the turn's text with stop reason `"refusal"` (an
OpenAI refusal content part or `response.refusal.delta`, a Chat
Completions `refusal`), a content filter's stop is `"content_filter"`,
and an answer that ran out of output tokens stops with `"max_tokens"`
(OpenAI's `response.incomplete` with `max_output_tokens`, Chat
Completions' `length`); any other incomplete OpenAI response, and a
Chat Completions finish reason Clementine does not know (OpenRouter's
`"error"`, a server's own), stops with `"incomplete"`, the server's
reason kept in the stop details. A refusal or a content filter beats
the turn's calls on every provider: none runs. A final turn that stops
on any of them fails the run, `:refused` or `:truncated`
(`Clementine.Error.stopped/2`), before a schema agent's answer is
decoded, and so does a turn cut inside a call (an OpenAI call item
that ends `"incomplete"`, the call a Chat Completions `length` stop
fell in), whose calls none runs.

## Prompt caching

Every step of the model–tool cycle sends the tools, the system prompt,
and the conversation so far, and each step's prompt starts with the
last one's. Caching is on by default: each client sends what its
provider needs for the provider to reuse that prefix, and reports what
the provider says it read from and wrote to its cache in
`Clementine.Usage`. `input_tokens` is every input token the request
processed, and `cache_read_tokens` and `cache_write_tokens` are parts of
it, whatever the provider's own convention; the trace's `:model_call`
entries, results, checkpoints, and `[:clementine, :llm, :stop]`
telemetry carry all four. A provider that reports a total smaller than
its own cache parts has the total raised to their sum, and
`[:clementine, :llm, :usage_clamped]` fires, so a provider that changed
its convention shows up instead of undercounting quietly.

| Provider | What Clementine sends | What's reported | Limits |
|---|---|---|---|
| `:anthropic` | `cache_control` on the system prompt (on the last tool loaded up front when there is none), and the top-level `cache_control` the API moves to the last cacheable block. TTL: `:five_minutes` (default) or `:one_hour`, as the sheet offers. | `cache_read_input_tokens` and `cache_creation_input_tokens`, added to `input_tokens`, which excludes them. | 2 of the 4 breakpoints a request may carry. A prefix under the model's minimum (512 to 4,096 tokens) is not cached and costs nothing extra. Each breakpoint looks back 20 positions for an earlier write. Writes cost 1.25× input (5 minutes) or 2× (1 hour); reads 0.1× or less. |
| `:openai` | `prompt_cache_key` (see "The key" below). On a sheet offering `:thirty_minutes` (GPT-5.6 and later), `prompt_cache_options.ttl` (`:thirty_minutes` default, or `:twelve_hours`); with `cache: false`, `prompt_cache_options.mode: "explicit"` and no breakpoints, which turns caching off. | `input_tokens_details.cached_tokens` and `cache_write_tokens`, parts of `input_tokens`. | Caching is automatic (from 1,024 tokens on GPT-5.6 and later). Writes cost nothing before GPT-5.6, and 1.25× (30 minutes) or 2.5× (12 hours) from it. Older models keep their own retention; `cache: false` cannot turn their caching off. |
| `:openrouter` | A model declared with `cache: [ttls: [:five_minutes, :one_hour]]` (Claude): a `cache_control` content part on the system prompt and the top-level `cache_control`, as on Anthropic. Every model: `prompt_cache_key`, which OpenRouter uses for sticky provider routing. A model declared with `cache: [ttls: [:thirty_minutes]]` (OpenAI GPT-5.6 and later) and `cache: false`: `prompt_cache_options.mode: "explicit"`, which turns its caching off. | `prompt_tokens_details.cached_tokens` and `cache_write_tokens`, parts of `prompt_tokens`. | Other models cache on their own (OpenAI, DeepSeek, Gemini 2.5 and later, Grok, Moonshot); a declaration's marker TTLs send the markers to any model. GPT-5.6 and later bill writes at 1.25× for 30 minutes. |
| `:bedrock` | Nothing, except `prompt_cache_options.mode: "explicit"` for a model declared with `cache: [ttls: [:thirty_minutes]]` (OpenAI GPT-5.6 and later) and `cache: false`, which turns its caching and its write charge off. | `prompt_tokens_details.cached_tokens`, and `cache_write_tokens` where reported (GPT-5.6 and later). | Implicit caching where the model has it, from 1,024 tokens for OpenAI models; GPT-5.6 and later bill writes at 1.25× for 30 minutes. They also take explicit `prompt_cache_breakpoint`s, which Clementine does not send: implicit mode already marks the latest message. |
| `:vertex` | Nothing. | `prompt_tokens_details.cached_tokens` where reported. | Implicit caching only, in Preview, for some MaaS open models, from 4,096 tokens; Vertex names no request field. Its docs call the count `cachedContentTokenCount` and do not say how the OpenAI-compatible endpoint reports it. |
| `:openai_compatible` | Nothing, unless the model is declared with marker TTLs (a proxy that fronts Claude), which sends the Anthropic-style markers. | `prompt_tokens_details.cached_tokens` and `cache_write_tokens` where the server reports them (vLLM: `--enable-prompt-tokens-details`); a LiteLLM proxy's top-level `cache_creation_input_tokens` and `cache_read_input_tokens`. | vLLM and SGLang cache prefixes on their own. |

Every Chat Completions stream asks for usage
(`stream_options.include_usage`), since the dialect sends none
otherwise, whatever the agent's `cache:`. Every target takes or ignores
it: Bedrock needs it for usage, OpenRouter treats it as a no-op, Vertex
ignores parameters it does not know, and vLLM, Ollama, and LiteLLM
support it.

**The lifetime.** A run's steps are seconds apart, and every read
renews an entry, so the shortest TTL keeps a running run's cache warm
and is the cheapest write. A run that parks for an approval, or a
thread whose user answers later, writes its prefix again on the first
step after the cache expired. A longer TTL (`ttl: :one_hour` on
Anthropic, `ttl: :twelve_hours` on GPT-5.6 and later) pays more for
every write to keep that one, and pays off only when such gaps are
common:

```elixir
use Clementine.Agent, key: "chat", turn: true, model: "claude-sonnet-5-5", cache: [ttl: :one_hour]
use Clementine.Agent, key: "classify", model: "claude-haiku-5-5", cache: false
```

`cache: false` suits an agent that makes one model call per run and
whose prompt is never sent again, where a write is never read.

An agent has one TTL, so a cost reckoned from it prices every write at
that lifetime. On a one-hour Anthropic agent, the writes the API makes
itself after a server tool's result (a tool search) are five-minute
writes priced as one-hour ones: a small overcharge.

**The key.** `prompt_cache_key` is a hash of the run's agent key and
its actor, one key per user as OpenAI's guide recommends; a run without
an actor hashes its subject instead, and one with neither its run. A
user's runs and threads with an agent share a cache, so a new
conversation reads the agent's instructions and tools that the user's
last one wrote, and two users never share one, which keeps one user
from probing for another's cached prompts. That isolation costs the
sharing across users: each user's first request writes the agent's
prefix. On models before GPT-5.6 the key routes requests to the same
cache; from GPT-5.6, OpenAI routes on its own and the key scopes cache
accounting. Only `:openai` and `:openrouter` get one. The key is an
unsalted hash, so no raw host id reaches the provider. An in-process run
whose `:context` has no `agent_key` sends none. Anthropic's cache has no
key: an entry serves every request in the workspace with the same
prefix.

**What breaks the prefix**, so the next step writes it again instead of
reading it:

- A tool added mid-run. A skill's `use_skill` adds the skill's tools to
  the tools block, which comes first in the prefix, so the call after a
  load writes everything again, once.
- Not deferred tools. Anthropic keeps tools with `defer_loading` out of
  the prefix and expands the ones a search loads inline in the
  conversation, so tool search leaves the cache alone. A deferred tool
  never carries a breakpoint, which the API refuses.
- A different `output_schema:` or reasoning setting. Both are fixed for
  a run; a thread whose agent changes them between turns writes again.
- Thinking, on older models. Claude Opus 4.5, Sonnet 4.6, Haiku 5.5, and
  later keep earlier turns' thinking blocks; on older models a new user
  message after tool use drops them, and the conversation after them is
  written again. Thinking blocks never carry a breakpoint: the
  automatic one finds the nearest block that can.
- Instructions that change per run (a date, a user's name). They come
  before the conversation, so put what varies in the input instead.

Sources, read 2026-10-30: Anthropic's
[prompt caching](https://platform.claude.com/docs/en/build-with-claude/prompt-caching),
[tool use with prompt caching](https://platform.claude.com/docs/en/agents-and-tools/tool-use/tool-use-with-prompt-caching),
and [tool search](https://platform.claude.com/docs/en/agents-and-tools/tool-use/tool-search-tool);
OpenAI's [prompt caching guide](https://developers.openai.com/api/docs/guides/prompt-caching)
and [Responses API reference](https://developers.openai.com/api/reference/resources/responses/methods/create);
OpenRouter's [prompt caching](https://openrouter.ai/docs/guides/best-practices/prompt-caching);
Amazon Bedrock's [prompt caching](https://docs.aws.amazon.com/bedrock/latest/userguide/prompt-caching.html);
and Vertex AI's [open models](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/maas/use-open-models).

## Prices

Every shipped sheet carries its vendor's list prices, per million
tokens in USD, with the page they were read from and the day
(`prices.source`, `prices.read`): the Claude API's on Anthropic's sheets,
OpenAI's Standard tier on OpenAI's. A call costs what its model's prices
say in this app when the call ends, and that cost is frozen in its
trace entry. An app that pays something else overrides `prices:`: a
negotiated rate, Bedrock and Google Cloud (which price Claude
themselves, regional endpoints 10% higher), OpenAI's Batch or Flex, or
US-only inference. A model the app declares carries its own prices, or
none and costs `nil`, never zero.

```elixir
config :clementine, :models, %{
  "claude-opus-5-5" => [
    prices: [
      currency: "USD",
      input: 3.60,
      output: 18.00,
      cache_read: 0.18,
      cache_write: [five_minutes: 4.50, one_hour: 7.20],
      source: "contract 2026-10",
      read: ~D[2026-10-15]
    ]
  ]
}
```

An override replaces `prices` whole: it names every rate, and a tier
must be restated or cleared explicitly. Overriding a sheet that has one
(the table under "Tiers"), it writes its own `over:`, or `over: nil` if
its rates have no tier; leaving `over:` out fails boot, since every long
call would otherwise pay the base rates. `Clementine.Models.get!(id).prices`
shows what a model is priced at; to price usage at them, take them for
the call's TTL with `Clementine.LLM.Pricing.of/2`.

| Key | Meaning |
|---|---|
| `currency` | An ISO 4217 code, `"USD"`. Every priced model, shipped and the app's, names the same one, so costs add up: an app that pays in another prices every model it runs in it, and sets `prices: nil` on the rest. |
| `input` | Uncached input. |
| `output` | Output, reasoning included. |
| `cache_read` | Input read from the provider's prompt cache. The sheet's own rate: 0.025x input on Fable and Mythos 5.1, 0.05x on Opus and Sonnet 5.5 and GPT-6.1 Terra and Sol, 0.1x on most others. Never derive it from `input`. |
| `cache_write` | Input written to it: one rate, or a rate per cache TTL. |
| `over` | A tier: `prompt_tokens`, and the four rates a call whose prompt is over it pays (below). |
| `source`, `read` | Where the numbers came from, and when (optional on an override). |

- **The unit.** Every rate is in `currency` per million tokens, as price
  pages state it, to six decimal places at most; integers and floats both
  work.
- **All four rates, or none.** A missing one fails boot, naming the
  model: a call charged for only some of its tokens is an undercount
  nobody would see. Write `0` for what the provider does not charge (a
  server you host), and the input rate where it bills a cache write as
  plain input (OpenAI before GPT-5.6).
- **Cache writes by TTL.** Where a provider charges more to keep a cache
  entry longer, `cache_write` has a rate per TTL, as the price page lists
  them, and the TTL the call writes with picks one: the agent's `cache:`
  TTL (see "Prompt caching" above), or with caching off the model's
  shortest, which is what a write the provider makes on its own lives
  for.

  The TTLs are the model's sheet's on its platform (`cache.ttls`):
  `:five_minutes` and `:one_hour` on Claude, `:thirty_minutes` and
  `:twelve_hours` on OpenAI's GPT-5.6 and later; a model that offers
  none takes one rate.

  A per-TTL `cache_write` an app writes without the rate for an agent's
  TTL, or naming a TTL the model does not offer, fails the build and
  boot. Prices are the model's and caching the agent's, so an agent with
  `cache: false` runs on a model priced per TTL, and writes its provider
  reports anyway are priced at the shortest TTL the model offers and its
  prices name.

### Tiers

Some models bill more once a prompt is over a length. `over:` holds that
second set of rates:

```elixir
# Claude Haiku 5.5's prices, as its sheet states them.
[
  prices: [
    currency: "USD", input: 0.10, output: 0.50, cache_read: 0.01,
    cache_write: [five_minutes: 0.125, one_hour: 0.20],
    over: [prompt_tokens: 100_000, input: 0.50, output: 2.50, cache_read: 0.05,
           cache_write: [five_minutes: 0.625, one_hour: 1.00]],
    source: "https://platform.claude.com/docs/en/about-claude/pricing", read: ~D[2026-11-01]
  ]
]
```

A call whose prompt is over `prompt_tokens` pays the tier's rates for
every token it burned, output included; one at the line or under pays
the base rates. Its prompt is every input token it sent, cache reads and
writes included (`usage.input_tokens`), which is how both vendors count
it: Anthropic's "prompt length counts all of its input tokens, including
cache reads and cache writes", and OpenAI's `input_tokens` holds the
cached ones. Each call is priced on its own, so a run's summed usage is
not a call's: price each call, as the trace and telemetry do, and sum
the costs.

The tiers the shipped sheets carry, read 2026-11-01:

| Model | Over | The tier |
|---|---|---|
| `claude-haiku-5-5` | 100,000 prompt tokens | 5x every rate |
| `gpt-6.1-terra`, `gpt-6.1-sol`, `gpt-6-sol`, `gpt-6-luna`, `gpt-6-astra`, `gpt-5.6-sol`, `gpt-5.6-terra`, `gpt-5.6-luna`, `gpt-5.5`, `gpt-5.5-pro`, `gpt-5.4`, `gpt-5.4-pro` | 272,000 input tokens | 2x input, cache reads, and writes; 1.5x output |

Every other Claude 4.6 and later model bills its whole 1M window at one
rate, the older Claude models have 200,000-token windows, and OpenAI
lists no long rates for GPT-5.4 mini and nano, GPT-5.2, GPT-5.1, the
GPT-5 models, or GPT-4.1 and its mini.

Two shipped prices come with a caveat:

- **GPT-5.6 Sol's are promotional.** OpenAI's pricing page holds $4/$20
  "at least through November 21, 2026" and gives no regular price
  (GPT-5.5 lists $5/$30). After that date, re-read the page, or override
  `prices:` with what the app is billed.
- **Claude Mythos Preview's** input and output rates ($25/$125) are on
  its own page (anthropic.com/glasswing), for after the research
  preview. Its cache rates are the pricing page's multipliers for every
  model it names no other rate for: 1.25x input for a 5-minute write,
  2x for an hour, 0.1x for a hit.

### How a call is priced

`input_tokens` counts every input token, cached or not, and the cache
reads and writes are parts of it (`Clementine.Usage`). A call costs its
uncached input (`input_tokens` less both cache counts) at `input`, its
cache reads at `cache_read`, its cache writes at `cache_write`, and its
output at `output`, each the tier's when its prompt is over the line,
summed exactly and rounded once, half up, to the micro-unit. A cost is a
`%Clementine.Cost{currency: "USD", micros: 1_284}`: integer millionths of
the currency, here $0.001284.

### Where costs show

- Each trace `:model_call` entry records the model's vendor
  (`"provider"`), where it ran (`"platform"`), its id (`"model"`), the
  TTL its writes were priced at (`"cache_ttl"`), and its cost (`"cost"`),
  frozen when the call ended, at the prices the model had then. A price
  you change applies to calls from then on and never reprices history.
  On the runtime these are columns of `agent_run_trace` of their own
  (`provider`, `platform`, `model`, `cache_ttl`, `cost_micros`,
  `currency`, and the token counts beside them), so a warehouse keeps
  them without the conversation (`Clementine.Migration`, "What a
  warehouse may keep").
- `Clementine.Runs.cost(run_id)` sums a run's own calls;
  `Clementine.Runs.cost(run_id, children: true)` adds every run below it
  (its delegates, a loop's turns and theirs);
  `Clementine.Runs.subject_cost(subject)` totals every run on a subject.
  Each is `nil` when any call in it ran unpriced, and when a run's
  `usage` holds a call its trace does not: the heartbeat counts a call
  as it ends, and the trace writes it at the next iteration boundary, so
  a run whose node died in between, or a live run until its boundary,
  has no cost to state rather than a short one.
- The cost lives in the trace and goes with it: after
  `Clementine.Runs.purge/1`, a run's and its subject's cost is `nil`. To
  keep spend past a purge, copy `Clementine.Runs.cost(run.id)` into your
  own table from `run_finished/2`, which sees the run's whole trace.
- `[:clementine, :llm, :usage]` carries every metered call's
  `cost_micros` when it is priced, with `currency` in its metadata,
  however the call ended (`outcome`: `stop`, `aborted`, or `error`);
  `:stop`, and `:exception` for a call a provider error ended, carry it
  too. `Clementine.Telemetry.metrics/0` sums it by agent, provider,
  platform, model, outcome, and currency as
  `clementine_llm_cost_micros_total`.
- `Clementine.Cost.of(usage, model_id, platform: ..., cache_ttl: ...)`
  prices one call's usage at today's prices: a trace entry's, to reprice
  it, with the platform and TTL the entry records (both default to the
  model's: its default platform and its shortest TTL).

**What the rates do not cover.** A price that depends on more than the
call's tokens and prompt length is not modeled, and the cost is the
list rate: Anthropic's US-only inference (`inference_geo`, 1.1x) and fast
mode, OpenAI's Batch, Flex, fast mode, and regional processing, regional
pricing on Bedrock and Google Cloud (price the model at its region's
rates), per-use server tool fees such as web search, and OpenRouter's
routing: it serves one model id from whichever of its upstream providers
it picks, at that provider's price, and reports what it charged in the
response's `usage.cost`, which Clementine does not read. Price an
OpenRouter model at the rate you expect to pay. OpenAI's GPT-5.5 page
says its long rates apply "for the full session"; Clementine applies
them to each request over the line, as the GPT-6 pages say.

## Adding a whole new provider

Only needed for a genuinely new wire dialect: check first whether the
provider is another OpenAI-compatible endpoint, which a declaration on
`:openai_compatible` already covers, with no code. Otherwise:

1. Implement `Clementine.LLM.ClientBehaviour` (`call/5`, `stream/5`) in
   `lib/clementine/llm/`, streaming through `Clementine.LLM.ProviderStream`
   with a parser that emits the shared event tuples, and resolving each
   request's choices with `Clementine.LLM.Policy.resolve!/2`.
2. Add the platform to `Clementine.Model`'s platforms and to
   `Clementine.Platform` (its config keys, endpoint, credential header,
   and the wire each vendor takes there), and map the wire to the client
   in `Clementine.LLM.Router`.
3. Translate the policy to its wire in `Clementine.LLM.Reasoning`, and
   give its own options a schema in `Clementine.LLM.Policy`.
4. Normalize the provider's usage into `Clementine.Usage`'s keys
   (`Clementine.LLM.ProviderUsage`): `input_tokens` counts cache reads
   and writes, and `cache_read_tokens` and `cache_write_tokens` are
   parts of it. Send what the provider needs for caching, and say what
   it does in the "Prompt caching" table above.
5. Mirror the Bypass test pattern in `test/clementine/llm/`: request-body
   assertions, streaming, and failure paths.

A new Anthropic or OpenAI model is a sheet in
`Clementine.Models.Anthropic` or `Clementine.Models.OpenAI`, every fact
read from the vendor's page, with the page and the date. Never infer a
fact from an id: a fact in a regex has no source and no date.
