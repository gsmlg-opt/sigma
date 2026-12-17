defmodule Sigma.Agent.Memory do
  @moduledoc """
  Effective memory preferences shared by Web, Protocol V1 and the turn runtime.

  Session modes only narrow global preferences. Managed children use the root
  journal's metadata. Automatic generation is independent of tool availability.
  """

  alias Sigma.Agent.Backplane.{LocalMemory, MemoryCapture, NativeTools}
  alias Sigma.Session.{ConfigEvents, ConfigManager, SessionFiles}

  @modes ~w(inherit read_only disabled)

  def settings(transcript_path \\ nil) do
    config = apply(ConfigManager, :memory_settings, [])
    mode = mode(transcript_path)

    %{
      mode: mode,
      enabled: config.enabled,
      base_url: config.base_url,
      use_memories: config.use_memories and mode != "disabled",
      generate_memories: config.enabled and config.generate_memories and mode == "inherit"
    }
  end

  def mode(nil), do: "inherit"

  def mode(path) when is_binary(path) do
    with {:ok, data} <- File.read(Path.rootname(path, ".jsonl") <> ".meta.json"),
         {:ok, %{} = metadata} <- Formata.JSON.decode(data),
         mode when mode in @modes <- Map.get(metadata, "memory_mode", "inherit") do
      mode
    else
      {:error, :enoent} -> "inherit"
      _ -> "disabled"
    end
  end

  def set_mode(path, mode) when is_binary(path) and mode in @modes do
    with :ok <-
           apply(SessionFiles, :update_metadata, [
             Path.dirname(path),
             Path.basename(path, ".jsonl"),
             %{"memory_mode" => mode}
           ]) do
      apply(ConfigEvents, :memory_mode_changed, [path])
    end
  end

  def set_mode(_, _), do: {:error, :invalid_memory_mode}

  def status(path \\ nil) do
    config = settings(path)
    {capture, shared} = MemoryCapture.status(config.base_url)

    %{
      "mode" => config.mode,
      "enabled" => config.enabled,
      "useMemories" => config.use_memories,
      "generateMemories" => config.generate_memories,
      "capture" => capture,
      "shared" => shared,
      "distillation" => "managed_by_backplane"
    }
  end

  def read, do: LocalMemory.summary(root())
  def reset(true), do: LocalMemory.reset(root())
  def reset(_), do: {:error, :confirmation_required}

  defp root, do: Path.join(apply(ConfigManager, :agent_dir, []), "memories")

  def native_names(%{use_memories: false}), do: []

  def native_names(%{mode: "read_only"}),
    do: NativeTools.memory_names() -- ["memories::add_ad_hoc_note"]

  def native_names(_), do: NativeTools.memory_names()

  def shared_tool?(%{enabled: true, use_memories: true, mode: "read_only"}, name),
    do: name in ~w(memory::search memory::get memory::recent)

  def shared_tool?(%{enabled: true, use_memories: true}, _name), do: true
  def shared_tool?(_, _), do: false
end
