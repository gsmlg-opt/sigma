defmodule Sigma.Session.ConfigEvents do
  @moduledoc "Agent-directory scoped configuration change notifications."
  alias Sigma.Session.ConfigManager

  def subscribe, do: subscribe(group())
  def subscribe_memory(path), do: subscribe({:memory_mode, Path.expand(path)})

  defp subscribe(group) do
    if Process.whereis(__MODULE__), do: :pg.join(__MODULE__, group, self())
    :ok
  end

  def broadcast, do: broadcast(group(), {:models_changed, ConfigManager.agent_dir()})

  def memory_mode_changed(path),
    do: broadcast({:memory_mode, Path.expand(path)}, :memory_mode_changed)

  defp broadcast(group, message) do
    if Process.whereis(__MODULE__) do
      Enum.each(:pg.get_members(__MODULE__, group), &send(&1, message))
    end

    :ok
  end

  defp group, do: {:configuration, ConfigManager.agent_dir()}
end
