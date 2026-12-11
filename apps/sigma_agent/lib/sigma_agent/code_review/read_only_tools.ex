defmodule Sigma.Agent.CodeReview.ReadOnlyTools do
  @moduledoc """
  Structurally read-only Git and workspace file inspection tools for standalone
  code review sessions.

  These tools replace general shell execution (`exec_command` / `write_stdin`)
  for independent reviewers so a review agent can inspect surrounding files,
  search references, and query Git history/diffs without any ability to mutate
  the parent workspace or read through symlinks escaping the repository root.
  """

  alias Sigma.Coding.{GitWorkspace, GitWorktree}

  @max_read_bytes 128_000
  @max_read_lines 500
  @max_list_entries 500
  @max_search_bytes 64_000
  @max_git_bytes 128_000
  @git_timeout_ms 10_000

  @doc "Returns the list of read-only tool modules exposed to standalone reviewers."
  @spec all() :: [module()]
  def all do
    [
      __MODULE__.ReadFile,
      __MODULE__.ListFiles,
      __MODULE__.SearchFiles,
      __MODULE__.GitInspect
    ]
  end

  @doc "Returns the canonical tool names of all read-only reviewer tools."
  @spec names() :: [String.t()]
  def names, do: Enum.map(all(), & &1.name())

  @doc false
  def resolve_confined_path(cwd, rel_path) when is_binary(cwd) and is_binary(rel_path) do
    trimmed = String.trim(rel_path)

    cond do
      trimmed == "" ->
        {:error, "Path is required."}

      String.contains?(trimmed, <<0>>) ->
        {:error, "Invalid path."}

      Path.type(trimmed) == :absolute ->
        {:error, "Path must be relative to the repository root."}

      Enum.member?(Path.split(trimmed), "..") ->
        {:error, "Path cannot traverse above the repository root."}

      true ->
        root = canonical_dir(cwd)
        full = Path.expand(trimmed, root)
        parent = canonical_dir(Path.dirname(full))

        if (full == root or String.starts_with?(full, root <> "/")) and
             (parent == root or String.starts_with?(parent, root <> "/")) do
          {:ok, %{root: root, full: full, rel: Path.relative_to(full, root)}}
        else
          {:error, "Path escapes the repository boundary."}
        end
    end
  end

  def resolve_confined_path(_, _), do: {:error, "Path is required."}

  @doc false
  def valid_git_ref?(ref) when is_binary(ref) do
    trimmed = String.trim(ref)

    trimmed != "" and
      byte_size(trimmed) <= 256 and
      not String.starts_with?(trimmed, "-") and
      not String.contains?(trimmed, ["\0", "\n", "\r", " ", "\t"])
  end

  def valid_git_ref?(_), do: false

  @doc false
  def ok_text(text, details \\ %{}) do
    {:ok, %{content: [%{type: :text, text: text}], details: details}}
  end

  @doc false
  def read_bounded_lines(content, start_line, end_line) do
    lines = String.split(content, "\n")
    lines = if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines
    total = length(lines)

    from_ln = max(normalize_pos_int(start_line, 1), 1)
    default_to = min(from_ln + @max_read_lines - 1, max(total, 1))
    to_ln = min(normalize_pos_int(end_line, default_to), from_ln + @max_read_lines - 1)

    slice =
      lines
      |> Enum.slice((from_ln - 1)..(to_ln - 1)//1)
      |> Enum.with_index(from_ln)
      |> Enum.map_join("\n", fn {line, num} -> "#{num}: #{line}" end)

    truncated? = to_ln < total
    {slice, total, from_ln, min(to_ln, total), truncated?}
  end

  @doc false
  def max_read_bytes, do: @max_read_bytes
  @doc false
  def max_list_entries, do: @max_list_entries
  @doc false
  def max_search_bytes, do: @max_search_bytes
  @doc false
  def max_git_bytes, do: @max_git_bytes
  @doc false
  def git_timeout_ms, do: @git_timeout_ms

  defp normalize_pos_int(n, _default) when is_integer(n) and n > 0, do: n
  defp normalize_pos_int(_, default), do: default

  defp canonical_dir(path) do
    GitWorktree.canonical_path(path) || Path.expand(path)
  end

  # --- Tool 1: review_read_file ---

  defmodule ReadFile do
    @moduledoc false
    @behaviour Sigma.Coding.Tool

    alias Sigma.Agent.CodeReview.ReadOnlyTools
    alias Sigma.Coding.GitWorkspace

    @impl true
    def name, do: "review_read_file"

    @impl true
    def description do
      "Read a repository file (or a specific Git ref version of it) in read-only mode. Symlinks return their link target text rather than following targets outside the repository."
    end

    @impl true
    def metadata, do: %{effect: :read, concurrency: :shared}

    @impl true
    def schema do
      %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Repository-relative path to inspect."
          },
          "ref" => %{
            "type" => "string",
            "description" =>
              "Optional Git ref (commit SHA or branch) to read from instead of the working tree."
          },
          "start_line" => %{
            "type" => "integer",
            "description" => "Optional 1-based starting line number."
          },
          "end_line" => %{
            "type" => "integer",
            "description" => "Optional 1-based ending line number (capped at 500 lines per call)."
          }
        },
        "required" => ["path"],
        "additionalProperties" => false
      }
    end

    @impl true
    def execute(_tool_call_id, params, opts) do
      cwd = Keyword.fetch!(opts, :cwd)
      path = Map.get(params, "path") || Map.get(params, :path)
      ref = Map.get(params, "ref") || Map.get(params, :ref)
      start_line = Map.get(params, "start_line") || Map.get(params, :start_line)
      end_line = Map.get(params, "end_line") || Map.get(params, :end_line)

      with {:ok, resolved} <- ReadOnlyTools.resolve_confined_path(cwd, path) do
        if is_binary(ref) and String.trim(ref) != "" do
          read_from_git_ref(resolved.root, String.trim(ref), resolved.rel, start_line, end_line)
        else
          read_from_working_tree(resolved.root, resolved.rel, start_line, end_line)
        end
      end
    end

    defp read_from_git_ref(root, ref, rel, start_line, end_line) do
      if ReadOnlyTools.valid_git_ref?(ref) do
        case GitWorkspace.run_git(
               root,
               ["-c", "core.quotepath=false", "show", "#{ref}:#{rel}"],
               timeout_ms: ReadOnlyTools.git_timeout_ms(),
               max_bytes: ReadOnlyTools.max_read_bytes()
             ) do
          {:ok, data, 0} ->
            format_file_content(rel, data, start_line, end_line, false, %{ref: ref})

          {:truncated, partial} ->
            format_file_content(rel, partial, start_line, end_line, true, %{ref: ref})

          {:ok, out, _code} ->
            {:error, "Could not read #{ref}:#{rel}: #{String.trim(out)}"}

          {:error, reason} ->
            {:error, "Git read failed: #{inspect(reason)}"}
        end
      else
        {:error, "Invalid Git ref."}
      end
    end

    defp read_from_working_tree(root, rel, start_line, end_line) do
      limit = ReadOnlyTools.max_read_bytes()

      case GitWorkspace.read_worktree_entry(root, rel, limit + 1) do
        {:ok, :symlink, target} ->
          ReadOnlyTools.ok_text("Symlink #{rel} (mode 120000) -> #{target}", %{
            path: rel,
            file_type: :symlink,
            target: target
          })

        {:ok, :regular, data} ->
          if binary_bytes?(data) do
            {:error, "Binary file cannot be displayed as text: #{rel}"}
          else
            truncated? = byte_size(data) > limit
            clipped = binary_part(data, 0, min(byte_size(data), limit))
            format_file_content(rel, clipped, start_line, end_line, truncated?, %{})
          end

        {:error, reason} ->
          {:error, "Could not read file #{rel}: #{inspect(reason)}"}
      end
    end

    defp binary_bytes?(data) do
      sample = binary_part(data, 0, min(byte_size(data), 8_192))
      :binary.match(sample, <<0>>) != :nomatch
    end

    defp format_file_content(rel, data, start_line, end_line, byte_truncated?, extra) do
      {slice, total, from_ln, to_ln, line_truncated?} =
        ReadOnlyTools.read_bounded_lines(data, start_line, end_line)

      suffix =
        if byte_truncated? or line_truncated?,
          do: "\n... (showing lines #{from_ln}-#{to_ln} of #{total})",
          else: ""

      ReadOnlyTools.ok_text(
        "File: #{rel}\n#{slice}#{suffix}",
        Map.merge(extra, %{
          path: rel,
          total_lines: total,
          start_line: from_ln,
          end_line: to_ln,
          truncated: byte_truncated? or line_truncated?
        })
      )
    end
  end

  # --- Tool 2: review_list_files ---

  defmodule ListFiles do
    @moduledoc false
    @behaviour Sigma.Coding.Tool

    alias Sigma.Agent.CodeReview.ReadOnlyTools
    alias Sigma.Coding.GitWorkspace

    @impl true
    def name, do: "review_list_files"

    @impl true
    def description do
      "List repository files (optionally filtered by a relative path prefix) in read-only mode."
    end

    @impl true
    def metadata, do: %{effect: :read, concurrency: :shared}

    @impl true
    def schema do
      %{
        "type" => "object",
        "properties" => %{
          "path_prefix" => %{
            "type" => "string",
            "description" => "Optional repository-relative path prefix filter."
          },
          "limit" => %{
            "type" => "integer",
            "description" => "Maximum number of file paths to return (1..500)."
          }
        },
        "additionalProperties" => false
      }
    end

    @impl true
    def execute(_tool_call_id, params, opts) do
      cwd = Keyword.fetch!(opts, :cwd)
      prefix = Map.get(params, "path_prefix") || Map.get(params, :path_prefix) || ""
      limit = Map.get(params, "limit") || Map.get(params, :limit) || 200
      bounded_limit = limit |> max(1) |> min(ReadOnlyTools.max_list_entries())

      with {:ok, %{files: files}} <- GitWorkspace.list_files(cwd) do
        normalized_prefix = prefix |> to_string() |> String.trim() |> String.trim_leading("./")

        filtered =
          if normalized_prefix == "" do
            files
          else
            Enum.filter(files, fn path ->
              path == normalized_prefix or
                String.starts_with?(path, String.trim_trailing(normalized_prefix, "/") <> "/")
            end)
          end

        shown = Enum.take(filtered, bounded_limit)
        truncated? = length(filtered) > bounded_limit

        body =
          case shown do
            [] -> "(No matching files)"
            list -> Enum.join(list, "\n")
          end

        footer =
          if truncated?,
            do: "\n... (#{length(filtered) - bounded_limit} more files omitted)",
            else: ""

        ReadOnlyTools.ok_text(body <> footer, %{
          total: length(filtered),
          returned: length(shown),
          truncated: truncated?
        })
      end
    end
  end

  # --- Tool 3: review_search_files ---

  defmodule SearchFiles do
    @moduledoc false
    @behaviour Sigma.Coding.Tool

    alias Sigma.Agent.CodeReview.ReadOnlyTools
    alias Sigma.Coding.GitWorkspace

    @impl true
    def name, do: "review_search_files"

    @impl true
    def description do
      "Search repository files for a literal string (or pattern) in read-only mode."
    end

    @impl true
    def metadata, do: %{effect: :read, concurrency: :shared}

    @impl true
    def schema do
      %{
        "type" => "object",
        "properties" => %{
          "query" => %{
            "type" => "string",
            "description" => "Text pattern to search for."
          },
          "path" => %{
            "type" => "string",
            "description" =>
              "Optional repository-relative file or directory path to scope the search."
          },
          "regex" => %{
            "type" => "boolean",
            "description" =>
              "Treat query as an extended regular expression instead of a literal string."
          }
        },
        "required" => ["query"],
        "additionalProperties" => false
      }
    end

    @impl true
    def execute(_tool_call_id, params, opts) do
      cwd = Keyword.fetch!(opts, :cwd)
      query = Map.get(params, "query") || Map.get(params, :query)
      path = Map.get(params, "path") || Map.get(params, :path)
      regex? = Map.get(params, "regex") == true or Map.get(params, :regex) == true

      cond do
        not is_binary(query) or query == "" ->
          {:error, "Search query is required."}

        String.contains?(query, <<0>>) ->
          {:error, "Invalid search query."}

        true ->
          with {:ok, pathspec_args} <- validate_optional_pathspec(cwd, path) do
            mode_flag = if regex?, do: "-E", else: "-F"

            args =
              [
                "-c",
                "core.quotepath=false",
                "grep",
                "-n",
                "--no-color",
                "-I",
                "--no-textconv",
                mode_flag,
                "-e",
                query
              ] ++ pathspec_args

            case GitWorkspace.run_git(cwd, args,
                   timeout_ms: ReadOnlyTools.git_timeout_ms(),
                   max_bytes: ReadOnlyTools.max_search_bytes()
                 ) do
              {:ok, out, 0} ->
                ReadOnlyTools.ok_text(out, %{truncated: false})

              {:ok, "", 1} ->
                ReadOnlyTools.ok_text("(No matches found)", %{matches: 0, truncated: false})

              {:truncated, partial} ->
                ReadOnlyTools.ok_text(
                  partial <> "\n... (search output truncated)",
                  %{truncated: true}
                )

              {:ok, out, _code} ->
                {:error, "Search failed: #{String.trim(out)}"}

              {:error, reason} ->
                {:error, "Search failed: #{inspect(reason)}"}
            end
          end
      end
    end

    defp validate_optional_pathspec(_cwd, nil), do: {:ok, []}
    defp validate_optional_pathspec(_cwd, ""), do: {:ok, []}

    defp validate_optional_pathspec(cwd, path) when is_binary(path) do
      with {:ok, %{rel: rel}} <- ReadOnlyTools.resolve_confined_path(cwd, path) do
        {:ok, ["--", ":(literal)" <> rel]}
      end
    end
  end

  # --- Tool 4: review_git_inspect ---

  defmodule GitInspect do
    @moduledoc false
    @behaviour Sigma.Coding.Tool

    alias Sigma.Agent.CodeReview.ReadOnlyTools
    alias Sigma.Coding.GitWorkspace

    @impl true
    def name, do: "review_git_inspect"

    @impl true
    def description do
      "Run an allowlisted read-only Git inspection command (status, diff, show, log, or blame) with GIT_OPTIONAL_LOCKS=0."
    end

    @impl true
    def metadata, do: %{effect: :read, concurrency: :shared}

    @impl true
    def schema do
      %{
        "type" => "object",
        "properties" => %{
          "operation" => %{
            "type" => "string",
            "enum" => ["status", "diff", "show", "log", "blame"],
            "description" => "Read-only Git operation to execute."
          },
          "ref" => %{
            "type" => "string",
            "description" =>
              "Optional Git commit SHA, branch, or ref (for show, log, blame, or diff)."
          },
          "base_ref" => %{
            "type" => "string",
            "description" =>
              "Optional base ref for `diff` (compares base_ref...ref or base_ref...HEAD)."
          },
          "path" => %{
            "type" => "string",
            "description" =>
              "Optional repository-relative path filter (always treated as a literal pathspec)."
          },
          "cached" => %{
            "type" => "boolean",
            "description" =>
              "When operation is `diff`, inspect staged index changes (`--cached`)."
          },
          "limit" => %{
            "type" => "integer",
            "description" => "When operation is `log`, max commits to show (1..50, default 15)."
          }
        },
        "required" => ["operation"],
        "additionalProperties" => false
      }
    end

    @impl true
    def execute(_tool_call_id, params, opts) do
      cwd = Keyword.fetch!(opts, :cwd)
      op = Map.get(params, "operation") || Map.get(params, :operation)

      with {:ok, args} <- build_git_args(cwd, op, params) do
        case GitWorkspace.run_git(cwd, ["-c", "core.quotepath=false" | args],
               timeout_ms: ReadOnlyTools.git_timeout_ms(),
               max_bytes: ReadOnlyTools.max_git_bytes()
             ) do
          {:ok, out, 0} ->
            text = if String.trim(out) == "", do: "(Empty output)", else: out
            ReadOnlyTools.ok_text(text, %{operation: op, truncated: false})

          {:truncated, partial} ->
            ReadOnlyTools.ok_text(
              partial <> "\n... (git output truncated)",
              %{operation: op, truncated: true}
            )

          {:ok, out, _code} ->
            {:error, "git #{op} failed: #{String.trim(out)}"}

          {:error, reason} ->
            {:error, "git #{op} failed: #{inspect(reason)}"}
        end
      end
    end

    defp build_git_args(_cwd, "status", _params) do
      {:ok, ["status", "--porcelain=v1", "-uall"]}
    end

    defp build_git_args(cwd, "diff", params) do
      cached? = Map.get(params, "cached") == true
      base_ref = opt_string(params, "base_ref")
      ref = opt_string(params, "ref")
      path = opt_string(params, "path")

      with :ok <- validate_opt_ref(base_ref),
           :ok <- validate_opt_ref(ref),
           {:ok, path_args} <- opt_pathspec(cwd, path) do
        range_args =
          cond do
            cached? -> ["--cached"]
            base_ref && ref -> ["#{base_ref}...#{ref}"]
            base_ref -> ["#{base_ref}...HEAD"]
            ref -> [ref]
            true -> []
          end

        {:ok,
         ["diff", "--no-ext-diff", "--no-textconv", "--no-color", "-M"] ++ range_args ++ path_args}
      end
    end

    defp build_git_args(cwd, "show", params) do
      ref = opt_string(params, "ref") || "HEAD"
      path = opt_string(params, "path")

      with :ok <- validate_req_ref(ref),
           {:ok, path_args} <- opt_pathspec(cwd, path) do
        {:ok,
         ["show", "--no-ext-diff", "--no-textconv", "--no-color", "-M", "--stat", "--patch", ref] ++
           path_args}
      end
    end

    defp build_git_args(cwd, "log", params) do
      ref = opt_string(params, "ref")
      path = opt_string(params, "path")
      raw_limit = Map.get(params, "limit") || Map.get(params, :limit) || 15
      limit = if is_integer(raw_limit), do: raw_limit |> max(1) |> min(50), else: 15

      with :ok <- validate_opt_ref(ref),
           {:ok, path_args} <- opt_pathspec(cwd, path) do
        ref_args = if ref, do: [ref], else: []

        {:ok,
         ["log", "--no-color", "--oneline", "-n", Integer.to_string(limit)] ++
           ref_args ++ path_args}
      end
    end

    defp build_git_args(cwd, "blame", params) do
      ref = opt_string(params, "ref")
      path = opt_string(params, "path")

      with :ok <- validate_opt_ref(ref),
           true <- (is_binary(path) and path != "") or {:error, "blame requires a path."},
           {:ok, %{rel: rel}} <- ReadOnlyTools.resolve_confined_path(cwd, path) do
        ref_args = if ref, do: [ref], else: []
        {:ok, ["blame"] ++ ref_args ++ ["--", rel]}
      end
    end

    defp build_git_args(_cwd, other, _params) do
      {:error, "Unsupported read-only git operation: #{inspect(other)}"}
    end

    defp opt_string(params, key) do
      case Map.get(params, key) || Map.get(params, String.to_atom(key)) do
        val when is_binary(val) ->
          trimmed = String.trim(val)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end
    end

    defp validate_opt_ref(nil), do: :ok
    defp validate_opt_ref(ref), do: validate_req_ref(ref)

    defp validate_req_ref(ref) do
      if ReadOnlyTools.valid_git_ref?(ref), do: :ok, else: {:error, "Invalid Git ref."}
    end

    defp opt_pathspec(_cwd, nil), do: {:ok, []}

    defp opt_pathspec(cwd, path) do
      with {:ok, %{rel: rel}} <- ReadOnlyTools.resolve_confined_path(cwd, path) do
        {:ok, ["--", ":(literal)" <> rel]}
      end
    end
  end
end
