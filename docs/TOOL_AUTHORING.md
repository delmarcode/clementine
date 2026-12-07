# Tool Authoring Guide

This guide covers how to build custom tools for Clementine agents.

## Quick Start

A tool is a module that uses `Clementine.Tool` and implements a `run/2` callback:

```elixir
defmodule MyApp.Tools.Ping do
  use Clementine.Tool,
    name: "ping",
    description: "Check if a host is reachable",
    parameters: [
      host: [type: :string, required: true, description: "Hostname or IP to ping"]
    ]

  @impl true
  def run(%{host: host}, _context) do
    case System.cmd("ping", ["-c", "1", "-W", "2", host], stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _} -> {:ok, String.trim(output), is_error: true}
    end
  end
end
```

Register it with an agent:

```elixir
agent =
  Clementine.Agent.new(
    model: "claude-sonnet-5-5",
    instructions: "You can check network connectivity.",
    tools: [MyApp.Tools.Ping]
  )
```

## Result Contract

Tool `run/2` must return one of three shapes:

| Return value | Meaning | `is_error` sent to LLM |
|---|---|---|
| `{:ok, content}` | Success | `false` |
| `{:ok, content, opts}` | Success with metadata | value of `opts[:is_error]` (default `false`) |
| `{:error, reason}` | Invocation failure | `true` |

Both `content` and `reason` must be strings.

The `execute/2` that `use Clementine.Tool` generates validates those callback
returns and normalizes successful results to `{:ok, %Clementine.ToolResult{}}`
before telemetry, stream events, or message formatting see them. Malformed
callback returns become `{:error, "Invalid tool result: ..."}` invocation
failures.

Success options other than `:is_error` stay in the `ToolResult`'s `metadata`
that `execute/2` returns. The engine drops them: the model, the run's events,
and its trace see only the content and the error flag.

### When to use each form

**`{:ok, content}`** — the tool ran and produced a normal result.

```elixir
{:ok, "file contents here"}
```

**`{:ok, content, is_error: true}`** — the tool ran, but the outcome represents a failure the model should know about. The content is still delivered (not wrapped in `"Error: ..."`), so the model sees the full output. Use this for command-level failures like non-zero exit codes, HTTP 4xx/5xx responses, or failed validations where the output itself is useful context.

```elixir
{:ok, "Exit code: 1\n\nundefined function foo/0", is_error: true}
```

**`{:error, reason}`** — the tool could not run at all. Invocation failures: missing files, bad arguments, timeouts, crashes. The reason is wrapped as `"Error: #{reason}"` in the tool result.

```elixir
{:error, "File not found: /nonexistent"}
```

### How results flow to the LLM

The engine runs each batch of calls through `Clementine.ToolRunner` and sends every result back to the model as a tool-result content block:

```elixir
%Clementine.LLM.Message.Content.ToolResult{
  tool_use_id: id,
  content: content,
  is_error: true | false
}
```

`{:error, reason}` arrives as `"Error: reason"` with `is_error: true`. The run's `:tool_result` event carries the same content and flag, and its trace's `:tool_call` entry the same flag, so whatever watches a run sees a command-level failure as a failure too.

## Execution Metadata

Beyond the wire schema the LLM sees, a tool declares how the execution
machinery may treat it (durable execution RFC, §Attempts, Retries, And The
Effect Fence):

```elixir
use Clementine.Tool,
  name: "search_docs",
  description: "Full-text search over the docs index",
  retry: :safe,          # default :unknown
  approval: :never,      # default :never
  parameters: [ ... ]
```

**`retry: :safe | :unsafe | :unknown`** (default `:unknown`, treated as
`:unsafe`). Declare `:safe` when the tool has no external effects: running
it twice is as good as once, and killing it mid-flight loses nothing.
The declaration has two consequences:

- The **effect fence** (`Facts.effects?`) rises only before the first
  batch containing a non-`:safe` tool. A run that only ever called
  `:safe` tools stays eligible for same-run requeue — it survives a
  graceful drain invisibly and can be retried by reaper policy — and a
  `Clementine.Thread` may retry its turn; one that called any other
  tool is never run again.
