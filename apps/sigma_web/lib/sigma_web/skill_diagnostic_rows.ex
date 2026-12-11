defmodule Sigma.Web.SkillDiagnosticRows do
  @moduledoc false

  def rows(diagnostics, local_scope) do
    diagnostics
    |> Enum.group_by(
      &owner(&1, local_scope),
      &Map.take(&1, [:path, :field, :message, :plugin_name])
    )
    |> Enum.map(fn {{key, name, source}, problems} ->
      %{
        id: "diagnostic-" <> Base.url_encode64(:erlang.term_to_binary(key), padding: false),
        name: name,
        source_label: source,
        from_plugin: source == "Plugin",
        diagnostics: Enum.uniq(problems),
        diagnostic_only: true,
        enabled: "Unavailable",
        invocation: "—",
        disable_model_invocation: "—",
        description: "",
        selectable: false,
        selected: false
      }
    end)
    |> Enum.sort_by(&{&1.name, &1.id})
  end

  defp owner(%{plugin_id: id, plugin_name: name, registry_url: registry, release_id: release}, _) do
    {{:plugin, registry, id, release}, name, "Plugin"}
  end

  defp owner(%{source_id: id, source_name: name}, _), do: {{:remote, id}, name, "Remote"}
  defp owner(%{source: :plugins}, _), do: {:plugins, "Installed plugins", "Plugin"}

  defp owner(%{path: path}, scope) when is_binary(path) and path not in ["", "."] do
    name =
      if Path.basename(path) == "SKILL.md",
        do: Path.basename(Path.dirname(path)),
        else: Path.basename(path)

    {{:file, scope, path}, name, scope}
  end

  defp owner(_, scope), do: {{:source, scope}, scope, scope}
end
