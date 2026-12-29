defmodule Sigma.Agent.Backplane.NativeTools do
  @moduledoc false

  alias Backplane.AgentRuntime.{Codex, Error}
  alias Sigma.Agent.Backplane.{ToolPostHooks, TurnDiffDecorator}
  alias Sigma.Ai.Providers.OpenAIResponses

  @discovery_names ~w(tool_search)
  @environment_names ~w(wait_for_environment)
  @async_names ~w(request_user_input_async send_message_to_user_async)
  @mcp_names ~w(list_mcp_resources list_mcp_resource_templates read_mcp_resource mcp_events)
  @plugin_names ~w(list_available_plugins_to_install request_plugin_install)
  @skill_names ~w(skills::list skills::read skills::search skills::create)
  @memory_names ~w(memories::add_ad_hoc_note memories::list memories::read memories::search)
  @history_names ~w(history::list_windows history::list_items history::read_item history::search_contents)
  @note_names ~w(notes::list_files_by_prefix notes::read_file notes::search_contents notes::append_to_file notes::write_file)
  @goal_names ~w(get_goal create_goal update_goal)
  @board_names ~w(collaboration::create_channel collaboration::get_channels collaboration::list_threads collaboration::search_posts collaboration::read_thread collaboration::read_post collaboration::subscribe collaboration::unsubscribe collaboration::post)
  @names ~w(exec_command write_stdin apply_patch update_plan view_image clock::curr_time clock::sleep exec wait request_user_input get_context_remaining new_context)
  @code_mode_names ~w(exec wait)
  @local_coding_names ~w(exec_command write_stdin apply_patch)
  @coding_names @local_coding_names ++ @code_mode_names

  def names, do: @names

  def names(provider, model, options) do
    %{direct: direct, nested: nested} = coding_tools(provider, model, options)
    Enum.filter(@names, &(&1 not in @coding_names or &1 in direct or &1 in nested))
  end

  @doc "Effective coding tools before session-specific selection, shared with Settings."
  def coding_tools(OpenAIResponses, model, options) do
    {format, source} = OpenAIResponses.custom_tool_support(model, options)

    # Runtime's patch contract takes raw patch text, never JSON function arguments.
    patch? = format != :none and model["applyPatchToolType"] != "function"
    local = if patch?, do: @local_coding_names, else: ~w(exec_command write_stdin)

    {mode, direct, nested} =
      cond do
        format == :none or model["toolMode"] == "direct" -> {:direct, local, []}
        model["toolMode"] == "code_mode_only" -> {:code_mode_only, @code_mode_names, local}
        true -> {:code_mode, local ++ @code_mode_names, local}
      end

    %{format: format, source: source, mode: mode, direct: direct, nested: nested}
  end

  def coding_tools(_provider, _model, _options) do
    %{
      format: :native,
      source: :provider,
      mode: :code_mode,
      direct: @coding_names,
      nested: @local_coding_names
    }
  end

  def async_names, do: @async_names
  def resource_names, do: @mcp_names
  def plugin_names, do: @plugin_names
  def discovery_names, do: @discovery_names
  def environment_names, do: @environment_names

  def skill_names do
    runtime = Backplane.AgentRuntime.Codex.ExtensionRuntime
    Code.ensure_loaded?(runtime)

    unsupported =
      for {name, capability} <- [
            {"skills::search", :skill_search_supported?},
            {"skills::create", :skill_create_supported?}
          ],
          not (function_exported?(runtime, capability, 0) and apply(runtime, capability, [])),
          do: name

    @skill_names -- unsupported
  end

  def memory_names, do: @memory_names
  def history_names, do: @history_names
  def note_names, do: @note_names
  def goal_names, do: @goal_names
  def board_names, do: @board_names
  def archive_names, do: @history_names ++ @note_names

  def profile(context, authority, hook_context, opts \\ []) do
    selected = Keyword.get(opts, :tools, @names)
    context = Map.put_new(context, :root?, true)

    with :ok <- validate_selection(selected, authority),
         {:ok, families} <- resource_family(selected, context, local_families(selected)),
         {:ok, families} <- extension_family(selected, context, families),
         {:ok, profile} <-
           build_profile(context, authority, families, selected, opts[:tool_mode]),
         {:ok, profile} <- TurnDiffDecorator.decorate(resource_context(profile, context), context) do
      ToolPostHooks.decorate(profile, hook_context)
    end
  end

  # Let Runtime project nested contracts and keep its direct-model-only tools
  # (History and Notes) visible. Collaboration is composed separately by the host.
  defp build_profile(context, authority, families, selected, mode) do
    if mode == :code_mode_only and Enum.all?(@code_mode_names, &(&1 in selected)) do
      targets = selected -- @code_mode_names

      with {:ok, base} <- configured(context, authority, families -- [:code_mode], targets),
           {:ok, profile} <-
             Codex.profile(
               :code_mode_only,
               Map.put(context, :code_mode_contracts, base.accepted),
               %{authority | grants: selected},
               tools: selected
             ) do
        {:ok, profile |> Map.put(:hosted_tools, base.hosted_tools) |> describe_nested_tools()}
      end
    else
      configured(context, authority, families, selected)
    end
  end

  defp configured(context, authority, families, selected) do
    Codex.profile(:configured, context, %{authority | grants: selected},
      families: families,
      tools: selected
    )
  end

  defp describe_nested_tools(profile) do
    signatures =
      for %{exposure: :code_mode_only} = tool <- profile.accepted do
        name = String.replace(tool.tool_name, "::", "__")

        if tool.input_kind == :custom do
          "tools.#{name}(raw string) — #{tool.description}"
        else
          "tools.#{name}(args) — #{tool.description}\nInput schema: #{Formata.JSON.encode!(tool.schema)}"
        end
      end

    update_in(profile.registry.tools["exec"].description, fn description ->
      Enum.join(
        [
          description,
          "Use await with the following nested tools. Return the result or emit it with text()."
          | signatures
        ],
        "\n"
      )
    end)
  end

  defp local_families(selected) do
    if Enum.any?(@code_mode_names, &(&1 in selected)),
      do: [:local, :interactive, :code_mode],
      else: [:local, :interactive]
  end

  defp extension_family(selected, context, families) do
    memory? = Enum.any?(selected, &(&1 in @memory_names))
    history? = Enum.any?(selected, &(&1 in @history_names))
    notes? = Enum.any?(selected, &(&1 in @note_names))
    goal? = Enum.any?(selected, &(&1 in @goal_names))
    board? = Enum.any?(selected, &(&1 in @board_names))

    if memory? or history? or notes? or goal? or board? or
         Enum.any?(selected, &(&1 in @skill_names)) do
      if is_pid(context[:extension_runtime]) and is_map(context[:session_binding]) and
           (not memory? or is_pid(context[:memory_resources])) and
           (not history? or is_map(context[:history_resources])) and
           (not notes? or is_pid(context[:notes_resources])) and
           (not goal? or (is_pid(context[:goal]) and is_map(context[:goal_binding]))) and
           (not board? or is_map(context[:message_board_resources])),
         do: {:ok, families ++ [:extensions]},
         else:
           {:error,
            Error.new(
              :validation,
              "extensions require trusted resource hosts and a Session binding"
            )}
    else
      {:ok, families}
    end
  end

  defp resource_family(selected, context, families) do
    cond do
      Enum.any?(selected, &(&1 in @mcp_names)) and
          not is_function(context[:mcp_clients], 0) ->
        {:error, Error.new(:validation, "MCP resources require a trusted client getter")}

      Enum.any?(selected, &(&1 in @plugin_names)) and not is_map(context[:plugin_resources]) ->
        {:error, Error.new(:validation, "plugins require a configured host")}

      Enum.any?(selected, &(&1 in (@mcp_names ++ @discovery_names ++ @plugin_names))) ->
        {:ok, families ++ [:dynamic]}

      true ->
        {:ok, families}
    end
  end

  defp resource_context(profile, context) do
    tools =
      Map.new(profile.registry.tools, fn {name, descriptor} ->
        case name do
          name when name in @mcp_names ->
            backend = Map.put(descriptor.backend_context, :mcp_clients, context.mcp_clients)
            {name, %{descriptor | backend_context: backend}}

          name when name in @plugin_names ->
            backend =
              Map.put(descriptor.backend_context, :plugin_resources, context.plugin_resources)

            {name, %{descriptor | backend_context: backend}}

          _ ->
            {name, descriptor}
        end
      end)

    %{profile | registry: %{profile.registry | tools: tools}}
  end

  defp validate_selection(selected, authority) do
    cond do
      not is_list(selected) or
          Enum.any?(
            selected,
            &(&1 not in (@names ++
                           @async_names ++
                           @mcp_names ++
                           @plugin_names ++
                           @discovery_names ++
                           @environment_names ++
                           @skill_names ++
                           @memory_names ++
                           @history_names ++ @note_names ++ @goal_names ++ @board_names))
          ) ->
        {:error, Error.new(:validation, "unsupported native tool selection")}

      Enum.any?(selected, &(&1 not in authority.grants)) ->
        {:error, Error.new(:forbidden, "native tools exceed caller grants")}

      true ->
        :ok
    end
  end
end
