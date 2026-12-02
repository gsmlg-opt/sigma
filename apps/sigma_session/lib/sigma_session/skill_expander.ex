defmodule Sigma.Session.SkillExpander do
  @moduledoc "Unified local and configured-remote Skill expansion boundary."

  alias Sigma.Session.SlashCommands
  alias Sigma.Session.Skills.RemoteAdapter

  @spec expand(binary(), keyword()) ::
          :not_command | {:ok, binary() | map()} | {:error, binary()}
  def expand(text, opts \\ []) when is_binary(text) and is_list(opts) do
    plugin_preparer = Keyword.get(opts, :plugin_preparer)

    SlashCommands.expand(
      text,
      Keyword.put(opts, :remote_preparer, fn reference, arguments, prepare_opts ->
        if String.starts_with?(reference, "plugin:") and is_function(plugin_preparer, 3) do
          plugin_preparer.(reference, arguments, prepare_opts)
        else
          case RemoteAdapter.prepare(reference, arguments, prepare_opts) do
            {:ok, expansion} -> {:ok, expansion}
            {:error, error} -> {:error, error.message}
          end
        end
      end)
    )
  end
end
