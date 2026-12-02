defmodule Sigma.Session.Titles do
  @moduledoc "Durable title ownership, conditional publication and repository notifications."
  alias Sigma.Session.{SessionFiles, Writer}
  alias Sigma.Session.SessionFiles.MutationServer

  def initialize(metadata) when is_map(metadata) do
    metadata = Map.new(metadata, fn {key, value} -> {to_string(key), value} end)
    Map.put(metadata, "title_state", initial_state(metadata["title"]))
  end

  def initialize(metadata), do: metadata

  def initial_state(title, source \\ "manual") do
    %{
      "incarnation" => uuid(),
      "source" => if(title in [nil, ""], do: "provisional", else: source),
      "revision" => 0,
      "auto_attempted" => false,
      "generation" => %{"status" => "idle"}
    }
  end

  def subscribe(directory, opts \\ []) do
    Registry.register(
      Sigma.Session.TitleRegistry,
      Path.expand(directory),
      Keyword.get(opts, :initialization, false)
    )
  end

  def read(directory, id) do
    with {:ok, path} <- SessionFiles.meta_path(directory, id),
         {:ok, body} <- File.read(path) do
      case Formata.JSON.decode(body) do
        {:ok, data} when is_map(data) -> {:ok, data}
        _ -> {:error, :invalid_session_metadata}
      end
    end
  end

  def eligible?(%{
        "title_state" => %{
          "source" => "provisional",
          "auto_attempted" => false,
          "generation" => %{"status" => "idle"}
        }
      }),
      do: true

  def eligible?(_metadata), do: false

  def public(metadata) do
    state = metadata["title_state"] || %{}

    %{
      "title" => metadata["title"],
      "titleSource" => state["source"] || "legacy",
      "titleRevision" => state["revision"] || 0,
      "titleIncarnation" => state["incarnation"]
    }
  end

  def set_manual(directory, id, title),
    do: SessionFiles.update_metadata(directory, id, %{"title" => title})

  @doc false
  def manual_inside(directory, id, title, updates, opts) when is_binary(title) do
    with {:ok, metadata} <- read_for_manual(directory, id) do
      previous_state = metadata["title_state"]
      state = previous_state || initial_state(metadata["title"], "legacy")
      state = state |> Map.put("source", "manual") |> advance() |> cancel_generation()
      updates = updates |> Map.new(fn {key, value} -> {to_string(key), value} end)
      updates = Map.merge(updates, %{"title" => title, "title_state" => state})

      with :ok <- SessionFiles.update_metadata_inside(directory, id, updates, opts) do
        cancel(directory, id)
        cancel_owner(state)
        publish(directory, id, Map.merge(metadata, updates), is_nil(previous_state))
        :ok
      end
    end
  end

  def manual_inside(_directory, _id, _title, _updates, _opts), do: {:error, :invalid_title}

  def recover(directory, id) do
    MutationServer.run(fn ->
      with {:ok, metadata} <- read(directory, id),
           %{"generation" => %{"status" => "pending", "owner" => owner}} = state <-
             metadata["title_state"],
           [] <- Registry.lookup(Sigma.Session.TitleRegistry, {:owner, owner}) do
        state = state |> put_in(["generation", "status"], "failed")
        state = put_in(state, ["generation", "reason"], "owner_lost")
        SessionFiles.update_metadata_inside(directory, id, %{"title_state" => state})
      else
        _ -> :ok
      end
    end)
  end

  def claim(directory, id, writer, entry_id, generation_id, owner) do
    MutationServer.run(fn ->
      with {:ok, metadata} <- read(directory, id),
           %{
             "source" => "provisional",
             "auto_attempted" => false,
             "generation" => %{"status" => "idle"}
           } = state <- metadata["title_state"],
           :ok <- selected_source(writer, entry_id) do
        state = advance(state)

        generation = %{
          "id" => generation_id,
          "status" => "pending",
          "source_ref" => entry_id,
          "expected_revision" => state["revision"],
          "owner" => owner
        }

        state = state |> Map.put("auto_attempted", true) |> Map.put("generation", generation)

        with :ok <- SessionFiles.update_metadata_inside(directory, id, %{"title_state" => state}) do
          {:ok, %{"incarnation" => state["incarnation"], "generation" => generation}}
        end
      else
        {:error, _} = error -> error
        _ -> {:error, :ineligible}
      end
    end)
  end

  def complete(directory, id, writer, claim, title) do
    MutationServer.run(fn ->
      with {:ok, metadata, state} <- current_claim(directory, id, claim),
           "provisional" <- state["source"],
           :ok <- selected_source(writer, claim["generation"]["source_ref"]) do
        state = state |> advance() |> Map.put("source", "auto")
        state = put_in(state, ["generation", "status"], "succeeded")
        updates = %{"title" => title, "title_state" => state}

        with :ok <- SessionFiles.update_metadata_inside(directory, id, updates) do
          publish(directory, id, Map.merge(metadata, updates))
          :ok
        end
      else
        {:error, _} = error -> error
        _ -> {:error, :stale_title}
      end
    end)
  end

  def fail(directory, id, claim, reason) do
    MutationServer.run(fn ->
      with {:ok, _metadata, state} <- current_claim(directory, id, claim) do
        state = state |> put_in(["generation", "status"], "failed")
        state = put_in(state, ["generation", "reason"], to_string(reason))
        SessionFiles.update_metadata_inside(directory, id, %{"title_state" => state})
      end
    end)
  end

  @doc false
  def branch_changed_inside(
        %{path: path, session_id: id, storage_mod: Sigma.Session.Storage.JsonlFile},
        branch_entry_ids,
        opts
      )
      when is_binary(path) do
    directory = Path.dirname(path)

    case read(directory, id) do
      {:ok,
       %{
         "title_state" =>
           %{"generation" => %{"status" => "pending", "source_ref" => source}} = state
       }} ->
        if source in branch_entry_ids do
          :ok
        else
          owners = owner_registrations(state)

          with :ok <- invalidate_pending_inside(directory, id, state, opts) do
            cancel(directory, id)
            cancel_owners(owners)
            :ok
          end
        end

      {:ok, _metadata} ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, _reason} = error ->
        error
    end
  rescue
    exception -> {:error, {:file_mutation_failed, exception.__struct__}}
  catch
    kind, reason -> {:error, {:file_mutation_failed, kind, reason}}
  end

  def branch_changed_inside(_identity, _branch_entry_ids, _opts), do: :ok

  @doc false
  def invalidate_inside(directory, id) do
    cancel(directory, id)

    case read(directory, id) do
      {:ok, %{"title_state" => %{"generation" => %{"status" => "pending"}} = state}} ->
        cancel_owner(state)
        invalidate_pending_inside(directory, id, state, [])

      _ ->
        :ok
    end
  end

  defp invalidate_pending_inside(directory, id, state, opts) do
    state = state |> advance() |> cancel_generation()
    SessionFiles.update_metadata_inside(directory, id, %{"title_state" => state}, opts)
  end

  @doc false
  def invalidate_directory_inside(directory) do
    Path.wildcard(Path.join(directory, "*.meta.json"))
    |> Enum.each(fn path -> invalidate_inside(directory, Path.basename(path, ".meta.json")) end)
  end

  def source_text(%{role: :user, content: content} = message) do
    metadata = Map.get(message, :metadata) || %{}

    internal =
      Enum.any?(
        [
          :host_feedback,
          :hook_feedback,
          :retry_of_turn_id,
          :internal,
          :heartbeat,
          :system_injected,
          :collaboration,
          :goal_instruction,
          :goal_continuation,
          :automatic_recovery,
          :continuation_id
        ],
        fn key ->
          Map.get(metadata, key, Map.get(metadata, to_string(key))) not in [nil, false]
        end
      )

    original =
      Map.get(metadata, :original_user_text, Map.get(metadata, "original_user_text", content))

    text = text_content(original) |> String.trim()

    if internal or text == "" or
         Regex.match?(~r/^\/(?:compact|reset|new|help|model|reload[-_]tools)(?:\s.*)?$/us, text),
       do: nil,
       else: truncate(text)
  end

  def source_text(_message), do: nil

  def truncate(text) do
    text
    |> String.graphemes()
    |> Enum.take(2_000)
    |> Enum.reduce_while("", fn grapheme, acc ->
      if byte_size(acc) + byte_size(grapheme) <= 8_192,
        do: {:cont, acc <> grapheme},
        else: {:halt, acc}
    end)
  end

  def uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x4000)
    d = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    <<a::32, b::16, c::16, d::16, e::48>>
    |> Base.encode16(case: :lower)
    |> then(fn value ->
      Enum.map_join([{0, 8}, {8, 4}, {12, 4}, {16, 4}, {20, 12}], "-", fn {start, length} ->
        String.slice(value, start, length)
      end)
    end)
  end

  defp text_content(content) when is_binary(content), do: content

  defp text_content(content) when is_list(content),
    do:
      Enum.map_join(content, "\n", fn
        %{type: :text, text: text} -> text
        %{"type" => "text", "text" => text} -> text
        _ -> ""
      end)

  defp text_content(_), do: ""

  defp read_for_manual(directory, id) do
    with {:ok, journal} <- SessionFiles.jsonl_path(directory, id),
         true <- File.regular?(journal) do
      case read(directory, id) do
        {:error, :enoent} -> {:ok, %{}}
        result -> result
      end
    else
      false -> {:error, :enoent}
      error -> error
    end
  end

  defp current_claim(directory, id, claim) do
    with {:ok, metadata} <- read(directory, id),
         state when is_map(state) <- metadata["title_state"],
         true <- state["incarnation"] == claim["incarnation"],
         true <- state["revision"] == claim["generation"]["expected_revision"],
         %{"status" => "pending", "id" => generation_id} <- state["generation"],
         true <- generation_id == claim["generation"]["id"] do
      {:ok, metadata, state}
    else
      {:error, _} = error -> error
      _ -> {:error, :stale_title}
    end
  end

  defp selected_source(writer, entry_id) do
    with {:ok, journal} <- Writer.selected_journal(writer),
         {:ok, snapshot} <-
           Sigma.Session.Journal.replay(journal.entries, leaf_id: journal.leaf_id),
         true <- entry_id in snapshot.branch_entry_ids do
      :ok
    else
      _ -> {:error, :source_not_selected}
    end
  end

  defp advance(state), do: Map.update!(state, "revision", &(&1 + 1))

  defp cancel_generation(state) do
    if get_in(state, ["generation", "status"]) == "pending",
      do: put_in(state, ["generation", "status"], "cancelled"),
      else: state
  end

  defp cancel_owner(state), do: state |> owner_registrations() |> cancel_owners()

  defp owner_registrations(state) do
    case get_in(state, ["generation", "owner"]) do
      owner when is_binary(owner) ->
        Registry.lookup(Sigma.Session.TitleRegistry, {:owner, owner})

      _ ->
        []
    end
  end

  defp cancel_owners(owners) do
    Enum.each(owners, fn {pid, _} -> send(pid, :title_cancel) end)
  end

  defp cancel(directory, id),
    do: GenServer.cast(Sigma.Session.Titles.Coordinator, {:cancel, Path.expand(directory), id})

  defp publish(directory, id, metadata, initialized? \\ false) do
    directory = Path.expand(directory)

    payload =
      Map.merge(public(metadata), %{
        "sessionId" => id,
        "sessionsDirectory" => directory
      })

    Registry.dispatch(Sigma.Session.TitleRegistry, directory, fn subscribers ->
      Enum.each(subscribers, fn {pid, notify_initialization?} ->
        if initialized? and notify_initialization? do
          send(pid, {:session_title_initialized, directory, id, payload["titleIncarnation"]})
        end

        send(pid, {:session_title_updated, payload})
      end)
    end)
  end
end
