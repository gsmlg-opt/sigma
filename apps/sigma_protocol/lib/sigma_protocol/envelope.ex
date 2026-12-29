defmodule Sigma.Protocol.Envelope do
  @moduledoc "Versioned transport-neutral command and event envelope."

  alias Sigma.Protocol.Error

  @version 1

  @commands ~w(
    session.create
    session.resume
    session.status
    session.switch
    session.fork
    session.retry
    session.dump
    session.export
    prompt.submit
    prompt.steer
    prompt.follow_up
    turn.cancel
    permission.resolve
    question.resolve
    async_interaction.reply
    async_interaction.dismiss
    async_interactions.list
    async_interaction.read
    async_interaction.reply_chunk
    async_interaction.reply_commit
    async_interaction.reply_cancel
    provider_hosted.list
    provider_hosted.read
    plugins.requests
    plugins.install
    memory.status
    memory.read
    memory.mode.set
    memory.reset
    mcp.elicitation.resolve
    model.select
    skill.invoke
    skill.invocation.status
    skill.invocation.cancel
    subscription.attach
    subscription.detach
  ) ++ Sigma.Protocol.PromptQueue.commands()

  @events ~w(
    session.snapshot
    session.title.changed
    metrics.changed
    subagents.changed
    prompt.admitted
    prompt_queue.page
    prompt_queue.changed
    turn.started
    message.started
    message.delta
    message.completed
    tool.started
    tool.update
    tool.completed
    permission.required
    question.required
    question.resolved
    async_interactions.updated
    async_interactions.changed
    async_interactions.page
    async_interaction.chunk
    async_interaction.uploaded
    provider.hosted
    provider.cancellation
    provider_hosted.changed
    provider_hosted.page
    provider_hosted.chunk
    plugins.requests.page
    plugins.installed
    memory.status.result
    memory.summary
    memory.mode.changed
    memory.reset.complete
    turn.completed
    turn.failed
    turn.cancelled
    session.error
    skill.invocation.updated
  )

  @capabilities ~w(session_titles.v1 metrics.v1 skills.v1 subagents.v1 subscription.cursor.v1 subscription.resync.v1 questions.v1 async_interactions.v1 async_interactions.pages.v1 async_interactions.uploads.v1 provider_hosted.v1 provider_hosted.pages.v1 plugins.install.v1 memory.v1 prompt_queue.v1)

  @enforce_keys [:version, :id, :session_id, :timestamp, :type, :kind]
  defstruct [
    :version,
    :id,
    :session_id,
    :turn_id,
    :timestamp,
    :type,
    :kind,
    payload: %{},
    error: nil
  ]

  @type kind :: :command | :event

  @type t :: %__MODULE__{
          version: pos_integer(),
          id: String.t(),
          session_id: String.t(),
          turn_id: String.t() | nil,
          timestamp: integer(),
          type: String.t(),
          kind: kind(),
          payload: map(),
          error: Error.t() | nil
        }

  def version, do: @version
  def commands, do: @commands
  def events, do: @events
  def capabilities, do: @capabilities

  def command(type, session_id, payload \\ %{}, opts \\ [])

  def command(type, session_id, payload, opts)
      when type in @commands and is_binary(session_id) and session_id != "" and is_map(payload) do
    new(:command, type, session_id, payload, opts)
  end

  def command(_type, _session_id, _payload, _opts), do: {:error, :invalid_command}

  def event(type, session_id, payload \\ %{}, opts \\ [])

  def event(type, session_id, payload, opts)
      when type in @events and is_binary(session_id) and session_id != "" and is_map(payload) do
    new(:event, type, session_id, payload, opts)
  end

  def event(_type, _session_id, _payload, _opts), do: {:error, :invalid_event}

  defp new(kind, type, session_id, payload, opts) do
    {:ok,
     %__MODULE__{
       version: @version,
       id: Keyword.get(opts, :id, random_id()),
       session_id: session_id,
       turn_id: Keyword.get(opts, :turn_id),
       timestamp: Keyword.get(opts, :timestamp, System.system_time(:millisecond)),
       type: type,
       kind: kind,
       payload: payload,
       error: Keyword.get(opts, :error)
     }}
  end

  defp random_id do
    "evt_" <> (:crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower))
  end
end