- On cooperative **cancellation** mid-batch, `:safe` tools are killed
  immediately; non-`:safe` tools run out their own timeout, because
  killing an effectful tool mid-flight creates unknowable external state.
  A **drain** at shutdown does the same within the shutdown's grace
  (Oban's `shutdown_grace_period`, less three seconds), and kills a
  non-`:safe` tool only when it outlives that. With a
  `shutdown_grace_period` of three seconds or less there is no grace,
  and a drain kills it at once.

**`approval: :never | :required | {:policy, term}`** (default `:never`).
`:required` parks the run for a human decision before each call executes
(see `guides/approvals.md`). `{:policy, term}` asks the host's tool policy
about each call (`Clementine.Host.authorize_tool/3`, given `term`), which
runs it, parks it like `:required`, or refuses it with an error the model
reads; a policy that raises, times out, or answers anything else refuses
it. Without a
policy, `{:policy, term}` gates like `:required`. The ephemeral path
(`Clementine.run/3`) cannot park, so it raises on a gated call.

When in doubt, declare nothing: `:unknown` + `:never` is the conservative
posture — never killed early, never retried, never silently gated.

## Parameter Schema

Parameters are defined as a keyword list. Each parameter has these options:

| Option | Type | Required | Description |
|---|---|---|---|
| `:type` | atom | yes | One of `:string`, `:integer`, `:number`, `:boolean`, `:array`, `:object` |
| `:required` | boolean | no | Whether the LLM must provide this parameter (default: `false`) |
| `:description` | string | no | Describes the parameter to the LLM |
| `:enum` | list of strings | no | For `:string` type, restricts to allowed values |
| `:items` | keyword | no | For `:array` type, the schema of each item |
| `:properties` | keyword | no | For `:object` type, nested parameter definitions |
| `:minimum` | number | no | For `:integer` or `:number` types, inclusive lower bound |
| `:maximum` | number | no | For `:integer` or `:number` types, inclusive upper bound |
| `:min_length` | non-negative integer | no | For `:string` type, inclusive minimum length |
| `:max_length` | non-negative integer | no | For `:string` type, inclusive maximum length |

### Examples

**Basic types:**

```elixir
parameters: [
  name: [type: :string, required: true, description: "User name"],
  count: [type: :integer, required: false, description: "How many"],
  verbose: [type: :boolean, required: false, description: "Show details"]
]
```

**Enum (restricted string values):**

```elixir
parameters: [
  format: [type: :string, required: true, description: "Output format", enum: ["json", "csv", "text"]]
]
```

**Bounds:**

```elixir
parameters: [
  query: [type: :string, required: true, min_length: 1, max_length: 200],
  max_results: [type: :integer, required: false, minimum: 1, maximum: 100]
]
```

**Array:**

```elixir
parameters: [
  tags: [type: :array, required: false, description: "Tags to apply",
    items: [type: :string]]
]
```

**Nested object:**

```elixir
parameters: [
  config: [type: :object, required: true, description: "Configuration",
    properties: [
      host: [type: :string, required: true, description: "Hostname"],
      port: [type: :integer, required: false, description: "Port number"]
    ]]
]
```

**Passthrough objects (arbitrary JSON):**

Omit `:properties` to accept arbitrary JSON objects. The nested map arrives in `run/2` with **string keys** (not atoms), preserving the original shape from the LLM without creating unbounded atoms.

```elixir
parameters: [
  payload: [type: :object, required: true, description: "Arbitrary JSON payload"]
]
```

In your `run/2`, pattern-match on string keys:

```elixir
@impl true
def run(%{payload: payload}, _context) do
  # payload is a map with string keys, e.g. %{"user" => "alice", "action" => "login"}
  user = Map.get(payload, "user", "unknown")
  {:ok, "Received payload from #{user}"}
end
```

When `:properties` is declared, keys are atomized and validated as usual. Only omit `:properties` when the tool genuinely needs to accept dynamic/unknown keys.

**No parameters:**

```elixir
parameters: []
```

Parameters are validated at compile time. Invalid types, missing `:type` fields,
unknown schema option keys, malformed nested schemas, enum declarations on
non-string parameters, bounds on the wrong type, and inverted bounds all raise
`ArgumentError`.

At runtime, `validate_args/2` checks types and enums in addition to required-field presence. This means tool `run/2` implementations can trust that arguments match their declared schema — no defensive type-checking needed. Validation covers:

- **Types:** `:string` → `is_binary`, `:integer` → `is_integer`, `:number` → `is_number` (int or float), `:boolean` → `is_boolean`, `:array` → `is_list`, `:object` → `is_map`
- **Enums:** string value must be in the declared `:enum` list
- **Bounds:** numbers honor inclusive `:minimum`/`:maximum`; strings honor inclusive `:min_length`/`:max_length`
- **Array items:** each element validated against the `:items` schema
- **Nested objects:** each property validated against its `:properties` schema (including required checks)

## Context

The second argument to `run/2` is a context map. Available keys:

| Key | Type | Description |
|---|---|---|
| `:working_dir` | string | Working directory for the agent (resolve relative paths against this). In-process it defaults to the current directory; on the durable runtime it has no default, and the built-in tools refuse without one |
| `:workspace_root` | string | Optional stricter root for the built-in filesystem tools, and the directory `Bash` starts in (its shell is not confined to it) |
| `:capabilities` | map | Explicit built-in tool capabilities, e.g. `%{read: true, write: false, shell: false}` |

On the durable runtime (`Clementine.Runs`) every tool also sees the run it serves:

| Key | Type | Description |
|---|---|---|
| `:run_id` | string | The run's id |
| `:agent_key` | string | The agent's key |
| `:turn` | boolean | Whether the run is a turn on a thread |
| `:subject` | term | What the run is about, as `Clementine.Host.resolve_subject/2` resolved it (`:subject_type` and `:subject_id` as stored) |
| `:actor` | term | Whose authority the run acts with, as `Clementine.Host.resolve_actor/2` resolved it (`:actor_type` and `:actor_id` as stored) |
| `:metadata` | map | The run's metadata, as `Clementine.Runs.start/3` stored it or as a loop's `{:run, ...}` action set it |
| `:parent_id` | string or nil | On a loop's child, the loop's id |
| `:tag` | `{kind, id}` or nil | On a loop's child, its tag |

On the durable runtime an agent adds keys for its tools through `agent/1`'s
`tool_context:` (`Clementine.Agent.new(..., tool_context: %{working_dir: dir, capabilities: %{read: true}})`);
the runtime's keys above are merged over it and always win. In process the
context is exactly what `Clementine.run/3` or `stream/3` received as
`context:`; the agent's `tool_context:` applies only on the durable runtime.

### Built-in tool capabilities

Built-in filesystem and shell tools fail closed unless the relevant capability is
explicitly enabled:

```elixir
context = %{
  working_dir: "/repo",
  capabilities: %{read: true, write: true, shell: false}
}
```

- `:read` enables `ReadFile`, `ListDir`, and `Search`
- `:write` enables `WriteFile`
- `:shell` enables `Bash`

Filesystem paths are expanded under `:workspace_root` when present, otherwise
under `:working_dir`. Absolute paths are accepted only if they remain inside
that root after expansion and symlink resolution; parent traversal or symlink
escape outside the root returns an error. In-process, a context with neither
root resolves under the current directory; on the durable runtime (a context
carrying `:run_id`) it never does, and the tool returns an error instead.

### Resolving paths

Custom filesystem tools should use `Clementine.ToolContext.resolve_path/2`
instead of open-coded `Path.join/2` logic:

```elixir
with :ok <- Clementine.ToolContext.require_capability(context, :read),
     {:ok, path} <- Clementine.ToolContext.resolve_path(args.path, context),
     {:ok, content} <- File.read(path) do
  {:ok, content}
end
```

## Error Handling

The `Clementine.Tool` macro wraps `run/2` in argument validation and crash protection automatically (via `execute/2`). If your tool raises, the caller gets `{:error, "Tool crashed: <message>"}`. You don't need to rescue inside `run/2` unless you want to return a more specific message.

### Input Validation

Arguments are validated against the parameter schema before `run/2` is called. If validation fails, the tool returns an error like:

```
Invalid arguments: expected count to be an integer, got: string
Invalid arguments: format must be one of ["json", "csv"], got: "xml"
Invalid arguments: missing required parameter: config.host
Invalid arguments: expected tags[1] to be a string, got: integer
```

Multiple errors are joined with `"; "`. These errors are sent to the LLM as `is_error: true` tool results automatically — no special handling needed in your tool.

### Garbled parameters

Models occasionally end a string parameter with the wrong closing tag and keep writing the remaining parameters in their own call syntax, so they arrive as text inside the first one:

```
"rationale" => "Anticoagulated.</rationale>\n<parameter name=\"recommended_action\">Same-day CT"
```

When the rollout acts on the model's tool calls, before any call is gated or executed, `Clementine.ToolInput.repair/3` splits such input back apart, so an approval-gated call is approved with exactly the arguments that will run (and a resumed approval runs the checkpointed arguments, never a re-derivation). History keeps the model's own calls, and `ToolRunner` passes arguments through unchanged. The repair: the garbled parameter keeps the text before the stray tag, and each embedded parameter your tool declares, and the input lacks, gets its value decoded to the declared type. Values the provider delivered as real fields (even `""` or `nil`) are never overwritten, only top-level string parameters are repaired, and only the call syntax's own tags are removed: values are kept byte for byte, including an email's `</p>` or a file's indentation and trailing newline. A value can also end in the call syntax with no parameter after it (`"emergency</tier>\n</submit_assessment>"`, `"...</summary>\n</invoke>"`). Its own closing tag (or a `parameter` tag) is cut off, together with the closers after it, as long as at least one of those closers is call syntax: `</invoke>`, `</function_calls>`, a `parameter` tag, or the tool's own name. A lone closing tag stays, so an HTML email body that ends in `</body>` keeps it. Each repair emits `[:clementine, :tool, :input_repaired]` with the parameters it touched, so you can count them.

Recovering beats rejecting here: asked to resubmit after this kind of failure, models tend to degrade their arguments (placeholder values, a different answer) rather than fix the syntax.

### Error Messages

Focus on returning clear error strings. The LLM reads these to decide what to do next:

```elixir
# Good - specific and actionable
{:error, "Permission denied: #{path}"}
{:error, "Invalid regex pattern: #{reason}"}

# Bad - vague
{:error, "something went wrong"}
{:error, inspect(error)}
```

## Testing Tools

### Unit testing `run/2` directly

Tools are plain modules. Call `run/2` with an args map and context:

```elixir
defmodule MyApp.Tools.PingTest do
  use ExUnit.Case, async: true

  alias MyApp.Tools.Ping

  test "reachable host returns {:ok, output}" do
    assert {:ok, output} = Ping.run(%{host: "localhost"}, %{})
    assert output =~ "bytes from"
  end

  test "unreachable host returns {:ok, output, is_error: true}" do
    assert {:ok, output, opts} = Ping.run(%{host: "192.0.2.1"}, %{})
    assert output =~ "100% packet loss"
    assert opts[:is_error] == true
  end
end
```

### Testing via ToolRunner

For integration-level tests that exercise argument validation, crash isolation, and parallel execution:

```elixir
test "ping tool via ToolRunner" do
  tools = [MyApp.Tools.Ping]
  calls = [%{id: "call_1", name: "ping", input: %{"host" => "localhost"}}]

  results = Clementine.ToolRunner.execute(tools, calls, %{})
  assert [{"call_1", {:ok, %Clementine.ToolResult{content: _content, is_error: false}}}] =
           results
end
```

Note that `ToolRunner.execute/4` expects string keys in the `input` map (as the LLM provides). It converts them to atoms using the tool's parameter schema, so only declared parameters are atomized.

### Testing format_results with the 3-tuple

```elixir
test "format_results propagates is_error from 3-tuple" do
  results = [{"id", {:ok, "Exit code: 1\n\nfailed", is_error: true}}]
  formatted = Clementine.ToolRunner.format_results(results)

  assert [%{is_error: true, content: "Exit code: 1\n\nfailed"}] = formatted
end
```

## Complete Example

Here's a tool that makes an HTTP HEAD request to check if a URL is accessible:

```elixir
defmodule MyApp.Tools.CheckUrl do
  @moduledoc "Check if a URL is accessible by making an HTTP HEAD request."

  use Clementine.Tool,
    name: "check_url",
    description: "Check if a URL is accessible. Returns the HTTP status code.",
    parameters: [
      url: [type: :string, required: true, description: "The URL to check"],
      timeout_ms: [type: :integer, required: false, description: "Request timeout in ms (default: 5000)"]
    ]

  @default_timeout 5_000

  @impl true
  def run(%{url: url} = args, _context) do
    timeout = Map.get(args, :timeout_ms, @default_timeout)

    case Req.head(url, receive_timeout: timeout) do
      {:ok, %{status: status}} when status < 400 ->
        {:ok, "HTTP #{status} - URL is accessible"}

      {:ok, %{status: status}} ->
        {:ok, "HTTP #{status}", is_error: true}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, "Request timed out after #{timeout}ms"}

      {:error, reason} ->
        {:error, "Request failed: #{inspect(reason)}"}
    end
  end
end
```

And its test:

```elixir
defmodule MyApp.Tools.CheckUrlTest do
  use ExUnit.Case, async: true

  alias MyApp.Tools.CheckUrl

  # These tests hit the network; tag them for exclusion in CI if needed.
  @moduletag :external

  test "accessible URL returns success" do
    assert {:ok, content} = CheckUrl.run(%{url: "https://httpbin.org/status/200"}, %{})
    assert content =~ "200"
  end

  test "404 URL returns is_error: true" do
    assert {:ok, content, opts} = CheckUrl.run(%{url: "https://httpbin.org/status/404"}, %{})
    assert content =~ "404"
    assert opts[:is_error] == true
  end

  test "unreachable URL returns {:error, ...}" do
    assert {:error, _} = CheckUrl.run(%{url: "https://httpbin.org/delay/10", timeout_ms: 100}, %{})
  end
end
```

## Checklist

When creating a new tool:

1. Create `lib/clementine/tools/<name>.ex` (or `lib/your_app/tools/<name>.ex`)
2. `use Clementine.Tool` with `name`, `description`, and `parameters`
3. Declare `retry: :safe` if — and only if — the tool is genuinely
   effect-free; leave the default otherwise
4. Implement `run/2` returning `{:ok, string}`, `{:ok, string, opts}`, or `{:error, string}`
5. Create `test/clementine/tools/<name>_test.exs`
6. Add the tool module to your agent's `tools:` list
