defmodule Clementine.Models.Anthropic do
  @moduledoc """
  The fact sheets of Anthropic's models (`Clementine.Model`), read from
  Anthropic's documentation on 2026-12-06.

  Each sheet names the page it was read from. The facts across sheets
  come from these pages, all read that day:

  - [Models overview](https://platform.claude.com/docs/en/models/overview)
    and each model's own page: ids, platform ids, context, output,
    release dates.
  - [Model deprecations](https://platform.claude.com/docs/en/about-claude/model-deprecations):
    lifecycle status and dates, replacements.
  - [Extended thinking](https://platform.claude.com/docs/en/build-with-claude/thinking)
    and [Effort](https://platform.claude.com/docs/en/build-with-claude/effort):
    thinking defaults and types, effort levels and defaults, display
    defaults, rejected parameters.
  - [Preserved thinking](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking)
    and [Mid-conversation system messages](https://platform.claude.com/docs/en/build-with-claude/mid-conversation-system-messages):
    which models bind their thinking and take system messages in place.
  - [Prompt caching](https://platform.claude.com/docs/en/build-with-claude/prompt-caching):
    minimum prefixes and TTLs.
  - [Pricing](https://platform.claude.com/docs/en/about-claude/pricing):
    list prices on the Claude API, and the one tier ("Long context
    pricing": Haiku 5.5 over 100,000 prompt tokens; every other 4.6 and
    later model bills its whole window at one rate, and the older ones
    have 200,000-token windows). Bedrock and Google Cloud price
    themselves, regional endpoints 10% higher; an app on them overrides
    `prices`. Mythos Preview's input and output rates are on its own
    page (anthropic.com/glasswing), and its cache rates are this page's
    multipliers for every model it names no other rate for.
  - [Tool search](https://platform.claude.com/docs/en/agents-and-tools/tool-use/tool-search-tool)
    and [Structured outputs](https://platform.claude.com/docs/en/build-with-claude/structured-outputs):
    which models have them.

  - [Claude in Amazon Bedrock](https://platform.claude.com/docs/en/build-with-claude/claude-in-amazon-bedrock)
    and its [legacy page](https://platform.claude.com/docs/en/build-with-claude/claude-on-amazon-bedrock-legacy),
    [Google managed](https://platform.claude.com/docs/en/build-with-claude/claude-models-on-google-cloud/google-managed),
    [Microsoft Foundry](https://platform.claude.com/docs/en/build-with-claude/claude-in-microsoft-foundry),
    and [Claude Platform on AWS](https://platform.claude.com/docs/en/build-with-claude/claude-platform-on-aws):
    which platforms serve each model, under which id.

  `line` is the model's family as its name and Anthropic's Models API
  give it. Bedrock and Google Cloud set their own retirement dates
  (`lifecycle: :partner` on those platforms); Foundry and Claude
  Platform on AWS follow Anthropic's.

  The platform ids follow one scheme, the endpoint each platform's
  Messages client sends to:

  - `bedrock:` is Bedrock's Messages endpoint (`bedrock-mantle`), whose
    ids are `anthropic.<id>`. A model Bedrock serves only through
    InvokeModel (Opus 4.6, Sonnet 4.6, the 4.5 snapshots, and older,
    with `-v1:0` ids behind an inference profile) has no `bedrock:`
    entry, since Clementine sends Claude to Bedrock's Messages endpoint
    only (`Clementine.Platform`).
  - `vertex:` takes the dateless id from the 4.6 generation on and
    `<alias>@<date>` before it.
  - `foundry:` takes the id as its default deployment name.

  What a platform never takes on any model is the platform's
  (`Clementine.Platform.withheld/1`), not a sheet's. That function
  follows the 2026-11-01 page: no mid-conversation system messages on
  Foundry, and no tool defined inside one on Bedrock, Vertex, or
  Foundry. The 2026-12-06 page adds Foundry to both (Bedrock and Google
  managed still take tool changes by reference only), which
  `withheld/1` does not yet reflect (OPS-308).
  - `claude_on_aws:` takes the Claude API's id.

  A retired id keeps a stub sheet (`lifecycle: [status: :retired]`) so
  naming it fails with the replacement Anthropic names.
  """

  @read ~D[2026-12-06]
  @models "https://platform.claude.com/docs/en/models"
  @pricing "https://platform.claude.com/docs/en/about-claude/pricing"
  @deprecations "https://platform.claude.com/docs/en/about-claude/model-deprecations"
  @glasswing "https://anthropic.com/glasswing"

  @efforts [:low, :medium, :high, :xhigh, :max]
  @ttls [:five_minutes, :one_hour]

  # From Claude 5.1 on: sampling, prefill, a forced tool_choice, and
  # budget_tokens are all refused.
  @rejects_5_1 [:temperature, :top_p, :top_k, :prefill, :forced_tool_choice, :budget_tokens]
  # Claude 4.7 and later before 5.1, and Haiku 5.5, which takes a forced
  # tool_choice (the forced call skips thinking).
  @rejects_4_7 [:temperature, :top_p, :top_k, :prefill, :budget_tokens]

  @features [tool_search: true, structured_outputs: true]

  # Mid-conversation system messages, and the tools a skill's load adds
  # defined inside one (`inline-tools-2026-09-15`).
  @mid_conversation [mid_conversation_system: true, inline_tools: true]

  # Anthropic's retired ids, with the dates and replacement the
  # deprecations page gives.
  @retired [
    {"claude-sonnet-4-5-20250929", "Claude Sonnet 4.5", :sonnet, ~D[2026-09-30], ~D[2026-11-30],
     "claude-sonnet-5-5"},
    {"claude-sonnet-4-5", "Claude Sonnet 4.5", :sonnet, ~D[2026-09-30], ~D[2026-11-30],
     "claude-sonnet-5-5"},
    {"claude-opus-4-1-20250805", "Claude Opus 4.1", :opus, ~D[2026-06-05], ~D[2026-08-05],
     "claude-opus-4-8"},
    {"claude-opus-4-20250514", "Claude Opus 4", :opus, ~D[2026-04-14], ~D[2026-06-15],
     "claude-opus-4-8"},
    {"claude-sonnet-4-20250514", "Claude Sonnet 4", :sonnet, ~D[2026-04-14], ~D[2026-06-15],
     "claude-sonnet-5-5"},
    {"claude-3-7-sonnet-20250219", "Claude Sonnet 3.7", :sonnet, ~D[2025-10-28], ~D[2026-02-19],
     "claude-sonnet-5-5"},
    {"claude-3-5-haiku-20241022", "Claude Haiku 3.5", :haiku, ~D[2025-12-19], ~D[2026-02-19],
     "claude-haiku-4-5-20251001"},
    {"claude-3-haiku-20240307", "Claude Haiku 3", :haiku, ~D[2026-02-19], ~D[2026-04-20],
     "claude-haiku-4-5-20251001"},
    {"claude-3-5-sonnet-20241022", "Claude Sonnet 3.5", :sonnet, ~D[2025-08-13], ~D[2025-10-28],
     "claude-sonnet-5-5"},
    {"claude-3-5-sonnet-20240620", "Claude Sonnet 3.5", :sonnet, ~D[2025-08-13], ~D[2025-10-28],
     "claude-sonnet-5-5"},
    {"claude-3-opus-20240229", "Claude Opus 3", :opus, ~D[2025-06-30], ~D[2026-01-05],
     "claude-opus-4-8"},
    {"claude-3-sonnet-20240229", "Claude Sonnet 3", :sonnet, ~D[2025-01-21], ~D[2025-07-21],
     "claude-sonnet-5-5"},
    {"claude-2.1", "Claude 2.1", nil, ~D[2025-01-21], ~D[2025-07-21], "claude-opus-4-8"},
    {"claude-2.0", "Claude 2.0", nil, ~D[2025-01-21], ~D[2025-07-21], "claude-opus-4-8"}
  ]
  # The retired models the pricing page still lists, which Bedrock and
  # Google Cloud may still serve: input, output, cache hits, and 5-minute
  # and 1-hour writes. The older ones it no longer prices.
  @retired_prices %{
    "claude-sonnet-4-5-20250929" => {3, 15, 0.30, 3.75, 6},
    "claude-sonnet-4-5" => {3, 15, 0.30, 3.75, 6},
    "claude-opus-4-1-20250805" => {15, 75, 1.50, 18.75, 30},
    "claude-opus-4-20250514" => {15, 75, 1.50, 18.75, 30},
    "claude-sonnet-4-20250514" => {3, 15, 0.30, 3.75, 6},
    "claude-3-5-haiku-20241022" => {0.80, 4, 0.08, 1, 1.60}
  }

  @retired_1 ["claude-1.0", "claude-1.1", "claude-1.2", "claude-1.3"] ++
               ["claude-instant-1.0", "claude-instant-1.1", "claude-instant-1.2"]

  @doc false
  # The sheets in keyword form, newest first within each line.
  @spec sheets() :: [keyword()]
  def sheets do
    # Over 100,000 prompt tokens, cache reads and writes counted, the
    # whole request pays the tier.
    ([
       [
         id: "claude-fable-5-2",
         vendor: :anthropic,
         line: :fable,
         display_name: "Claude Fable 5.2",
         released_on: ~D[2026-11-09],
         lifecycle: [status: :active, retires_not_before: ~D[2027-11-09]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: binding_thinking([:adaptive], :high),
         rejects: @rejects_5_1,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(8, 40, 0.20, 10, 16),
         platforms: runtime_only(platforms("claude-fable-5-2")),
         source: "#{@models}/fable-5-2/overview"
       ],
       [
         id: "claude-mythos-5-2",
         vendor: :anthropic,
         line: :mythos,
         display_name: "Claude Mythos 5.2",
         released_on: ~D[2026-11-09],
         lifecycle: [status: :active, retires_not_before: ~D[2027-11-09]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: binding_thinking([:adaptive], :high),
         rejects: @rejects_5_1,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(8, 40, 0.20, 10, 16),
         platforms: runtime_only(verified_platforms("claude-mythos-5-2")),
         source: "#{@models}/mythos-5-2/overview"
       ],
       [
         id: "claude-fable-5-1",
         vendor: :anthropic,
         line: :fable,
         display_name: "Claude Fable 5.1",
         released_on: ~D[2026-09-01],
         lifecycle: [status: :active, retires_not_before: ~D[2027-09-01]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: binding_thinking([:adaptive], :high),
         rejects: @rejects_5_1,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(10, 50, 0.25, 12.50, 20),
         platforms: platforms("claude-fable-5-1"),
         source: "#{@models}/fable-5-1/overview"
       ],
       [
         id: "claude-mythos-5-1",
         vendor: :anthropic,
         line: :mythos,
         display_name: "Claude Mythos 5.1",
         released_on: ~D[2026-09-01],
         lifecycle: [status: :active, retires_not_before: ~D[2027-09-01]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: binding_thinking([:adaptive], :high),
         rejects: @rejects_5_1,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(10, 50, 0.25, 12.50, 20),
         platforms: verified_platforms("claude-mythos-5-1"),
         source: "#{@models}/mythos-5-1/overview"
       ],
       [
         id: "claude-opus-5-5",
         vendor: :anthropic,
         line: :opus,
         display_name: "Claude Opus 5.5",
         released_on: ~D[2026-09-22],
         lifecycle: [status: :active, retires_not_before: ~D[2027-09-22]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: binding_thinking([:adaptive], :medium),
         rejects: @rejects_5_1,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(4, 20, 0.20, 5, 8),
         platforms: platforms("claude-opus-5-5"),
         source: "#{@models}/opus-5-5/overview"
       ],
       [
         id: "claude-sonnet-5-5",
         vendor: :anthropic,
         line: :sonnet,
         display_name: "Claude Sonnet 5.5",
         released_on: ~D[2026-09-28],
         lifecycle: [status: :active, retires_not_before: ~D[2027-09-28]],
         context: 1_000_000,
         max_output: 128_000,
         thinking:
           binding_thinking([:adaptive, :between_tools], :high,
             max_effort: [between_tools: :high]
           ),
         rejects: @rejects_5_1,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(2, 10, 0.10, 2.50, 4),
         platforms: platforms("claude-sonnet-5-5"),
         source: "#{@models}/sonnet-5-5/overview"
       ],
       [
         id: "claude-haiku-5-5",
         vendor: :anthropic,
         line: :haiku,
         display_name: "Claude Haiku 5.5",
         released_on: ~D[2026-10-07],
         lifecycle: [status: :active, retires_not_before: ~D[2027-10-07]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: binding_thinking([:adaptive, :off], :medium, max_effort: [off: :high]),
         rejects: @rejects_4_7,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices:
           prices(0.10, 0.50, 0.01, 0.125, 0.20,
             over: [
               prompt_tokens: 100_000,
               input: 0.50,
               output: 2.50,
               cache_read: 0.05,
               cache_write: [five_minutes: 0.625, one_hour: 1.00]
             ]
           ),
         platforms: platforms("claude-haiku-5-5"),
         source: "#{@models}/haiku-5-5/overview"
       ],
       [
         id: "claude-opus-5",
         vendor: :anthropic,
         line: :opus,
         display_name: "Claude Opus 5",
         released_on: ~D[2026-07-24],
         lifecycle: [status: :active, retires_not_before: ~D[2027-07-24]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: thinking(:adaptive, [:adaptive, :off], max_effort: [off: :high]),
         rejects: @rejects_4_7,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(5, 25, 0.50, 6.25, 10),
         platforms: platforms("claude-opus-5"),
         source: "#{@models}/opus-5/overview"
       ],
       [
         id: "claude-sonnet-5",
         vendor: :anthropic,
         line: :sonnet,
         display_name: "Claude Sonnet 5",
         released_on: ~D[2026-06-30],
         lifecycle: [status: :active, retires_not_before: ~D[2027-06-30]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: thinking(:adaptive, [:adaptive, :off]),
         rejects: @rejects_4_7,
         features: [mid_conversation_system: false] ++ @features,
         cache: [min_prefix: 1024, ttls: @ttls],
         prices: prices(2, 10, 0.20, 2.50, 4),
         platforms: platforms("claude-sonnet-5"),
         source: "#{@models}/sonnet-5/overview"
       ],
       [
         id: "claude-fable-5",
         vendor: :anthropic,
         line: :fable,
         display_name: "Claude Fable 5",
         released_on: ~D[2026-06-09],
         lifecycle: [status: :active, retires_not_before: ~D[2027-06-09]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: thinking(:adaptive, [:adaptive]),
         rejects: @rejects_4_7,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(10, 50, 1, 12.50, 20),
         platforms: platforms("claude-fable-5"),
         source: "#{@models}/fable-5/overview"
       ],
       [
         id: "claude-mythos-5",
         vendor: :anthropic,
         line: :mythos,
         display_name: "Claude Mythos 5",
         released_on: ~D[2026-06-09],
         lifecycle: [status: :active, retires_not_before: ~D[2027-06-09]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: thinking(:adaptive, [:adaptive]),
         rejects: @rejects_4_7,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 512, ttls: @ttls],
         prices: prices(10, 50, 1, 12.50, 20),
         platforms: verified_platforms("claude-mythos-5"),
         source: "#{@models}/mythos-5/overview"
       ],
       mythos_preview(),
       [
         id: "claude-opus-4-8",
         vendor: :anthropic,
         line: :opus,
         display_name: "Claude Opus 4.8",
         released_on: ~D[2026-05-28],
         lifecycle: [status: :active, retires_not_before: ~D[2027-05-28]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: thinking(:off, [:adaptive, :off]),
         rejects: @rejects_4_7,
         features: @mid_conversation ++ @features,
         cache: [min_prefix: 1024, ttls: @ttls],
         prices: prices(5, 25, 0.50, 6.25, 10),
         platforms: platforms("claude-opus-4-8"),
         source: "#{@models}/opus-4-8/overview"
       ],
       [
         id: "claude-opus-4-7",
         vendor: :anthropic,
         line: :opus,
         display_name: "Claude Opus 4.7",
         released_on: ~D[2026-04-16],
         lifecycle: [status: :active, retires_not_before: ~D[2027-04-16]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: thinking(:off, [:adaptive, :off]),
         rejects: @rejects_4_7,
         features: [mid_conversation_system: false] ++ @features,
         cache: [min_prefix: 2048, ttls: @ttls],
         prices: prices(5, 25, 0.50, 6.25, 10),
         platforms: platforms("claude-opus-4-7"),
         source: "#{@models}/opus-4-7/overview"
       ],
       [
         id: "claude-opus-4-6",
         vendor: :anthropic,
         line: :opus,
         display_name: "Claude Opus 4.6",
         released_on: ~D[2026-02-05],
         lifecycle: [status: :active, retires_not_before: ~D[2027-02-05]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: thinking_4_6(),
         rejects: [:prefill],
         features: @features,
         cache: [min_prefix: 4096, ttls: @ttls],
         prices: prices(5, 25, 0.50, 6.25, 10),
         platforms: [
           anthropic: [],
           vertex: [lifecycle: :partner],
           foundry: [],
           claude_on_aws: []
         ],
         source: "#{@models}/opus-4-6/overview"
       ],
       [
         id: "claude-sonnet-4-6",
         vendor: :anthropic,
         line: :sonnet,
         display_name: "Claude Sonnet 4.6",
         released_on: ~D[2026-02-17],
         lifecycle: [status: :active, retires_not_before: ~D[2027-02-17]],
         context: 1_000_000,
         max_output: 128_000,
         thinking: thinking_4_6(),
         rejects: [:prefill],
         features: @features,
         cache: [min_prefix: 1024, ttls: @ttls],
         prices: prices(3, 15, 0.30, 3.75, 6),
         platforms: [
           anthropic: [],
           vertex: [lifecycle: :partner],
           foundry: [],
           claude_on_aws: []
         ],
         source: "#{@models}/sonnet-4-6/overview"
       ]
     ] ++
       dated(
         [
           id: "claude-opus-4-5",
           vendor: :anthropic,
           line: :opus,
           display_name: "Claude Opus 4.5",
           released_on: ~D[2025-11-24],
           lifecycle: [
             status: :deprecated,
             deprecated_on: ~D[2026-11-23],
             retires_on: ~D[2027-01-22],
             replacement: "claude-opus-5-5"
           ],
           context: 200_000,
           max_output: 64_000,
           thinking: thinking_4_5([:low, :medium, :high], :high),
           features: @features,
           cache: [min_prefix: 4096, ttls: @ttls],
           prices: prices(5, 25, 0.50, 6.25, 10),
           source: "#{@models}/opus-4-5/overview"
         ],
         "20251101"
       ) ++
       dated(
         [
           id: "claude-haiku-4-5",
           vendor: :anthropic,
           line: :haiku,
           display_name: "Claude Haiku 4.5",
           released_on: ~D[2025-10-15],
           lifecycle: [status: :active, retires_not_before: ~D[2026-10-15]],
           context: 200_000,
           max_output: 64_000,
           thinking: thinking_4_5([], nil),
           features: @features,
           cache: [min_prefix: 4096, ttls: @ttls],
           prices: prices(1, 5, 0.10, 1.25, 2),
           source: "#{@models}/haiku-4-5/overview"
         ],
         "20251001",
         # Bedrock's Messages endpoint serves the alias only; the
         # snapshot is InvokeModel's.
         alias: [bedrock: [id: "anthropic.claude-haiku-4-5", lifecycle: :partner]]
       ) ++
       Enum.map(@retired, &retired/1) ++
       Enum.map(
         @retired_1,
         &retired({&1, nil, nil, ~D[2024-09-04], ~D[2024-11-06], "claude-haiku-4-5-20251001"})
       ))
    |> Enum.map(&Keyword.put(&1, :read, @read))
  end

  # An invitation-only research preview with no model page; the
  # deprecations page sets no retirement date and names no replacement.
  # Its system-message support is in that page's table but not its
  # prose, so skill loads fold here. Bedrock's Messages endpoint no
  # longer lists it (2026-12-06), and Google managed and Foundry offer it
  # to invited customers under no published id, so it has none of them.
  defp mythos_preview do
    [
      id: "claude-mythos-preview",
      vendor: :anthropic,
      line: :mythos,
      display_name: "Claude Mythos Preview",
      released_on: ~D[2026-04-07],
      lifecycle: [status: :deprecated, deprecated_on: ~D[2026-06-09]],
      context: 1_000_000,
      max_output: 128_000,
      thinking: thinking(:adaptive, [:adaptive, :enabled], efforts: [:low, :medium, :high, :max]),
      rejects: [:temperature, :top_p, :top_k, :prefill],
      features: [mid_conversation_system: false] ++ @features,
      cache: [min_prefix: 2048, ttls: @ttls],
      # Input and output are its own page's, the rates after the research
      # preview. Its cache rates are the pricing page's multipliers for
      # "all other models": 1.25x input for a 5-minute write, 2x for an
      # hour, 0.1x for a hit.
      prices: Keyword.put(prices(25, 125, 2.50, 31.25, 50), :source, @glasswing),
      platforms: [anthropic: []],
      source: @deprecations
    ]
  end

  # The Mythos models, for verified customers: not on Claude Platform on
  # AWS.
  defp verified_platforms(id), do: Keyword.delete(platforms(id), :claude_on_aws)

  # Fable and Mythos 5.2 are on Bedrock's InvokeModel endpoint only
  # (`global.anthropic.<id>` inference profiles), which Clementine does
  # not send to.
  defp runtime_only(platforms), do: Keyword.delete(platforms, :bedrock)

  # Opus 4.7 on: dateless ids everywhere, `anthropic.<id>` on Bedrock's
  # Messages endpoint.
  defp platforms(id) do
    [
      anthropic: [],
      bedrock: [id: "anthropic." <> id, lifecycle: :partner],
      vertex: [lifecycle: :partner],
      foundry: [],
      claude_on_aws: []
    ]
  end

  # A stub for an id Anthropic retired: naming it fails with the
  # replacement. Bedrock and Google Cloud may still serve some, on their
  # own schedules, through endpoints Clementine does not send to.
  defp retired({id, display_name, line, deprecated_on, retired_on, replacement}) do
    [
      id: id,
      vendor: :anthropic,
      line: line,
      display_name: display_name,
      lifecycle: [
        status: :retired,
        deprecated_on: deprecated_on,
        retires_on: retired_on,
        replacement: replacement
      ],
      platforms: [anthropic: []],
      source: @deprecations
    ] ++ retired_prices(id)
  end

  defp retired_prices(id) do
    case @retired_prices do
      %{^id => {input, output, cache_read, five_minutes, one_hour}} ->
        [cache: [ttls: @ttls], prices: prices(input, output, cache_read, five_minutes, one_hour)]

      _unlisted ->
        []
    end
  end

  # List prices in USD per million tokens, as the pricing page states
  # them: base input, output, cache hits and refreshes, and 5-minute and
  # 1-hour cache writes. Each model's cache-hit rate is its own (0.025x
  # input on Fable and Mythos 5.1 and 5.2, 0.05x on Opus and Sonnet 5.5,
  # 0.1x on the rest), never derived from its input rate.
  defp prices(input, output, cache_read, five_minutes, one_hour, extra \\ []) do
    [
      currency: "USD",
      input: input,
      output: output,
      cache_read: cache_read,
      cache_write: [five_minutes: five_minutes, one_hour: one_hour],
      source: @pricing,
      read: @read
    ] ++ extra
  end

  defp thinking(default, types, opts \\ []) do
    [
      default: default,
      types: types,
      efforts: @efforts,
      default_effort: :high,
      binding: :none,
      display: :omitted
    ]
    |> Keyword.merge(opts)
  end

  defp binding_thinking(types, default_effort, opts \\ []) do
    thinking(:adaptive, types, [default_effort: default_effort, binding: :prefix] ++ opts)
  end

  defp thinking_4_6 do
    [
      default: :off,
      types: [:adaptive, :enabled, :off],
      efforts: [:low, :medium, :high, :max],
      default_effort: :high,
      binding: :none,
      display: :summarized
    ]
  end

  defp thinking_4_5(efforts, default_effort) do
    [
      default: :off,
      types: [:enabled, :off],
      efforts: efforts,
      default_effort: default_effort,
      binding: :none,
      display: :summarized
    ]
  end

  # A model before the 4.6 generation goes by a dateless alias and a
  # dated snapshot: two ids, one set of facts. Vertex takes
  # `<alias>@<date>`; Foundry and Claude Platform on AWS take the alias.
  # `alias:` names platforms that serve the alias only.
  defp dated(sheet, date, opts \\ []) do
    alias_id = Keyword.fetch!(sheet, :id)
    snapshot = "#{alias_id}-#{date}"

    platforms = [
      anthropic: [],
      vertex: [id: "#{alias_id}@#{date}", lifecycle: :partner],
      foundry: [id: alias_id],
      claude_on_aws: [id: alias_id]
    ]

    [
      Keyword.put(sheet, :platforms, platforms ++ Keyword.get(opts, :alias, [])),
      sheet
      |> Keyword.put(:id, snapshot)
      |> Keyword.put(:platforms, platforms)
    ]
  end
end
