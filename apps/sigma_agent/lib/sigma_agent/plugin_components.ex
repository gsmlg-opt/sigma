defmodule Sigma.Agent.PluginComponents do
  @moduledoc false

  alias Sigma.Session.RepoManager

  def preferences(config, workdir) do
    repo = if workdir, do: apply(RepoManager, :get_repo, [workdir])
    overrides = repo["plugin_component_overrides"] || %{}
    %{values: Map.merge(config["components"] || %{}, overrides), overrides: overrides}
  end

  def skill_key(record, name), do: key(record, ["skill", name])
  def mcp_key(record), do: key(record, ["mcp"])
  def skill_enabled?(values, key), do: Map.get(values, key, true) == true
  def mcp_enabled?(values, record), do: values[mcp_key(record)] == true

  defp key(record, part) do
    Formata.JSON.encode!([record["registry_url"], record["plugin_id"] | part])
  end
end
