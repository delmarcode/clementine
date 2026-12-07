if Code.ensure_loaded?(Ecto.Migration) do
  defmodule Clementine.Migration do
    # Every column of every table at the current version, by what a
    # warehouse may do with it: a fact it may keep, or content it leaves
    # out, with what the column holds. The moduledoc's "What a warehouse
    # may keep", content_columns/0, and fact_columns/0 are built from it,
    # and test/clementine/runs/migration_test.exs holds it to the schema,
    # so a version that adds a column classifies it here.
    @columns [
      agent_runs: [
        id: :fact,
        agent_key: :fact,
        subject_type: :fact,
        subject_id: :fact,
        input: {:content, "the prompt, or a loop's args"},
        result: {:content, "a completed run's output, or the steps a loop child kept"},
        oban_job_id: :fact,
        metadata: {:content, "the app's, stored as given"},
        inserted_at: :fact,
        updated_at: :fact,
        kind: :fact,
        status: :fact,
        lease_epoch: :fact,
        executor_id: :fact,
        heartbeat_at: :fact,
        deadline: :fact,
        queued_at: :fact,
        cancel: {:content, "a cancel's reason, whose detail can quote the app's error"},
        suspension: {:content, "the checkpoint, which holds the conversation"},
        resume: {:content, "what a resume carried: an approver's meta, delegates' answers"},
        effects: :fact,
        usage: :fact,
        error:
          {:content, "an error's message and raw term, which can quote a provider or a tool"},
        interrupt: :fact,
        finished_at: :fact,
        actor_type: :fact,
        actor_id: :fact,
        turn: :fact,
        loop_policy: {:content, "the app's policy map, stored as given"},
        envelope: {:content, "a loop controller's state, a thread's waiting messages included"},
        state_version: :fact,
        parent_id: :fact,
        tag_kind: :fact,
        tag_id: :fact
      ],
      agent_run_inbox: [
        id: :fact,
        run_id: :fact,
        kind: :fact,
        payload: {:content, "a message sent to a loop, or a child's output"},
        dedup_key:
          {:content, "the app's key for a message: an email's Message-ID names its host"},
        attempts: :fact,
        inserted_at: :fact,
        dead_at: :fact,
        dead_reason: :fact
      ],
      agent_run_trace: [
        id: :fact,
        run_id: :fact,
        epoch: :fact,
        seq: :fact,
        kind: :fact,
        payload: {:content, "the system prompt, the model's text, tools' arguments and results"},
        inserted_at: :fact,
        # A counter the engine keeps.
        iteration: :fact,
        # The provider's id for a tool call; a delegate child's tag_id.
        tool_use_id: :fact,
        # The model's vendor.
        provider: :fact,
        model: :fact,
        # A hash, though over content: see "What a warehouse may keep".
        agent_fingerprint: :fact,
        input_tokens: :fact,
        output_tokens: :fact,
        cache_read_tokens: :fact,
        cache_write_tokens: :fact,
        cost_micros: :fact,
        currency: :fact,
        duration_ms: :fact,
        stop_reason: :fact,
        # Only a name the agent offers; the model's own stays in payload.
        tool_name: :fact,
        is_error: :fact,
        killed: :fact,
        approval_verdict: :fact,
        policy_verdict: :fact,
        # A boolean; the failure's text stays in payload.
        policy_failed: :fact,
        # A skill the agent offered and the model loaded, by the name the
        # app gave it.
        skill_name: :fact,
        # An agent key the delegate call started, one of the agent's
        # delegates.
        delegate_key: :fact,
        # Where the model's requests went: a platform's name, fixed in code.
        platform: :fact,
        # The cache TTL a call's writes were priced at, an enum.
        cache_ttl: :fact
      ]
    ]

    @content_columns for {table, columns} <- @columns,
                         do: {table, for({column, {:content, _}} <- columns, do: column)}

    @fact_columns for {table, columns} <- @columns,
                      do: {table, for({column, :fact} <- columns, do: column)}

    @content_doc Enum.map_join(@columns, "\n", fn {table, columns} ->
                   content = for {column, {:content, holds}} <- columns, do: {"#{column}", holds}
                   width = content |> Enum.map(&String.length(elem(&1, 0))) |> Enum.max()

                   rows =
                     for {column, holds} <- content,
                         do: "      #{String.pad_trailing(column, width)}  #{holds}"

                   Enum.join(["    #{table}" | rows], "\n")
                 end)

    @fact_doc Enum.map_join(@fact_columns, "\n", fn {table, columns} ->
                "  - `#{table}`: " <> Enum.map_join(columns, ", ", &"`#{&1}`")
              end)

    @moduledoc """
    The `agent_runs` table the durable runtime (`Clementine.Runs`) runs on,
    as numbered versions, the way `Oban.Migration` ships `oban_jobs`. The
    host keeps one migration per version it adopts:

        defmodule MyApp.Repo.Migrations.AddClementine do
          use Ecto.Migration

          def up, do: Clementine.Migration.up(version: 6)
          def down, do: Clementine.Migration.down(version: 6)
        end

    Each version's DDL is frozen here: a migration that says `version: 1`
    builds the same table under every later Clementine. A host on an
    earlier version adopts a later one in a new migration with
    `up(from: 5, version: 6)`.

    ## The version stamp

    Every version ends by stamping its number on the table
    (`comment on table agent_runs is '3'`), and `migrated_version/1` reads
    it. The runtime checks the stamp as it starts and refuses to start
    against a table behind the code's version, naming the migration to
    write, so the table and the code that writes it move together. A
    table with no stamp was built before stamps, or by hand to match
    version 1; the check takes it for version 1. A table ahead of the code
    (the code rolled back after a migration) starts.

    ## What a warehouse may keep

    Every column of these tables holds facts or content. Facts are ids,
    names fixed in code, numbers, enums, and timestamps: what a dashboard
    or a warehouse compares across runs, agents, models, and apps.
    Content is text a person, a model, or a tool produced, or the app's
    free-form data, and it stays in the app's database. A warehouse copy
    of the tables (Datastream, say, which copies whole columns) leaves out
    the content columns, `content_columns/0`:

    #{@content_doc}

    and may keep every other column, `fact_columns/0`:

    #{@fact_doc}

    A run's tokens are in `agent_runs.usage`; each model call's provider,
    platform, model, cache TTL, tokens, cost, duration, and stop reason,
    and each tool call's name, outcome, and duration, are in
    `agent_run_trace`'s columns (versions 5 and 6), and a run that was
    interrupted says why in
    `agent_runs.interrupt`, a closed code with Clementine's own text. A
    version that adds a column says here which it is.

    Three kinds of fact column hold what the app chooses, and stay facts
    only while the app keeps them so:

    - **The ids an app gives a subject, an actor, or a child's tag**
      (`subject_id`, `actor_id`, `tag_id`) are facts while they are ids.
      An id that is the app's text is content, for the reason
      `dedup_key` is: an email's Message-ID names the sender's mail host.
      `Clementine.Thread` tags each turn with the id its message was sent
      with, and its example sends `message.id` as both that id and the
      `dedup_key`, so an app whose message ids are Message-IDs puts them
      in `tag_id` too. Such an app leaves those columns out as well.
    - **The names an app gives skills** (`skill_name`) are facts while
      they are names, as a tool's or an agent's key is.
    - **`agent_fingerprint`** is a sha256 over content: the instructions,
      the tool schemas, and the rest of what an execution offered the
      model (`Clementine.Trace`). It reads as no text, but an app whose
      instructions differ by person (a user's name or account in the
      system prompt) makes it a per-person value, which anyone with a
      guess at those instructions can confirm by hashing the guess. Such
      an app leaves it out too.

    ## Version 6

    Models are named by their vendor's id, so the trace records where a
    call ran and not an alias:

        agent_run_trace
          alias       dropped
          provider    text  execution, model_call  now the model's vendor: anthropic,
                                                   openai, deepseek, ...
          platform    text  execution, model_call  where the requests went: anthropic,
                                                   openai, openrouter, bedrock, ...
          cache_ttl   text  model_call             the cache TTL the call's writes were
                                                   priced at (five_minutes, one_hour,
                                                   thirty_minutes, twelve_hours); null on
                                                   a model that offers none

    `cache_ttl` is what reprices a call at the TTL it wrote with
    (`Clementine.Cost.of/3`), not the model's default. Like version 5's,
    no column is `not null`, and an id no sheet holds records none of
    the three.

    `up(from: 5, version: 6)` drops `alias` with whatever it held and adds
    the two columns, null on every existing row; nothing is backfilled, and
    a version 5 row's `provider` keeps what version 5 meant by it, the
    platform. Version 5 code writes `alias` on every trace row, and
    version 6 code reads `platform`, so neither runs against the other's
    table: stop every node on version 5 code, migrate, then start
    version 6 code (the runtime refuses to start against a version 5
    table). `down(to: 5, version: 6)` drops `platform` and `cache_ttl`,
    with their facts, and adds `alias` back, null; roll the code back to
    version 5 only after it.

    ## Version 5

    The trace's facts in columns of their own, beside its content, so a
    warehouse or a dashboard reads every call's numbers without the
    conversation. Each is filled for the kinds it applies to, and null for
    the rest:

        agent_run_trace
          iteration           integer  every kind but execution  the pass of the model–tool cycle
          tool_use_id         text     tool_call, policy,        the provider's id for the call;
                                       skill_load, delegate      a delegate child's tag_id
          provider            text     execution, model_call     the provider: anthropic, openai, ...
          model               text     execution, model_call     the provider's model id; null for
                                                                 an alias the catalog lacks
          alias               text     execution, model_call     the catalog alias; null for a
                                                                 {provider, id} reference
          agent_fingerprint   text     execution                 Clementine.Trace's sha256
          input_tokens        bigint   model_call                Clementine.Usage's four counts
          output_tokens       bigint   model_call
          cache_read_tokens   bigint   model_call
          cache_write_tokens  bigint   model_call
          cost_micros         bigint   model_call                frozen when the call ended;
          currency            text     model_call                both null for an unpriced call
          duration_ms         bigint   model_call, tool_call
          stop_reason         text     model_call                the provider's; null for a call
                                                                 that did not finish
          tool_name           text     tool_call, policy         null for a name the agent did
                                                                 not offer
          is_error            boolean  tool_call
          killed              boolean  tool_call
          approval_verdict    text     tool_call                 approved | denied
          policy_verdict      text     tool_call, policy         allow | require_approval | deny
          policy_failed       boolean  tool_call, policy         the policy failed, and the call
                                                                 was denied for it
          skill_name          text     skill_load                the skill the call loaded
          delegate_key        text     delegate                  the agent the child ran
          check agent_run_trace_cost_whole     ((cost_micros is null) = (currency is null))
          check agent_run_trace_approval_known (approval_verdict in ('approved', 'denied'))
          check agent_run_trace_policy_known   (policy_verdict in
                                                ('allow', 'require_approval', 'deny'))
          check agent_run_trace_policy_whole   ((policy_verdict is null) = (policy_failed is null))

    A fact is stored once: `payload` keeps the rest of the entry, and
    `Clementine.Runs.trace/1` puts the columns back into each entry's
    payload, as `Clementine.Trace` lists it. A tool name the agent does not
    offer is the model's text, so it stays in `payload`. Counts and
    durations are `bigint`, so no count a provider reports fails the write
    that records it, and with it the run's end. `agent_runs` gets no model
    column: a run's executions can span a deploy, so the record is per
    call.

    No column is `not null` for the kinds it applies to, on purpose. The
    version gate keeps new code off an old table, not old code off a new
    one, so during a rolling deploy a node still on version 4 code writes
    to a version 5 table, with its facts in `payload` and these columns
    null; a `not null` would fail those writes and leave their runs
    stuck. And a model reference the catalog does not hold (a test's on a
    mock client, or an alias since removed) records no provider, and an
    alias no model. The checks hold a value written to the ones it may
    take.

    `up(from: 4, version: 5)` adds the columns, null on every existing
    row, and backfills nothing: `Clementine.Runs.trace/1` reads an older
    row from its payload, as before, and its cost reads `nil`. The way back
    loses facts:

    - `down(to: 4, version: 5)` drops the columns, and with them the facts
      of every entry written under version 5, whose payload no longer
      holds them: its model, tokens, cost, and tool name are gone.
    - Code on version 4 started against a version 5 table (a table ahead
      of the code starts) reads only `payload`, so it reads the entries
      version 5 wrote without their usage, cost, or tool name.

    ## Version 4

    The run's trace (`Clementine.Runs.trace/1`), a table of its own that
    only Clementine writes:

        agent_run_trace
          id           bigserial primary key
          run_id       uuid, not null, references agent_runs(id) on delete cascade
          epoch        integer, not null   the execution that recorded the entry
          seq          integer, not null   its number within that execution
          kind         text, not null      execution | model_call | tool_call
          payload      jsonb, not null
          inserted_at  timestamptz, not null, default now()
          index agent_run_trace_run_index on (run_id, id)
          unique index agent_run_trace_entry_index on (run_id, epoch, seq)

    The cascade erases a run's trace with the run, so `Clementine.Runs.purge/1`
    takes it. The unique index makes an entry's identity the database's:
    a write retried after a commit its client never heard of inserts
    nothing twice. `up(from: 3, version: 4)` creates the table and touches no
    row of `agent_runs`.

    ## Version 3

    Loops are runs (`Clementine.Runs.start_loop/3`): a loop's row has
    `kind = 'loop'`, its controller's key in `agent_key`, its args in
    `input`, and three columns of its own; a run a loop's step started
    points at its parent and carries its tag; and the loop's inbox is a
    table of its own.

        loop_policy    jsonb     batch cap, dead-letter threshold, deadline_ms
        envelope       jsonb     the controller's state as it last committed it
        state_version  integer   the controller's declared state version then
        parent_id      uuid      references agent_runs(id) on delete restrict
        tag_kind       text      the child's tag, in two halves
        tag_id         text
        check agent_runs_tag_whole    ((tag_kind is null) = (tag_id is null))
        check agent_runs_child_tagged ((parent_id is null) = (tag_kind is null))
        check agent_runs_loop_shape   (kind <> 'loop' or (turn = false and parent_id is null))
        unique index agent_runs_child_tag_index on (parent_id, tag_kind, tag_id)
          where status in ('queued', 'running', 'waiting') and parent_id is not null
        index agent_runs_parent_index on (parent_id) where parent_id is not null

        agent_run_inbox
          id           bigserial primary key
          run_id       uuid, not null, references agent_runs(id) on delete cascade
          kind         text, not null        message | completed | elapsed | input_failed
          payload      jsonb, not null
          dedup_key    text
          attempts     integer, not null, default 0
          inserted_at  timestamptz, not null, default now()
          dead_at      timestamptz
          dead_reason  text
          index agent_run_inbox_pending_index on (run_id, id) where dead_at is null
          unique index agent_run_inbox_dedup_index on (run_id, dedup_key) where dedup_key is not null

    A loop occupies the lane like any run: `kind = 'loop'`, `turn = false`,
    `agent_key = "thread"`, `subject = ("conversation", id)` gives lane
    `("thread", "conversation", id)`, which is what makes `start_loop/3`
    insert-or-get. Its turns, `turn = true` on the same subject, sit in
    lane `('', "conversation", id)`, and a task of another agent in its
    own; none collide. The child tag index is the other half of one live
    child per tag: a tag re-arms once its child is terminal.

    ## Version 2

    Adds the actor, the turn flag, and the lane:

        actor_type    text               whose authority the run acts with
        actor_id      text               (`Clementine.Runs.start/3`, `actor:`)
        turn          boolean, not null  a run on a thread; false by default
        check agent_runs_agent_key_present (agent_key <> '')
        check agent_runs_turn_has_subject  (not turn or subject_id is not null)
        check agent_runs_subject_typed     (subject_id is null or subject_type is not null)
        check agent_runs_actor_typed       (actor_id is null or actor_type is not null)
        unique index agent_runs_lane_index on
          ((case when turn then '' else agent_key end), subject_type, subject_id)
          where status in ('queued', 'running', 'waiting') and subject_id is not null

    in place of version 1's `agent_runs_single_active_run_index`.

    The index states lane exclusivity: every active run (queued, running,
    or waiting) with a subject occupies one lane, and a lane holds at most
    one active run. A turn's lane is its thread, `('', type, id)`,
    whichever agent it belongs to, so two turns of different agents on one
    thread collide. A task's lane is `(agent_key, type, id)`, so tasks of
    different agents on one subject never collide, and neither do a turn
    and a task. The first check keeps the two sets apart (a key is never
    `''`), and three columns rather than one joined string keep ids that
    contain colons from aliasing. A run with no subject id has no lane and
    blocks nothing: NULLs are distinct in a unique index, and the
    predicate says so besides. The other three checks keep a row from
    slipping out of its lane through a NULL: a turn always has a subject
    id, and a subject or actor id always has a type. The predicate has no
    `kind` term: a loop (version 3) occupies its lane like any run.

    `up(from: 1, version: 2)` adds `turn` as `false` on every existing
    row and backfills nothing: which keys belong to turn agents is the
    host's code, not the table's. A host whose version 1 table holds
    rows sets `turn` for its turn agents' rows in the same migration,
    right after the upgrade, so the index swap and the backfill commit
    together and an active turn keeps its thread:

        Clementine.Migration.up(from: 1, version: 2)
        execute "UPDATE agent_runs SET turn = true WHERE agent_key IN ('chat')"

    ## Version 1

    `agent_runs`, keyed by UUID:

        agent_key     text, not null     the agent's key (Clementine.Agent)
        subject_type  text               what the run is about; at most one
        subject_id    text               active run per agent and subject
        input         jsonb              %{"prompt" => ...}
        result        jsonb              %{"output" => ...} once completed; a loop child's kept steps otherwise
        oban_job_id   bigint             the run's current job
        metadata      jsonb              the app's, stored as given
        inserted_at, updated_at

    plus the lifecycle columns of the column recipe
    (version 1) and its
    single-active index on `(agent_key, subject_type, subject_id)`, which
    counts queued, running, and waiting rollout runs as active.
    """

    import Ecto.Migration

    @table :agent_runs
    @inbox :agent_run_inbox
    @trace :agent_run_trace
    @current_version 6

    @doc "The newest version `up/1` can apply."
    @spec current_version() :: pos_integer()
    def current_version, do: @current_version

    @doc """
    The columns, in every table at `current_version/0`, that can carry
    content: text a person, a model, or a tool produced, or the app's
    free-form data. A warehouse copy of the tables leaves them out (see
    "What a warehouse may keep").
    """
    @spec content_columns() :: [{table :: atom(), [column :: atom()]}]
    def content_columns, do: @content_columns

    @doc """
    The rest of the columns, in every table at `current_version/0`: ids,
    names fixed in code, numbers, enums, and timestamps, which a warehouse
    may keep. With `content_columns/0`, every column of every table.
    """
    @spec fact_columns() :: [{table :: atom(), [column :: atom()]}]
    def fact_columns, do: @fact_columns

    @doc """
    Migrates `agent_runs` from version `:from` (default `0`, no table)
    through `:version`. `:version` is required, so a migration always names
    the DDL it was written against.
    """
    @spec up(keyword()) :: :ok
    def up(opts) do
      {from, version} = range!(opts, :from)

      for step <- (from + 1)..version//1, do: step_up(step)
      :ok
    end

    @doc """
    Reverses `up/1`: removes versions `:version` down through `:to` + 1
    (default `0`, dropping the table).
    """
    @spec down(keyword()) :: :ok
    def down(opts) do
      {to, version} = range!(opts, :to)

      for step <- version..(to + 1)//-1, do: step_down(step)
      :ok
    end

    @doc """
    The version stamped on `repo`'s `agent_runs` table: `:missing` when
    there is no table, `:unstamped` when it carries no stamp (built before
    stamps, or by hand), else the number.
    """
    @spec migrated_version(module()) :: pos_integer() | :unstamped | :missing
    def migrated_version(repo) do
      %{rows: [[table, comment]]} =
        repo.query!(
          "SELECT to_regclass('agent_runs')::text, " <>
            "obj_description(to_regclass('agent_runs'), 'pg_class')"
        )

      # A comment that is not a bare number is some earlier description of
      # the table, not a stamp.
      case {table, comment && Integer.parse(comment)} do
        {nil, _comment} -> :missing
        {_table, {version, ""}} when version > 0 -> version
        {_table, _other} -> :unstamped
      end
    end

    @doc """
    Raises unless `repo`'s `agent_runs` is at `current_version/0` or past
    it, naming the migration to write. The runtime calls it as it starts.
    """
    @spec check!(module()) :: :ok
    def check!(repo) do
      case migrated_version(repo) do
        version when is_integer(version) and version >= @current_version ->
          :ok

        :missing ->
          raise RuntimeError,
                "Clementine's durable runtime needs the agent_runs table at version " <>
                  "#{@current_version}, and #{inspect(repo)} has none: add a migration " <>
                  "calling Clementine.Migration.up(version: #{@current_version})"

        behind ->
          {from, found} =
            case behind do
              :unstamped -> {1, "with no version stamp (version 1)"}
              version -> {version, "at version #{version}"}
            end

          raise RuntimeError,
                "Clementine's durable runtime needs the agent_runs table at version " <>
                  "#{@current_version}, and #{inspect(repo)} has it #{found}: add a " <>
                  "migration calling Clementine.Migration.up(from: #{from}, " <>
                  "version: #{@current_version})"
      end
    end

    defp range!(opts, floor_key) do
      version = Keyword.fetch!(opts, :version)
      floor = Keyword.get(opts, floor_key, 0)

      unless version in 1..@current_version//1 and floor in 0..version//1 do
        raise ArgumentError,
              "Clementine.Migration versions run 1..#{@current_version}; got " <>
                "#{floor_key}: #{inspect(floor)}, version: #{inspect(version)}"
      end

      {floor, version}
    end

    # Frozen: a version's DDL never changes, and a new version is a new
    # pair of clauses. The stamp is not DDL (stamp/1), which is how version
    # 1 came to end with one.
    defp step_up(1) do
      create table(@table, primary_key: false) do
        add(:id, :binary_id, primary_key: true)
        add(:agent_key, :text, null: false)
        add(:subject_type, :text)
        add(:subject_id, :text)
        add(:input, :map, null: false, default: %{})
        add(:result, :map)
        add(:oban_job_id, :bigint)
        add(:metadata, :map, null: false, default: %{})

        timestamps(type: :utc_datetime_usec)
      end

      Clementine.Lifecycle.Ecto.Migration.up(@table,
        version: 1,
        scope: [:agent_key, :subject_type, :subject_id]
      )

      create(index(@table, [:kind, :status]))
      create(index(@table, [:agent_key]))
      create(index(@table, [:subject_type, :subject_id]))
      create(index(@table, [:oban_job_id]))
      stamp(1)
    end

    defp step_up(2) do
      alter table(@table) do
        add(:actor_type, :text)
        add(:actor_id, :text)
        add(:turn, :boolean, null: false, default: false)
      end

      create(constraint(@table, :agent_runs_agent_key_present, check: "agent_key <> ''"))

      # The lane is a tuple of three columns: a NULL in any of them would
      # take a row out of the index, so a turn always has a subject id,
      # and an id always has a type.
      create(
        constraint(@table, :agent_runs_turn_has_subject,
          check: "NOT turn OR subject_id IS NOT NULL"
        )
      )

      create(
        constraint(@table, :agent_runs_subject_typed,
          check: "subject_id IS NULL OR subject_type IS NOT NULL"
        )
      )

      create(
        constraint(@table, :agent_runs_actor_typed,
          check: "actor_id IS NULL OR actor_type IS NOT NULL"
        )
      )

      drop(index(@table, [], name: :agent_runs_single_active_run_index))

      create(
        unique_index(
          @table,
          ["(CASE WHEN turn THEN '' ELSE agent_key END)", :subject_type, :subject_id],
          name: :agent_runs_lane_index,
          where: "status IN ('queued', 'running', 'waiting') AND subject_id IS NOT NULL"
        )
      )

      stamp(2)
    end

    defp step_up(3) do
      alter table(@table) do
        add(:loop_policy, :map)
        add(:envelope, :map)
        add(:state_version, :integer)
        add(:parent_id, references(@table, type: :binary_id, on_delete: :restrict))
        add(:tag_kind, :text)
        add(:tag_id, :text)
      end

      create(
        constraint(@table, :agent_runs_tag_whole, check: "(tag_kind IS NULL) = (tag_id IS NULL)")
      )

      create(
        constraint(@table, :agent_runs_child_tagged,
          check: "(parent_id IS NULL) = (tag_kind IS NULL)"
        )
      )

      create(
        constraint(@table, :agent_runs_loop_shape,
          check: "kind <> 'loop' OR (turn = false AND parent_id IS NULL)"
        )
      )

      create(
        unique_index(@table, [:parent_id, :tag_kind, :tag_id],
          name: :agent_runs_child_tag_index,
          where: "status IN ('queued', 'running', 'waiting') AND parent_id IS NOT NULL"
        )
      )

      create(
        index(@table, [:parent_id],
          name: :agent_runs_parent_index,
          where: "parent_id IS NOT NULL"
        )
      )

      create table(@inbox) do
        add(:run_id, references(@table, type: :binary_id, on_delete: :delete_all), null: false)
        add(:kind, :text, null: false)
        add(:payload, :map, null: false)
        add(:dedup_key, :text)
        add(:attempts, :integer, null: false, default: 0)
        add(:inserted_at, :timestamptz, null: false, default: fragment("now()"))
        add(:dead_at, :timestamptz)
        add(:dead_reason, :text)
      end

      create(
        index(@inbox, [:run_id, :id],
          name: :agent_run_inbox_pending_index,
          where: "dead_at IS NULL"
        )
      )

      create(
        unique_index(@inbox, [:run_id, :dedup_key],
          name: :agent_run_inbox_dedup_index,
          where: "dedup_key IS NOT NULL"
        )
      )

      stamp(3)
    end

    defp step_up(4) do
      create table(@trace) do
        add(:run_id, references(@table, type: :binary_id, on_delete: :delete_all), null: false)
        add(:epoch, :integer, null: false)
        add(:seq, :integer, null: false)
        add(:kind, :text, null: false)
        add(:payload, :map, null: false)
        add(:inserted_at, :timestamptz, null: false, default: fragment("now()"))
      end

      create(index(@trace, [:run_id, :id], name: :agent_run_trace_run_index))

      create(unique_index(@trace, [:run_id, :epoch, :seq], name: :agent_run_trace_entry_index))

      stamp(4)
    end

    # Counts and durations are bigint: a count past integer's range would
    # fail the write that records it, and with it the run's end. No column
    # is NOT NULL for its kinds (the moduledoc says why); the checks hold a
    # value written to the ones it may take.
    defp step_up(5) do
      alter table(@trace) do
        add(:iteration, :integer)
        add(:tool_use_id, :text)
        add(:provider, :text)
        add(:model, :text)
        add(:alias, :text)
        add(:agent_fingerprint, :text)
        add(:input_tokens, :bigint)
        add(:output_tokens, :bigint)
        add(:cache_read_tokens, :bigint)
        add(:cache_write_tokens, :bigint)
        add(:cost_micros, :bigint)
        add(:currency, :text)
        add(:duration_ms, :bigint)
        add(:stop_reason, :text)
        add(:tool_name, :text)
        add(:is_error, :boolean)
        add(:killed, :boolean)
        add(:approval_verdict, :text)
        add(:policy_verdict, :text)
        add(:policy_failed, :boolean)
        add(:skill_name, :text)
        add(:delegate_key, :text)
      end

      create(
        constraint(@trace, :agent_run_trace_cost_whole,
          check: "(cost_micros IS NULL) = (currency IS NULL)"
        )
      )

      create(
        constraint(@trace, :agent_run_trace_approval_known,
          check: "approval_verdict IN ('approved', 'denied')"
        )
      )

      create(
        constraint(@trace, :agent_run_trace_policy_known,
          check: "policy_verdict IN ('allow', 'require_approval', 'deny')"
        )
      )

      create(
        constraint(@trace, :agent_run_trace_policy_whole,
          check: "(policy_verdict IS NULL) = (policy_failed IS NULL)"
        )
      )

      stamp(5)
    end

    # Version 5 code writes alias on every row: no node on it runs against
    # this table (the moduledoc's Version 6).
    defp step_up(6) do
      alter table(@trace) do
        remove(:alias)
        add(:platform, :text)
        add(:cache_ttl, :text)
      end

      stamp(6)
    end

    defp step_down(6) do
      alter table(@trace) do
        remove(:cache_ttl)
        remove(:platform)
        add(:alias, :text)
      end

      stamp(5)
    end

    defp step_down(5) do
      drop(constraint(@trace, :agent_run_trace_policy_whole))
      drop(constraint(@trace, :agent_run_trace_policy_known))
      drop(constraint(@trace, :agent_run_trace_approval_known))
      drop(constraint(@trace, :agent_run_trace_cost_whole))

      alter table(@trace) do
        remove(:delegate_key)
        remove(:skill_name)
        remove(:policy_failed)
        remove(:policy_verdict)
        remove(:approval_verdict)
        remove(:killed)
        remove(:is_error)
        remove(:tool_name)
        remove(:stop_reason)
        remove(:duration_ms)
        remove(:currency)
        remove(:cost_micros)
        remove(:cache_write_tokens)
        remove(:cache_read_tokens)
        remove(:output_tokens)
        remove(:input_tokens)
        remove(:agent_fingerprint)
        remove(:alias)
        remove(:model)
        remove(:provider)
        remove(:tool_use_id)
        remove(:iteration)
      end

      stamp(4)
    end

    defp step_down(4) do
      drop(table(@trace))
      stamp(3)
    end

    defp step_down(3) do
      drop(table(@inbox))
      drop(index(@table, [], name: :agent_runs_parent_index))
      drop(index(@table, [], name: :agent_runs_child_tag_index))
      drop(constraint(@table, :agent_runs_loop_shape))
      drop(constraint(@table, :agent_runs_child_tagged))
      drop(constraint(@table, :agent_runs_tag_whole))

      alter table(@table) do
        remove(:tag_id)
        remove(:tag_kind)
        remove(:parent_id)
        remove(:state_version)
        remove(:envelope)
        remove(:loop_policy)
      end

      stamp(2)
    end

    defp step_down(2) do
      drop(index(@table, [], name: :agent_runs_lane_index))

      create(
        unique_index(@table, [:agent_key, :subject_type, :subject_id],
          name: :agent_runs_single_active_run_index,
          where: "status IN ('queued', 'running', 'waiting') AND kind = 'rollout'"
        )
      )

      drop(constraint(@table, :agent_runs_actor_typed))
      drop(constraint(@table, :agent_runs_subject_typed))
      drop(constraint(@table, :agent_runs_turn_has_subject))
      drop(constraint(@table, :agent_runs_agent_key_present))

      alter table(@table) do
        remove(:turn)
        remove(:actor_id)
        remove(:actor_type)
      end

      stamp(1)
    end

    defp step_down(1) do
      drop(table(@table))
    end

    # The table's version, as obj_description reads it. Version 1 stamps
    # too: the stamp is part of every version, so a down from 2 lands on a
    # stamped 1, and a version 1 table built before stamps reads as
    # :unstamped, which the check takes for 1.
    defp stamp(version) do
      execute("COMMENT ON TABLE #{@table} IS '#{version}'")
    end
  end
end
