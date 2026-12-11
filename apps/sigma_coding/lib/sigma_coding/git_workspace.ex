defmodule Sigma.Coding.GitWorkspace do
  @moduledoc """
  Bounded, read-only Git workspace inspection for Sigma sessions.

  All Git invocations run against the session's bound `cwd` with
  `GIT_OPTIONAL_LOCKS=0` and `core.quotepath=false` so status and diff queries
  never mutate repository locks, escape Unicode paths, or block indefinitely.
  """

  @default_timeout_ms 10_000
  @default_max_files 200
  @default_max_patch_bytes 64_000
  @default_max_patch_lines 800
  @default_max_file_bytes 512_000
  @default_max_list_files 5_000
  @binary_probe_bytes 8_192

  @type scope :: :staged | :unstaged | :untracked

  @type file_type :: :regular | :symlink | :other

  @type file_entry :: %{
          scope: scope(),
          path: String.t(),
          old_path: String.t() | nil,
          status_code: String.t(),
          status_label: String.t(),
          additions: non_neg_integer() | nil,
          deletions: non_neg_integer() | nil,
          binary: boolean(),
          large: boolean(),
          byte_size: non_neg_integer() | nil,
          file_type: file_type()
        }

  @type diff_line :: %{
          type: :meta | :hunk | :add | :del | :context,
          old_line: pos_integer() | nil,
          new_line: pos_integer() | nil,
          text: String.t()
        }

  @type summary :: %{
          status: :ok | :not_git_repo | :missing_directory | :error,
          cwd: String.t(),
          repo_root: String.t() | nil,
          branch: String.t() | nil,
          head_sha: String.t() | nil,
          empty_repo: boolean(),
          is_worktree: boolean(),
          staged: [file_entry()],
          unstaged: [file_entry()],
          untracked: [file_entry()],
          counts: %{
            staged: non_neg_integer(),
            unstaged: non_neg_integer(),
            untracked: non_neg_integer(),
            total_entries: non_neg_integer(),
            unique_files: non_neg_integer()
          },
          total_additions: non_neg_integer(),
          total_deletions: non_neg_integer(),
          truncated_files: boolean(),
          omitted_files: non_neg_integer(),
          fingerprint: String.t() | nil,
          error: String.t() | nil
        }

  @type patch_result :: %{
          status:
            :ok | :binary | :large | :truncated | :empty | :missing | :not_git_repo | :error,
          scope: scope(),
          path: String.t(),
          old_path: String.t() | nil,
          patch: String.t(),
          lines: [diff_line()],
          additions: non_neg_integer(),
          deletions: non_neg_integer(),
          truncated: boolean(),
          binary: boolean(),
          large: boolean(),
          byte_size: non_neg_integer() | nil,
          message: String.t() | nil
        }

  @doc """
  Returns a bounded Git workspace summary for `cwd`.

  Files with both staged and unstaged changes appear in both `:staged` and
  `:unstaged`. Patches are not loaded here; call `file_patch/4` on demand.
  """
  @spec summary(String.t(), keyword()) :: {:ok, summary()}
  def summary(cwd, opts \\ []) when is_binary(cwd) do
    expanded_cwd = Path.expand(cwd)
    max_files = Keyword.get(opts, :max_files, @default_max_files)
    max_file_bytes = Keyword.get(opts, :max_file_bytes, @default_max_file_bytes)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    if not File.dir?(expanded_cwd) do
      {:ok,
       empty_summary(:missing_directory, expanded_cwd, "Workspace directory does not exist.")}
    else
      case inspect_repo(expanded_cwd, timeout_ms) do
        {:ok, repo} ->
          build_summary(expanded_cwd, repo, max_files, max_file_bytes, timeout_ms)

        {:error, :not_git_repo} ->
          {:ok, empty_summary(:not_git_repo, expanded_cwd, nil)}

        {:error, reason} ->
          {:ok, empty_summary(:error, expanded_cwd, format_error(reason))}
      end
    end
  end

  @doc """
  Reads a bounded unified diff for one file in `:staged`, `:unstaged`, or `:untracked`.
  """
  @spec file_patch(String.t(), scope() | String.t(), String.t(), keyword()) ::
          {:ok, patch_result()}
  def file_patch(cwd, scope, path, opts \\ []) when is_binary(cwd) and is_binary(path) do
    expanded_cwd = Path.expand(cwd)
    scope = normalize_scope(scope)
    old_path = Keyword.get(opts, :old_path)
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_patch_bytes)
    max_lines = Keyword.get(opts, :max_lines, @default_max_patch_lines)
    max_file_bytes = Keyword.get(opts, :max_file_bytes, @default_max_file_bytes)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    cond do
      is_nil(scope) ->
        {:ok, error_patch(:unstaged, path, old_path, "Unsupported diff scope.")}

      not File.dir?(expanded_cwd) ->
        {:ok, error_patch(scope, path, old_path, "Workspace directory does not exist.")}

      not safe_relative_path?(path) or (is_binary(old_path) and not safe_relative_path?(old_path)) ->
        {:ok, error_patch(scope, path, old_path, "Invalid file path.")}

      true ->
        case inspect_repo(expanded_cwd, timeout_ms) do
          {:ok, repo} ->
            {:ok,
             read_file_patch(
               repo,
               scope,
               path,
               old_path,
               max_bytes,
               max_lines,
               max_file_bytes,
               timeout_ms
             )}

          {:error, :not_git_repo} ->
            {:ok,
             %{
               status: :not_git_repo,
               scope: scope,
               path: path,
               old_path: old_path,
               patch: "",
               lines: [],
               additions: 0,
               deletions: 0,
               truncated: false,
               binary: false,
               large: false,
               byte_size: nil,
               message: "Not a Git repository."
             }}

          {:error, reason} ->
            {:ok, error_patch(scope, path, old_path, format_error(reason))}
        end
    end
  end

  @doc """
  Resolves a Git ref (branch, tag, commit, HEAD) to a full 40-character SHA.
  """
  @spec resolve_ref(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve_ref(cwd, ref, opts \\ []) when is_binary(cwd) and is_binary(ref) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    case run_git(
           Path.expand(cwd),
           ["rev-parse", "--verify", "--end-of-options", "#{ref}^{commit}"],
           timeout_ms: timeout_ms
         ) do
      {:ok, output, 0} -> {:ok, String.trim(output)}
      {:ok, output, _code} -> {:error, {:invalid_ref, ref, String.trim(output)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Computes the merge-base SHA between `base_ref` and `head_ref` (defaults to `"HEAD"`).
  """
  @spec merge_base(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def merge_base(cwd, base_ref, head_ref \\ "HEAD", opts \\ [])
      when is_binary(cwd) and is_binary(base_ref) and is_binary(head_ref) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    case run_git(Path.expand(cwd), ["merge-base", base_ref, head_ref], timeout_ms: timeout_ms) do
      {:ok, output, 0} -> {:ok, String.trim(output)}
      {:ok, output, _code} -> {:error, {:merge_base_failed, base_ref, String.trim(output)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Lists tracked and unignored workspace files relative to `cwd`.

  Falls back to a bounded filesystem walk when `cwd` is not a Git repository.
  """
  @spec list_files(String.t(), keyword()) ::
          {:ok, %{files: [String.t()], truncated: boolean(), source: :git | :walk}}
          | {:error, term()}
  def list_files(cwd, opts \\ []) when is_binary(cwd) do
    expanded_cwd = Path.expand(cwd)
    max_files = Keyword.get(opts, :max_files, @default_max_list_files)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    if not File.dir?(expanded_cwd) do
      {:error, :missing_directory}
    else
      case run_git(
             expanded_cwd,
             [
               "-c",
               "core.quotepath=false",
               "ls-files",
               "--cached",
               "--others",
               "--exclude-standard",
               "-z"
             ],
             timeout_ms: timeout_ms,
             max_bytes: 4_000_000
           ) do
        {:ok, output, 0} ->
          all =
            output
            |> String.split(<<0>>, trim: true)
            |> Enum.uniq()

          {:ok,
           %{
             files: Enum.take(all, max_files),
             truncated: length(all) > max_files,
             source: :git
           }}

        {:truncated, output} ->
          all =
            output
            |> String.split(<<0>>, trim: true)
            |> Enum.drop(-1)
            |> Enum.uniq()

          {:ok, %{files: Enum.take(all, max_files), truncated: true, source: :git}}

        _ ->
          {files, truncated} = bounded_walk(expanded_cwd, max_files)
          {:ok, %{files: files, truncated: truncated, source: :walk}}
      end
    end
  end

  @doc """
  Fuzzy-searches tracked and unignored files in `cwd` (or bounded walk fallback
  for non-Git directories), preserving spaces and Unicode in relative paths.
  """
  @spec search_files(String.t(), String.t(), keyword()) ::
          {:ok, %{items: [map()], truncated: boolean(), source: :git | :walk, cwd: String.t()}}
          | {:error, term()}
  def search_files(cwd, query, opts \\ []) when is_binary(cwd) and is_binary(query) do
    limit = Keyword.get(opts, :limit, 30)

    with {:ok, %{files: files, truncated: truncated, source: source}} <- list_files(cwd, opts) do
      needle = query |> String.trim() |> String.downcase()

      matched =
        if needle == "" do
          files |> Enum.take(limit)
        else
          files
          |> Enum.reduce([], fn path, acc ->
            case fuzzy_score(path, needle) do
              nil -> acc
              score -> [{score, path} | acc]
            end
          end)
          |> Enum.sort_by(fn {score, path} -> {score, byte_size(path), path} end)
          |> Enum.take(limit)
          |> Enum.map(&elem(&1, 1))
        end

      items =
        Enum.map(matched, fn path ->
          dir =
            case Path.dirname(path) do
              "." -> ""
              other -> other
            end

          %{
            "path" => path,
            "name" => Path.basename(path),
            "dir" => dir
          }
        end)

      {:ok, %{items: items, truncated: truncated, source: source, cwd: Path.expand(cwd)}}
    end
  end

  defp fuzzy_score(path, needle) do
    down_path = String.downcase(path)
    down_name = path |> Path.basename() |> String.downcase()

    cond do
      down_name == needle -> 0
      String.starts_with?(down_name, needle) -> 1
      String.contains?(down_name, needle) -> 2
      String.starts_with?(down_path, needle) -> 3
      String.contains?(down_path, needle) -> 4
      subsequence_match?(down_path, needle) -> 5
      true -> nil
    end
  end

  defp subsequence_match?(haystack, needle) do
    do_subseq(String.graphemes(haystack), String.graphemes(needle))
  end

  defp do_subseq(_hay, []), do: true
  defp do_subseq([], _need), do: false
  defp do_subseq([h | ht], [n | nt]) when h == n, do: do_subseq(ht, nt)
  defp do_subseq([_ | ht], needle), do: do_subseq(ht, needle)

  @doc """
  Returns read-only Git worktree and upstream status for `cwd`.
  """
  @spec worktree_status(String.t(), keyword()) :: {:ok, map()}
  def worktree_status(cwd, opts \\ []) when is_binary(cwd) do
    expanded_cwd = Path.expand(cwd)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    if not File.dir?(expanded_cwd) do
      {:ok, %{status: :missing_directory, cwd: expanded_cwd, exists: false}}
    else
      case inspect_repo(expanded_cwd, timeout_ms) do
        {:ok, repo} ->
          clean? =
            case run_git(
                   repo.repo_root,
                   ["-c", "core.quotepath=false", "status", "--porcelain=v1", "-z", "-uall"],
                   timeout_ms: timeout_ms,
                   max_bytes: 512_000
                 ) do
              {:ok, "", 0} -> true
              {:ok, _, 0} -> false
              _ -> nil
            end

          upstream = upstream_ahead_behind(repo.repo_root, timeout_ms)

          {:ok,
           %{
             status: :ok,
             exists: true,
             cwd: expanded_cwd,
             repo_root: repo.repo_root,
             git_dir: repo.git_dir,
             git_common_dir: repo.git_common_dir,
             is_worktree: repo.is_worktree,
             branch: repo.branch,
             detached: repo.detached,
             head_sha: repo.head_sha,
             empty_repo: repo.empty_repo,
             clean: clean?,
             upstream: upstream[:upstream],
             ahead: upstream[:ahead],
             behind: upstream[:behind]
           }}

        {:error, :not_git_repo} ->
          {:ok, %{status: :not_git_repo, cwd: expanded_cwd, exists: true}}

        {:error, reason} ->
          {:ok, %{status: :error, cwd: expanded_cwd, exists: true, error: format_error(reason)}}
      end
    end
  end

  @doc """
  Lists local branch names in `cwd`.
  """
  @spec branches(String.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def branches(cwd, opts \\ []) when is_binary(cwd) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    case run_git(Path.expand(cwd), ["branch", "--format=%(refname:short)"],
           timeout_ms: timeout_ms
         ) do
      {:ok, output, 0} ->
        list =
          output
          |> String.split("\n", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))

        {:ok, list}

      {:ok, output, _code} ->
        {:error, String.trim(output)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Captures a read-only snapshot of Git HEAD, index, and working-tree state so
  callers can verify no files were written, staged, or committed.
  """
  @spec mutation_snapshot(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def mutation_snapshot(cwd, opts \\ []) when is_binary(cwd) do
    expanded_cwd = Path.expand(cwd)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    with {:ok, repo} <- inspect_repo(expanded_cwd, timeout_ms),
         {:ok, raw_status, 0} <-
           run_git(
             repo.repo_root,
             ["-c", "core.quotepath=false", "status", "--porcelain=v1", "-z", "-uall"],
             timeout_ms: timeout_ms,
             max_bytes: 4_000_000
           ) do
      index_hash =
        case File.read(Path.join(repo.git_dir, "index")) do
          {:ok, bytes} -> :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
          _ -> nil
        end

      {staged, unstaged, untracked} = parse_porcelain_z(raw_status)

      file_hashes =
        (staged ++ unstaged ++ untracked)
        |> Enum.map(& &1.path)
        |> Enum.uniq()
        |> Enum.sort()
        |> Map.new(fn rel ->
          digest =
            case read_worktree_entry(repo.repo_root, rel, :eof) do
              {:ok, _type, data} -> :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
              _ -> :missing_or_unreadable
            end

          {rel, digest}
        end)

      {:ok,
       %{
         head_sha: repo.head_sha,
         branch: repo.branch,
         index_hash: index_hash,
         status_raw_hash: :crypto.hash(:sha256, raw_status) |> Base.encode16(case: :lower),
         file_hashes: file_hashes
       }}
    end
  end

  @default_review_max_bytes 512_000

  @doc """
  Resolves a review target and prepares model-oriented diff input (distinct from
  the UI drawer's display-truncated patch previews).

  Supported targets:
  - `%{"type" => "uncommitted"}` (staged + unstaged + untracked files)
  - `%{"type" => "base_branch", "branch" => branch}` (diff from `merge-base(branch, HEAD)..HEAD`)
  - `%{"type" => "commit", "sha" => ref}` (resolved commit SHA)
  - `%{"type" => "custom", "instructions" => text, "scope" => scope_target}`
  """
  @spec review_input(String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def review_input(cwd, target, opts \\ []) when is_binary(cwd) and is_map(target) do
    expanded_cwd = Path.expand(cwd)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    max_bytes = Keyword.get(opts, :max_bytes, @default_review_max_bytes)

    if not File.dir?(expanded_cwd) do
      {:error, "Workspace directory does not exist."}
    else
      case inspect_repo(expanded_cwd, timeout_ms) do
        {:ok, repo} ->
          resolve_review_target(repo, normalize_review_target(target), max_bytes, timeout_ms)

        {:error, :not_git_repo} ->
          {:error, "Workspace is not a Git repository."}

        {:error, reason} ->
          {:error, "Could not inspect Git repository: #{format_error(reason)}"}
      end
    end
  end

  defp normalize_review_target(target) do
    type = to_string(target["type"] || target[:type] || "uncommitted")

    case type do
      "base_branch" ->
        %{
          "type" => "base_branch",
          "branch" => String.trim(to_string(target["branch"] || target[:branch] || ""))
        }

      "commit" ->
        %{
          "type" => "commit",
          "sha" => String.trim(to_string(target["sha"] || target[:sha] || ""))
        }

      "custom" ->
        scope = target["scope"] || target[:scope] || %{"type" => "uncommitted"}

        %{
          "type" => "custom",
          "instructions" =>
            String.trim(to_string(target["instructions"] || target[:instructions] || "")),
          "scope" => normalize_review_target(scope)
        }

      _ ->
        %{"type" => "uncommitted"}
    end
  end

  defp resolve_review_target(repo, %{"type" => "uncommitted"}, max_bytes, timeout_ms) do
    with {:ok, summary} <- build_summary(repo.repo_root, repo, 500, max_bytes, timeout_ms) do
      omitted = []

      omitted =
        if summary.truncated_files,
          do: ["File list exceeded 500 entries" | omitted],
          else: omitted

      budget_per_section = max(div(max_bytes, 3), 16_384)

      {staged_text, omitted} =
        read_review_git_diff(
          repo.repo_root,
          ["--cached", "-M"],
          budget_per_section,
          timeout_ms,
          "staged diff",
          omitted
        )

      {unstaged_text, omitted} =
        read_review_git_diff(
          repo.repo_root,
          ["-M"],
          budget_per_section,
          timeout_ms,
          "unstaged diff",
          omitted
        )

      {untracked_sections, omitted} =
        read_review_untracked_files(
          repo.repo_root,
          summary.untracked,
          budget_per_section,
          omitted
        )

      sections =
        []
        |> append_section("Staged Changes (index vs HEAD)", staged_text)
        |> append_section("Unstaged Changes (worktree vs index)", unstaged_text)
        |> append_section("Untracked New Files", untracked_sections)

      content =
        if sections == [],
          do: "(No uncommitted changes found in working tree or index.)",
          else: Enum.join(sections, "\n\n")

      head_short =
        if is_binary(repo.head_sha), do: String.slice(repo.head_sha, 0, 7), else: "unborn"

      {:ok,
       %{
         target: %{
           "type" => "uncommitted",
           "label" => "Uncommitted changes"
         },
         snapshot: %{
           "head_sha" => repo.head_sha,
           "branch" => repo.branch,
           "fingerprint" => summary.fingerprint,
           "snapshot_id" =>
             "#{repo.branch || "HEAD"}@#{head_short}##{summary.fingerprint || "clean"}",
           "input_complete" => omitted == [],
           "omitted_reasons" => Enum.reverse(omitted),
           "file_count" => summary.counts.unique_files
         },
         has_changes: summary.counts.total_entries > 0,
         content: content
       }}
    end
  end

  defp resolve_review_target(
         repo,
         %{"type" => "base_branch", "branch" => ""},
         _max_bytes,
         _timeout_ms
       ) do
    _ = repo
    {:error, "Base branch name is required."}
  end

  defp resolve_review_target(
         repo,
         %{"type" => "base_branch", "branch" => branch},
         max_bytes,
         timeout_ms
       ) do
    cond do
      repo.empty_repo or is_nil(repo.head_sha) ->
        {:error, "Repository has no commits yet (HEAD is unborn)."}

      true ->
        with {:ok, base_sha} <- resolve_ref(repo.repo_root, branch, timeout_ms: timeout_ms),
             {:ok, merge_base_sha} <-
               merge_base(repo.repo_root, branch, "HEAD", timeout_ms: timeout_ms) do
          {stat_out, _} =
            case run_git(
                   repo.repo_root,
                   [
                     "-c",
                     "core.quotepath=false",
                     "diff",
                     "--name-only",
                     "#{merge_base_sha}..HEAD"
                   ],
                   timeout_ms: timeout_ms
                 ) do
              {:ok, out, 0} -> {out, 0}
              _ -> {"", 1}
            end

          files = String.split(stat_out, "\n", trim: true)

          {diff_text, omitted} =
            read_review_git_diff(
              repo.repo_root,
              ["-M", "#{merge_base_sha}..HEAD"],
              max_bytes,
              timeout_ms,
              "branch diff #{branch}..HEAD",
              []
            )

          short_base = String.slice(merge_base_sha, 0, 7)
          short_head = String.slice(repo.head_sha, 0, 7)

          {:ok,
           %{
             target: %{
               "type" => "base_branch",
               "branch" => branch,
               "base_branch_sha" => base_sha,
               "merge_base_sha" => merge_base_sha,
               "label" => "Branch vs #{branch} (#{short_base}..#{short_head})"
             },
             snapshot: %{
               "head_sha" => repo.head_sha,
               "branch" => repo.branch,
               "merge_base_sha" => merge_base_sha,
               "fingerprint" => "#{short_base}..#{short_head}",
               "snapshot_id" => "#{short_base}..#{short_head}",
               "input_complete" => omitted == [],
               "omitted_reasons" => Enum.reverse(omitted),
               "file_count" => length(files)
             },
             has_changes: files != [] or String.trim(diff_text) != "",
             content:
               if(String.trim(diff_text) == "",
                 do:
                   "(No differences between merge-base #{merge_base_sha} of #{branch} and HEAD #{repo.head_sha}.)",
                 else:
                   "### Diff from merge-base #{merge_base_sha} (#{branch}) to HEAD #{repo.head_sha}\n\n" <>
                     diff_text
               )
           }}
        else
          {:error, {:invalid_ref, ref, _}} ->
            {:error, "Base branch '#{ref}' not found."}

          {:error, {:merge_base_failed, ref, msg}} ->
            {:error, "Could not compute merge-base with '#{ref}': #{msg}"}

          {:error, reason} ->
            {:error, format_error(reason)}
        end
    end
  end

  defp resolve_review_target(_repo, %{"type" => "commit", "sha" => ""}, _max_bytes, _timeout_ms) do
    {:error, "Commit SHA or ref is required."}
  end

  defp resolve_review_target(repo, %{"type" => "commit", "sha" => ref}, max_bytes, timeout_ms) do
    with {:ok, resolved_sha} <- resolve_ref(repo.repo_root, ref, timeout_ms: timeout_ms) do
      short_sha = String.slice(resolved_sha, 0, 7)

      files =
        case run_git(
               repo.repo_root,
               [
                 "-c",
                 "core.quotepath=false",
                 "diff-tree",
                 "--no-commit-id",
                 "--name-only",
                 "-r",
                 "--root",
                 resolved_sha
               ],
               timeout_ms: timeout_ms
             ) do
          {:ok, out, 0} -> String.split(out, "\n", trim: true)
          _ -> []
        end

      {show_text, omitted} =
        case run_git(
               repo.repo_root,
               [
                 "-c",
                 "core.quotepath=false",
                 "show",
                 "--no-color",
                 "-M",
                 "--format=medium",
                 "--stat",
                 "--patch",
                 resolved_sha
               ],
               timeout_ms: timeout_ms,
               max_bytes: max_bytes
             ) do
          {:ok, out, 0} ->
            {out, []}

          {:truncated, partial} ->
            {cleaned, _} = clip_bytes_cleanly(partial, max_bytes)

            {cleaned,
             ["Commit #{short_sha} diff exceeded #{format_bytes(max_bytes)} review input budget"]}

          {:ok, out, _code} ->
            {"", ["Could not read commit #{short_sha}: #{String.trim(out)}"]}

          {:error, reason} ->
            {"", ["Could not read commit #{short_sha}: #{format_error(reason)}"]}
        end

      {:ok,
       %{
         target: %{
           "type" => "commit",
           "sha" => ref,
           "resolved_sha" => resolved_sha,
           "label" => "Commit #{short_sha}"
         },
         snapshot: %{
           "head_sha" => repo.head_sha,
           "branch" => repo.branch,
           "resolved_sha" => resolved_sha,
           "fingerprint" => resolved_sha,
           "snapshot_id" => short_sha,
           "input_complete" => omitted == [],
           "omitted_reasons" => omitted,
           "file_count" => length(files)
         },
         has_changes: files != [] or String.trim(show_text) != "",
         content: show_text
       }}
    else
      {:error, {:invalid_ref, bad, _}} -> {:error, "Commit '#{bad}' could not be resolved."}
      {:error, reason} -> {:error, format_error(reason)}
    end
  end

  defp resolve_review_target(
         _repo,
         %{"type" => "custom", "instructions" => ""},
         _max_bytes,
         _timeout_ms
       ) do
    {:error, "Custom review instructions are required."}
  end

  defp resolve_review_target(
         repo,
         %{"type" => "custom", "instructions" => instructions, "scope" => scope},
         max_bytes,
         timeout_ms
       ) do
    safe_scope =
      if scope["type"] == "custom",
        do: %{"type" => "uncommitted"},
        else: scope

    with {:ok, scoped} <- resolve_review_target(repo, safe_scope, max_bytes, timeout_ms) do
      {:ok,
       %{
         target: %{
           "type" => "custom",
           "instructions" => instructions,
           "scope" => scoped.target,
           "label" => "Custom review · #{scoped.target["label"]}"
         },
         snapshot: scoped.snapshot,
         has_changes: scoped.has_changes,
         content: scoped.content
       }}
    end
  end

  defp read_review_git_diff(repo_root, extra_args, max_bytes, timeout_ms, label, omitted) do
    args = ["-c", "core.quotepath=false", "diff", "--no-color"] ++ extra_args

    case run_git(repo_root, args, timeout_ms: timeout_ms, max_bytes: max_bytes) do
      {:ok, out, 0} ->
        omitted =
          if binary_diff_output?(out),
            do: ["Binary file changes in #{label} cannot be read as text" | omitted],
            else: omitted

        {out, omitted}

      {:truncated, partial} ->
        {cleaned, _} = clip_bytes_cleanly(partial, max_bytes)
        {cleaned, ["#{label} exceeded #{format_bytes(max_bytes)} review input budget" | omitted]}

      {:ok, out, _code} ->
        {"", ["Failed to read #{label}: #{String.trim(out)}" | omitted]}

      {:error, reason} ->
        {"", ["Failed to read #{label}: #{format_error(reason)}" | omitted]}
    end
  end

  defp read_review_untracked_files(repo_root, entries, max_bytes, omitted) do
    {parts, _used, omitted} =
      Enum.reduce(entries, {[], 0, omitted}, fn entry, {acc, used, omit_acc} ->
        remaining = max(max_bytes - used, 0)

        case review_entry_content(repo_root, entry, remaining) do
          {:ok, heading, fence, content} ->
            {clipped, truncated?} = clip_bytes_cleanly(content, remaining)
            suffix = if truncated?, do: " (truncated)", else: ""
            section = "### #{heading}#{suffix}\n```#{fence}\n#{clipped}\n```"

            if truncated? do
              {[section | acc], max_bytes, ["Untracked file truncated: #{entry.path}" | omit_acc]}
            else
              {[section | acc], used + byte_size(content), omit_acc}
            end

          {:omit, reason} ->
            {acc, used, [reason | omit_acc]}
        end
      end)

    {parts |> Enum.reverse() |> Enum.join("\n\n"), omitted}
  end

  defp review_entry_content(_root, entry, 0),
    do: {:omit, "Untracked file omitted (review input budget exceeded): #{entry.path}"}

  defp review_entry_content(root, entry, remaining) do
    case read_worktree_entry(root, entry.path, remaining + 1) do
      {:ok, :symlink, target} ->
        {:ok, "Untracked symlink: #{entry.path}", "diff",
         untracked_symlink_diff(entry.path, target)}

      {:ok, :regular, data} ->
        if entry.file_type == :regular and not entry.binary and
             :binary.match(data, <<0>>) == :nomatch do
          {:ok, "Untracked file: #{entry.path}", "", data}
        else
          {:omit, "Untracked file skipped (binary or type changed during capture): #{entry.path}"}
        end

      {:error, reason} ->
        {:omit, "Could not read untracked file #{entry.path}: #{format_error(reason)}"}
    end
  end

  defp untracked_symlink_diff(path, target) do
    "diff --git a/#{path} b/#{path}\nnew file mode 120000\n--- /dev/null\n+++ b/#{path}\n@@ -0,0 +1 @@\n+#{target}\n"
  end

  @doc false
  def read_worktree_entry(root, relative, limit) do
    full = Path.join(root, relative)

    with true <- safe_relative_path?(relative) and parent_within_root?(root, full),
         {:ok, stat} <- File.lstat(full) do
      read_entry(full, stat, root, limit)
    else
      false -> {:error, :outside_repository}
      error -> error
    end
  end

  defp read_entry(path, %File.Stat{type: :symlink}, _root, _limit) do
    with {:ok, target} <- File.read_link(path), do: {:ok, :symlink, target}
  end

  defp read_entry(path, %File.Stat{type: :regular} = stat, root, limit) do
    with {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        # Pin the observed inode before reading so a concurrent replacement
        # cannot change a regular-file read into a read of a symlink target.
        with {:ok, info} <- :file.read_file_info(io),
             true <-
               same_regular_file?(stat, File.Stat.from_record(info)) and
                 parent_within_root?(root, path) do
          case IO.binread(io, limit) do
            :eof -> {:ok, :regular, ""}
            data when is_binary(data) -> {:ok, :regular, data}
            {:error, _} = error -> error
          end
        else
          false -> {:error, :file_changed}
          error -> error
        end
      after
        File.close(io)
      end
    end
  end

  defp read_entry(_path, _stat, _root, _limit), do: {:error, :not_regular_file}

  defp same_regular_file?(
         %File.Stat{type: :regular, major_device: major, minor_device: minor, inode: inode},
         %File.Stat{type: :regular, major_device: major, minor_device: minor, inode: inode}
       ),
       do: true

  defp same_regular_file?(_, _), do: false

  defp parent_within_root?(repo_root, full_path) do
    canonical_root = canonical_existing_path(repo_root)
    canonical_parent = canonical_existing_path(Path.dirname(full_path))

    canonical_parent == canonical_root or
      String.starts_with?(canonical_parent, canonical_root <> "/")
  end

  defp canonical_existing_path(path) do
    Sigma.Coding.GitWorktree.canonical_path(path) || Path.expand(path)
  end

  defp append_section(acc, _heading, ""), do: acc

  defp append_section(acc, heading, text) do
    if String.trim(text) == "", do: acc, else: acc ++ ["## #{heading}\n\n#{text}"]
  end

  @doc """
  Parses unified diff text into structured lines with old/new line numbers.
  """
  @spec parse_unified_diff(String.t()) ::
          {[diff_line()], non_neg_integer(), non_neg_integer()}
  def parse_unified_diff(text) when is_binary(text) do
    raw_lines = String.split(text, "\n")

    raw_lines =
      case List.last(raw_lines) do
        "" -> Enum.drop(raw_lines, -1)
        _ -> raw_lines
      end

    {rev_lines, _old_ln, _new_ln, adds, dels} =
      Enum.reduce(raw_lines, {[], nil, nil, 0, 0}, fn line, {acc, old_ln, new_ln, adds, dels} ->
        cond do
          String.starts_with?(line, "@@ ") ->
            {o, n} = parse_hunk_header(line)
            item = %{type: :hunk, old_line: nil, new_line: nil, text: line}
            {[item | acc], o, n, adds, dels}

          meta_line?(line, old_ln) ->
            item = %{type: :meta, old_line: nil, new_line: nil, text: line}
            {[item | acc], old_ln, new_ln, adds, dels}

          String.starts_with?(line, "+") ->
            item = %{type: :add, old_line: nil, new_line: new_ln, text: line}
            {[item | acc], old_ln, inc(new_ln), adds + 1, dels}

          String.starts_with?(line, "-") ->
            item = %{type: :del, old_line: old_ln, new_line: nil, text: line}
            {[item | acc], inc(old_ln), new_ln, adds, dels + 1}

          true ->
            item = %{type: :context, old_line: old_ln, new_line: new_ln, text: line}
            {[item | acc], inc(old_ln), inc(new_ln), adds, dels}
        end
      end)

    {Enum.reverse(rev_lines), adds, dels}
  end

  @doc """
  Parses a Codex `apply_patch` freeform payload into structured file previews.
  """
  @spec parse_apply_patch(String.t() | nil) :: [map()]
  def parse_apply_patch(patch) when is_binary(patch) do
    lines =
      patch
      |> String.split("\n")
      |> Enum.reject(&(&1 in ["*** Begin Patch", "*** End Patch"]))

    parse_apply_patch_ops(lines, [])
  end

  def parse_apply_patch(_), do: []

  defp parse_apply_patch_ops([], acc), do: Enum.reverse(acc)

  defp parse_apply_patch_ops(["*** Add File: " <> path | rest], acc) do
    {body, tail} = take_patch_body(rest, [])

    lines =
      Enum.map(body, fn line ->
        %{kind: "add", text: line}
      end)

    entry = %{
      action: "add",
      path: String.trim(path),
      moveTo: nil,
      additions: length(lines),
      deletions: 0,
      lines: lines
    }

    parse_apply_patch_ops(tail, [entry | acc])
  end

  defp parse_apply_patch_ops(["*** Delete File: " <> path | rest], acc) do
    {_body, tail} = take_patch_body(rest, [])

    entry = %{
      action: "delete",
      path: String.trim(path),
      moveTo: nil,
      additions: 0,
      deletions: 0,
      lines: []
    }

    parse_apply_patch_ops(tail, [entry | acc])
  end

  defp parse_apply_patch_ops(["*** Update File: " <> path | rest], acc) do
    {move_to, rest} =
      case rest do
        ["*** Move to: " <> dest | tail] -> {String.trim(dest), tail}
        _ -> {nil, rest}
      end

    {body, tail} = take_patch_body(rest, [])

    {lines, adds, dels} =
      Enum.reduce(body, {[], 0, 0}, fn line, {l_acc, a, d} ->
        cond do
          String.starts_with?(line, "@@") ->
            {[%{kind: "hunk", text: line} | l_acc], a, d}

          String.starts_with?(line, "+") ->
            {[%{kind: "add", text: line} | l_acc], a + 1, d}

          String.starts_with?(line, "-") ->
            {[%{kind: "del", text: line} | l_acc], a, d + 1}

          line == "*** End of File" ->
            {[%{kind: "meta", text: line} | l_acc], a, d}

          true ->
            {[%{kind: "context", text: line} | l_acc], a, d}
        end
      end)

    entry = %{
      action: if(move_to, do: "move", else: "update"),
      path: String.trim(path),
      moveTo: move_to,
      additions: adds,
      deletions: dels,
      lines: Enum.reverse(lines)
    }

    parse_apply_patch_ops(tail, [entry | acc])
  end

  defp parse_apply_patch_ops([_other | rest], acc), do: parse_apply_patch_ops(rest, acc)

  defp take_patch_body([], acc), do: {Enum.reverse(acc), []}

  defp take_patch_body([line | rest] = all, acc) do
    if String.starts_with?(line, "*** Add File: ") or
         String.starts_with?(line, "*** Update File: ") or
         String.starts_with?(line, "*** Delete File: ") do
      {Enum.reverse(acc), all}
    else
      take_patch_body(rest, [line | acc])
    end
  end

  # --- Repo inspection & summary ---

  defp inspect_repo(cwd, timeout_ms) do
    case run_git(
           cwd,
           [
             "rev-parse",
             "--show-toplevel",
             "--git-dir",
             "--git-common-dir",
             "--is-inside-work-tree"
           ],
           timeout_ms: timeout_ms
         ) do
      {:ok, output, 0} ->
        case String.split(String.trim(output), "\n") do
          [toplevel, git_dir, git_common_dir, "true"] ->
            abs_git_dir = Path.expand(git_dir, cwd)
            abs_common_dir = Path.expand(git_common_dir, cwd)
            is_worktree = abs_git_dir != abs_common_dir
            {head_sha, empty_repo} = resolve_head(toplevel, timeout_ms)
            {branch, detached} = resolve_branch(toplevel, head_sha, empty_repo, timeout_ms)

            {:ok,
             %{
               repo_root: toplevel,
               git_dir: abs_git_dir,
               git_common_dir: abs_common_dir,
               is_worktree: is_worktree,
               head_sha: head_sha,
               empty_repo: empty_repo,
               branch: branch,
               detached: detached
             }}

          _ ->
            {:error, :not_git_repo}
        end

      {:ok, _output, _code} ->
        {:error, :not_git_repo}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_head(repo_root, timeout_ms) do
    case run_git(repo_root, ["rev-parse", "--verify", "HEAD"], timeout_ms: timeout_ms) do
      {:ok, sha, 0} -> {String.trim(sha), false}
      _ -> {nil, true}
    end
  end

  defp resolve_branch(repo_root, head_sha, empty_repo, timeout_ms) do
    case run_git(repo_root, ["symbolic-ref", "--short", "-q", "HEAD"], timeout_ms: timeout_ms) do
      {:ok, name, 0} ->
        trimmed = String.trim(name)
        if trimmed != "", do: {trimmed, false}, else: {detached_label(head_sha, empty_repo), true}

      _ ->
        {detached_label(head_sha, empty_repo), not empty_repo}
    end
  end

  defp detached_label(sha, _empty) when is_binary(sha) and byte_size(sha) >= 7,
    do: "HEAD (detached at #{String.slice(sha, 0, 7)})"

  defp detached_label(_, true), do: "unborn branch"
  defp detached_label(_, _), do: "HEAD"

  defp upstream_ahead_behind(repo_root, timeout_ms) do
    with {:ok, upstream_raw, 0} <-
           run_git(repo_root, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
             timeout_ms: timeout_ms
           ),
         upstream = String.trim(upstream_raw),
         true <- upstream != "",
         {:ok, counts_raw, 0} <-
           run_git(repo_root, ["rev-list", "--left-right", "--count", "#{upstream}...HEAD"],
             timeout_ms: timeout_ms
           ),
         [behind_s, ahead_s] <- String.split(String.trim(counts_raw)),
         {behind, ""} <- Integer.parse(behind_s),
         {ahead, ""} <- Integer.parse(ahead_s) do
      %{upstream: upstream, ahead: ahead, behind: behind}
    else
      _ -> %{upstream: nil, ahead: nil, behind: nil}
    end
  end

  defp build_summary(cwd, repo, max_files, max_file_bytes, timeout_ms) do
    case run_git(
           repo.repo_root,
           [
             "-c",
             "core.quotepath=false",
             "status",
             "--porcelain=v1",
             "-z",
             "--untracked-files=all",
             "--renames"
           ],
           timeout_ms: timeout_ms,
           max_bytes: 4_000_000
         ) do
      {:ok, raw_status, 0} ->
        {staged_raw, unstaged_raw, untracked_raw} = parse_porcelain_z(raw_status)

        total_raw_entries = length(staged_raw) + length(unstaged_raw) + length(untracked_raw)

        {staged_cut, unstaged_cut, untracked_cut, truncated_files, omitted_files} =
          bound_entries(staged_raw, unstaged_raw, untracked_raw, max_files)

        staged_stats =
          if staged_cut != [],
            do: fetch_numstat(repo.repo_root, ["--cached", "-M"], timeout_ms),
            else: %{}

        unstaged_stats =
          if unstaged_cut != [],
            do: fetch_numstat(repo.repo_root, ["-M"], timeout_ms),
            else: %{}

        staged =
          Enum.map(
            staged_cut,
            &enrich_tracked_entry(&1, staged_stats, repo.repo_root, max_file_bytes)
          )

        unstaged =
          Enum.map(
            unstaged_cut,
            &enrich_tracked_entry(&1, unstaged_stats, repo.repo_root, max_file_bytes)
          )

        untracked =
          Enum.map(untracked_cut, &enrich_untracked_entry(&1, repo.repo_root, max_file_bytes))

        all_entries = staged ++ unstaged ++ untracked

        unique_files =
          (staged_raw ++ unstaged_raw ++ untracked_raw)
          |> Enum.map(& &1.path)
          |> Enum.uniq()
          |> length()

        total_additions = Enum.reduce(all_entries, 0, fn e, acc -> acc + (e.additions || 0) end)
        total_deletions = Enum.reduce(all_entries, 0, fn e, acc -> acc + (e.deletions || 0) end)

        fingerprint =
          compute_fingerprint(
            repo.head_sha,
            raw_status,
            repo.repo_root,
            staged_cut ++ unstaged_cut ++ untracked_cut
          )

        {:ok,
         %{
           status: :ok,
           cwd: cwd,
           repo_root: repo.repo_root,
           branch: repo.branch,
           head_sha: repo.head_sha,
           empty_repo: repo.empty_repo,
           is_worktree: repo.is_worktree,
           staged: staged,
           unstaged: unstaged,
           untracked: untracked,
           counts: %{
             staged: length(staged_raw),
             unstaged: length(unstaged_raw),
             untracked: length(untracked_raw),
             total_entries: total_raw_entries,
             unique_files: unique_files
           },
           total_additions: total_additions,
           total_deletions: total_deletions,
           truncated_files: truncated_files,
           omitted_files: omitted_files,
           fingerprint: fingerprint,
           error: nil
         }}

      {:truncated, _partial} ->
        {:ok,
         empty_summary(
           :error,
           cwd,
           "Workspace status output exceeded safety limit."
         )
         |> Map.merge(%{
           repo_root: repo.repo_root,
           branch: repo.branch,
           head_sha: repo.head_sha,
           empty_repo: repo.empty_repo,
           is_worktree: repo.is_worktree,
           truncated_files: true
         })}

      {:ok, output, _code} ->
        {:ok, empty_summary(:error, cwd, String.trim(output))}

      {:error, reason} ->
        {:ok, empty_summary(:error, cwd, format_error(reason))}
    end
  end

  defp parse_porcelain_z(raw) when is_binary(raw) do
    tokens = String.split(raw, <<0>>, trim: false)
    parse_porcelain_tokens(tokens, [], [], [])
  end

  defp parse_porcelain_tokens([], staged, unstaged, untracked) do
    {Enum.reverse(staged), Enum.reverse(unstaged), Enum.reverse(untracked)}
  end

  defp parse_porcelain_tokens(["" | rest], staged, unstaged, untracked) do
    parse_porcelain_tokens(rest, staged, unstaged, untracked)
  end

  defp parse_porcelain_tokens([<<"?? ", path::binary>> | rest], staged, unstaged, untracked) do
    entry = %{scope: :untracked, path: path, old_path: nil, status_code: "?"}
    parse_porcelain_tokens(rest, staged, unstaged, [entry | untracked])
  end

  defp parse_porcelain_tokens([<<"!! ", _path::binary>> | rest], staged, unstaged, untracked) do
    parse_porcelain_tokens(rest, staged, unstaged, untracked)
  end

  defp parse_porcelain_tokens(
         [<<x::binary-size(1), y::binary-size(1), " ", path::binary>> | rest],
         staged,
         unstaged,
         untracked
       ) do
    {old_path, rest} =
      if x in ["R", "C"] or y in ["R", "C"] do
        case rest do
          [orig | tail] -> {orig, tail}
          [] -> {nil, []}
        end
      else
        {nil, rest}
      end

    staged =
      if x != " " and x != "?" do
        [
          %{
            scope: :staged,
            path: path,
            old_path: if(x in ["R", "C"], do: old_path, else: nil),
            status_code: x
          }
          | staged
        ]
      else
        staged
      end

    unstaged =
      if y != " " and y != "?" do
        [
          %{
            scope: :unstaged,
            path: path,
            old_path: if(y in ["R", "C"], do: old_path, else: nil),
            status_code: y
          }
          | unstaged
        ]
      else
        unstaged
      end

    parse_porcelain_tokens(rest, staged, unstaged, untracked)
  end

  defp parse_porcelain_tokens([_other | rest], staged, unstaged, untracked) do
    parse_porcelain_tokens(rest, staged, unstaged, untracked)
  end

  defp bound_entries(staged, unstaged, untracked, max_files) do
    total = length(staged) + length(unstaged) + length(untracked)

    if total <= max_files do
      {staged, unstaged, untracked, false, 0}
    else
      staged_take = Enum.take(staged, max_files)
      rem1 = max(max_files - length(staged_take), 0)
      unstaged_take = Enum.take(unstaged, rem1)
      rem2 = max(rem1 - length(unstaged_take), 0)
      untracked_take = Enum.take(untracked, rem2)
      shown = length(staged_take) + length(unstaged_take) + length(untracked_take)
      {staged_take, unstaged_take, untracked_take, true, total - shown}
    end
  end

  defp fetch_numstat(repo_root, extra_args, timeout_ms) do
    args = ["-c", "core.quotepath=false", "diff", "--numstat", "-z"] ++ extra_args

    case run_git(repo_root, args, timeout_ms: timeout_ms, max_bytes: 4_000_000) do
      {:ok, output, 0} -> parse_numstat_z(output)
      _ -> %{}
    end
  end

  defp parse_numstat_z(raw) do
    tokens = String.split(raw, <<0>>, trim: false)
    parse_numstat_tokens(tokens, %{})
  end

  defp parse_numstat_tokens([], acc), do: acc
  defp parse_numstat_tokens(["" | rest], acc), do: parse_numstat_tokens(rest, acc)

  defp parse_numstat_tokens([token | rest], acc) do
    case String.split(token, "\t", parts: 3) do
      [adds_s, dels_s, ""] ->
        # Rename/copy format in --numstat -z: "adds\tdels\t\0old_path\0new_path\0"
        case rest do
          [_old_path, new_path | tail] ->
            parse_numstat_tokens(
              tail,
              Map.put(acc, new_path, parse_numstat_counts(adds_s, dels_s))
            )

          _ ->
            acc
        end

      [adds_s, dels_s, path] ->
        parse_numstat_tokens(rest, Map.put(acc, path, parse_numstat_counts(adds_s, dels_s)))

      _ ->
        parse_numstat_tokens(rest, acc)
    end
  end

  defp parse_numstat_counts("-", "-"), do: %{additions: nil, deletions: nil, binary: true}

  defp parse_numstat_counts(adds_s, dels_s) do
    {adds, _} = Integer.parse(adds_s)
    {dels, _} = Integer.parse(dels_s)
    %{additions: adds, deletions: dels, binary: false}
  end

  defp enrich_tracked_entry(entry, stats_map, repo_root, max_file_bytes) do
    stat = Map.get(stats_map, entry.path, %{additions: 0, deletions: 0, binary: false})
    full_path = Path.join(repo_root, entry.path)

    {byte_size, file_type} =
      case File.lstat(full_path) do
        {:ok, %File.Stat{type: :regular, size: size}} -> {size, :regular}
        {:ok, %File.Stat{type: :symlink, size: size}} -> {size, :symlink}
        _ -> {nil, :other}
      end

    large? = file_type == :regular and is_integer(byte_size) and byte_size > max_file_bytes

    %{
      scope: entry.scope,
      path: entry.path,
      old_path: entry.old_path,
      status_code: entry.status_code,
      status_label: status_label(entry.status_code),
      additions: stat.additions,
      deletions: stat.deletions,
      binary: stat.binary,
      large: large?,
      byte_size: byte_size,
      file_type: file_type
    }
  end

  defp enrich_untracked_entry(entry, repo_root, max_file_bytes) do
    base =
      Map.merge(entry, %{
        status_label: "Untracked",
        additions: nil,
        deletions: nil,
        binary: false,
        large: false,
        byte_size: nil,
        file_type: :other
      })

    case File.lstat(Path.join(repo_root, entry.path)) do
      {:ok, %File.Stat{type: :symlink, size: size}} ->
        %{
          base
          | file_type: :symlink,
            byte_size: size,
            status_label: "Untracked symlink",
            additions: 1,
            deletions: 0
        }

      {:ok, %File.Stat{type: :regular, size: size}} ->
        large? = size > max_file_bytes
        limit = if large?, do: @binary_probe_bytes, else: size + 1
        regular = %{base | file_type: :regular, byte_size: size, large: large?}

        case read_worktree_entry(repo_root, entry.path, limit) do
          {:ok, :regular, data} ->
            sample = binary_part(data, 0, min(byte_size(data), @binary_probe_bytes))
            binary? = :binary.match(sample, <<0>>) != :nomatch

            additions =
              if not binary? and not large? and byte_size(data) <= size, do: count_lines(data)

            %{
              regular
              | binary: binary?,
                additions: additions,
                deletions: if(binary? and not large?, do: nil, else: 0)
            }

          _ ->
            regular
        end

      _ ->
        base
    end
  end

  # --- On-demand per-file patch reading ---

  defp read_file_patch(
         repo,
         :untracked,
         path,
         old_path,
         max_bytes,
         max_lines,
         max_file_bytes,
         _timeout_ms
       ) do
    full_path = Path.join(repo.repo_root, path)

    if not path_within_root?(repo.repo_root, full_path) do
      error_patch(:untracked, path, old_path, "Path escapes repository root.")
    else
      case File.lstat(full_path) do
        {:error, :enoent} ->
          %{
            status: :missing,
            scope: :untracked,
            path: path,
            old_path: old_path,
            patch: "",
            lines: [],
            additions: 0,
            deletions: 0,
            truncated: false,
            binary: false,
            large: false,
            byte_size: nil,
            message: "File no longer exists in the working tree."
          }

        {:ok, %File.Stat{type: :symlink, size: size}} ->
          target =
            case File.read_link(full_path) do
              {:ok, link} -> link
              _ -> ""
            end

          diff = untracked_symlink_diff(path, target)

          {lines, adds, dels} = parse_unified_diff(diff)

          %{
            status: :ok,
            scope: :untracked,
            path: path,
            old_path: old_path,
            patch: diff,
            lines: lines,
            additions: adds,
            deletions: dels,
            truncated: false,
            binary: false,
            large: false,
            byte_size: size,
            message: nil
          }

        {:ok, %File.Stat{type: :regular, size: size}} ->
          cond do
            binary_file?(full_path) ->
              %{
                status: :binary,
                scope: :untracked,
                path: path,
                old_path: old_path,
                patch: "",
                lines: [],
                additions: 0,
                deletions: 0,
                truncated: false,
                binary: true,
                large: size > max_file_bytes,
                byte_size: size,
                message: "Binary untracked file (#{format_bytes(size)})."
              }

            size > max_file_bytes ->
              %{
                status: :large,
                scope: :untracked,
                path: path,
                old_path: old_path,
                patch: "",
                lines: [],
                additions: 0,
                deletions: 0,
                truncated: true,
                binary: false,
                large: true,
                byte_size: size,
                message:
                  "Large untracked file (#{format_bytes(size)} exceeds #{format_bytes(max_file_bytes)} preview limit)."
              }

            size == 0 ->
              diff =
                "diff --git a/#{path} b/#{path}\nnew file mode 100644\n--- /dev/null\n+++ b/#{path}\n"

              {lines, adds, dels} = parse_unified_diff(diff)

              %{
                status: :empty,
                scope: :untracked,
                path: path,
                old_path: old_path,
                patch: diff,
                lines: lines,
                additions: adds,
                deletions: dels,
                truncated: false,
                binary: false,
                large: false,
                byte_size: 0,
                message: "Empty untracked file."
              }

            true ->
              build_untracked_text_patch(full_path, path, size, max_bytes, max_lines)
          end

        {:ok, %File.Stat{type: type}} ->
          error_patch(:untracked, path, old_path, "Unsupported file type: #{type}.")

        {:error, reason} ->
          error_patch(:untracked, path, old_path, format_error(reason))
      end
    end
  end

  defp read_file_patch(
         repo,
         scope,
         path,
         old_path,
         max_bytes,
         max_lines,
         max_file_bytes,
         timeout_ms
       )
       when scope in [:staged, :unstaged] do
    full_path = Path.join(repo.repo_root, path)

    byte_size =
      case File.lstat(full_path) do
        {:ok, %File.Stat{type: :regular, size: size}} -> size
        _ -> nil
      end

    large? = is_integer(byte_size) and byte_size > max_file_bytes

    base_args =
      ["-c", "core.quotepath=false", "diff", "--no-color", "-M"] ++
        if(scope == :staged, do: ["--cached"], else: [])

    pathspecs =
      if is_binary(old_path) and old_path != "" and old_path != path do
        ["--", literal_pathspec(old_path), literal_pathspec(path)]
      else
        ["--", literal_pathspec(path)]
      end

    case run_git(repo.repo_root, base_args ++ pathspecs,
           timeout_ms: timeout_ms,
           max_bytes: max_bytes + 4096
         ) do
      {:ok, "", 0} ->
        %{
          status: :empty,
          scope: scope,
          path: path,
          old_path: old_path,
          patch: "",
          lines: [],
          additions: 0,
          deletions: 0,
          truncated: false,
          binary: false,
          large: large?,
          byte_size: byte_size,
          message: "No textual changes for this file."
        }

      {:ok, output, 0} ->
        format_git_patch_output(
          output,
          false,
          scope,
          path,
          old_path,
          max_bytes,
          max_lines,
          large?,
          byte_size
        )

      {:truncated, partial} ->
        format_git_patch_output(
          partial,
          true,
          scope,
          path,
          old_path,
          max_bytes,
          max_lines,
          large?,
          byte_size
        )

      {:ok, output, _code} ->
        error_patch(scope, path, old_path, String.trim(output))

      {:error, reason} ->
        error_patch(scope, path, old_path, format_error(reason))
    end
  end

  defp format_git_patch_output(
         raw,
         port_truncated?,
         scope,
         path,
         old_path,
         max_bytes,
         max_lines,
         large?,
         byte_size
       ) do
    cond do
      binary_diff_output?(raw) ->
        %{
          status: :binary,
          scope: scope,
          path: path,
          old_path: old_path,
          patch: String.trim(raw),
          lines: [],
          additions: 0,
          deletions: 0,
          truncated: false,
          binary: true,
          large: large?,
          byte_size: byte_size,
          message: "Binary file diff — textual patch preview unavailable."
        }

      true ->
        {clipped_text, byte_truncated?} = clip_bytes_cleanly(raw, max_bytes)
        {all_lines, adds, dels} = parse_unified_diff(clipped_text)
        line_truncated? = length(all_lines) > max_lines
        lines = if line_truncated?, do: Enum.take(all_lines, max_lines), else: all_lines
        truncated? = port_truncated? or byte_truncated? or line_truncated?

        patch_text =
          if line_truncated? do
            Enum.map_join(lines, "\n", & &1.text)
          else
            clipped_text
          end

        {status, message} =
          cond do
            truncated? and large? ->
              {:truncated,
               "Large file diff truncated to #{length(lines)} lines (#{format_bytes(byte_size(patch_text))})."}

            truncated? ->
              {:truncated,
               "Diff truncated to #{length(lines)} lines (#{format_bytes(byte_size(patch_text))})."}

            true ->
              {:ok, nil}
          end

        %{
          status: status,
          scope: scope,
          path: path,
          old_path: old_path,
          patch: patch_text,
          lines: lines,
          additions: adds,
          deletions: dels,
          truncated: truncated?,
          binary: false,
          large: large?,
          byte_size: byte_size,
          message: message
        }
    end
  end

  defp build_untracked_text_patch(full_path, path, size, max_bytes, max_lines) do
    read_limit = max_bytes + 1

    case read_prefix(full_path, read_limit) do
      {:ok, content} ->
        byte_truncated? = byte_size(content) > max_bytes or size > max_bytes
        {text, _} = clip_bytes_cleanly(content, max_bytes)
        raw_lines = String.split(text, "\n")

        raw_lines =
          case List.last(raw_lines) do
            "" -> Enum.drop(raw_lines, -1)
            _ -> raw_lines
          end

        line_truncated? = length(raw_lines) > max_lines
        kept_lines = Enum.take(raw_lines, max_lines)
        truncated? = byte_truncated? or line_truncated?

        header =
          "diff --git a/#{path} b/#{path}\nnew file mode 100644\n--- /dev/null\n+++ b/#{path}\n@@ -0,0 +1,#{length(kept_lines)} @@\n"

        body = Enum.map_join(kept_lines, "\n", &("+" <> &1))
        patch = header <> body <> if(body == "", do: "", else: "\n")
        {lines, adds, dels} = parse_unified_diff(patch)

        %{
          status: if(truncated?, do: :truncated, else: :ok),
          scope: :untracked,
          path: path,
          old_path: nil,
          patch: patch,
          lines: lines,
          additions: adds,
          deletions: dels,
          truncated: truncated?,
          binary: false,
          large: false,
          byte_size: size,
          message:
            if(truncated?,
              do:
                "Untracked file preview truncated to #{length(kept_lines)} lines (#{format_bytes(byte_size(text))}).",
              else: nil
            )
        }

      {:error, reason} ->
        error_patch(:untracked, path, nil, format_error(reason))
    end
  end

  # --- Helpers ---

  defp compute_fingerprint(head_sha, raw_status, repo_root, entries) do
    stat_sig =
      entries
      |> Enum.map(& &1.path)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map_join("\n", fn rel ->
        case File.lstat(Path.join(repo_root, rel)) do
          {:ok, %File.Stat{size: size, mtime: mtime}} -> "#{rel}:#{size}:#{inspect(mtime)}"
          _ -> "#{rel}:missing"
        end
      end)

    :crypto.hash(:sha256, [head_sha || "unborn", "\0", raw_status, "\0", stat_sig])
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp empty_summary(status, cwd, error) do
    %{
      status: status,
      cwd: cwd,
      repo_root: nil,
      branch: nil,
      head_sha: nil,
      empty_repo: false,
      is_worktree: false,
      staged: [],
      unstaged: [],
      untracked: [],
      counts: %{
        staged: 0,
        unstaged: 0,
        untracked: 0,
        total_entries: 0,
        unique_files: 0
      },
      total_additions: 0,
      total_deletions: 0,
      truncated_files: false,
      omitted_files: 0,
      fingerprint: nil,
      error: error
    }
  end

  defp error_patch(scope, path, old_path, message) do
    %{
      status: :error,
      scope: scope,
      path: path,
      old_path: old_path,
      patch: "",
      lines: [],
      additions: 0,
      deletions: 0,
      truncated: false,
      binary: false,
      large: false,
      byte_size: nil,
      message: message
    }
  end

  defp normalize_scope(:staged), do: :staged
  defp normalize_scope("staged"), do: :staged
  defp normalize_scope(:unstaged), do: :unstaged
  defp normalize_scope("unstaged"), do: :unstaged
  defp normalize_scope(:untracked), do: :untracked
  defp normalize_scope("untracked"), do: :untracked
  defp normalize_scope(_), do: nil

  defp status_label("M"), do: "Modified"
  defp status_label("A"), do: "Added"
  defp status_label("D"), do: "Deleted"
  defp status_label("R"), do: "Renamed"
  defp status_label("C"), do: "Copied"
  defp status_label("T"), do: "Type changed"
  defp status_label("U"), do: "Unmerged"
  defp status_label("?"), do: "Untracked"
  defp status_label(other), do: other

  defp binary_file?(full_path) do
    case read_prefix(full_path, @binary_probe_bytes) do
      {:ok, bytes} -> :binary.match(bytes, <<0>>) != :nomatch
      _ -> false
    end
  end

  defp read_prefix(path, limit) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          case IO.binread(io, limit) do
            :eof -> {:ok, <<>>}
            {:error, reason} -> {:error, reason}
            data when is_binary(data) -> {:ok, data}
          end
        after
          File.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp count_lines(""), do: 0

  defp count_lines(content) do
    newlines = content |> :binary.matches("\n") |> length()
    if String.ends_with?(content, "\n"), do: newlines, else: newlines + 1
  end

  defp binary_diff_output?(raw) do
    Regex.match?(~r/^Binary files .* differ$/m, raw) or
      String.contains?(raw, "\nGIT binary patch\n")
  end

  defp clip_bytes_cleanly(bin, max_bytes) when byte_size(bin) <= max_bytes, do: {bin, false}

  defp clip_bytes_cleanly(bin, max_bytes) do
    prefix = binary_part(bin, 0, max_bytes)

    cleaned =
      case String.valid?(prefix) do
        true -> prefix
        false -> trim_incomplete_utf8(prefix)
      end

    # Trim to last complete line when possible for cleaner unified diff rendering.
    trimmed =
      case :binary.matches(cleaned, "\n") do
        [] -> cleaned
        matches -> binary_part(cleaned, 0, elem(List.last(matches), 0) + 1)
      end

    {trimmed, true}
  end

  defp trim_incomplete_utf8(<<>>), do: <<>>

  defp trim_incomplete_utf8(bin) do
    trimmed = binary_part(bin, 0, byte_size(bin) - 1)
    if String.valid?(trimmed), do: trimmed, else: trim_incomplete_utf8(trimmed)
  end

  defp parse_hunk_header(line) do
    case Regex.run(~r/^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/, line) do
      [_, o, n] -> {String.to_integer(o), String.to_integer(n)}
      _ -> {1, 1}
    end
  end

  defp meta_line?(line, nil) do
    String.starts_with?(line, "diff --git ") or
      String.starts_with?(line, "index ") or
      String.starts_with?(line, "--- ") or
      String.starts_with?(line, "+++ ") or
      String.starts_with?(line, "new file mode ") or
      String.starts_with?(line, "deleted file mode ") or
      String.starts_with?(line, "old mode ") or
      String.starts_with?(line, "new mode ") or
      String.starts_with?(line, "similarity index ") or
      String.starts_with?(line, "rename from ") or
      String.starts_with?(line, "rename to ") or
      String.starts_with?(line, "copy from ") or
      String.starts_with?(line, "copy to ") or
      String.starts_with?(line, "\\ No newline at end of file")
  end

  defp meta_line?("\\ No newline at end of file" <> _, _), do: true
  defp meta_line?(_, _), do: false

  defp inc(nil), do: nil
  defp inc(n), do: n + 1

  defp literal_pathspec(path) when is_binary(path), do: ":(literal)" <> path

  defp safe_relative_path?(path) when is_binary(path) do
    path != "" and
      not String.starts_with?(path, "/") and
      not String.contains?(path, <<0>>) and
      not Enum.member?(Path.split(path), "..")
  end

  defp path_within_root?(root, candidate) do
    expanded_root = Path.expand(root)
    expanded_candidate = Path.expand(candidate)

    expanded_candidate == expanded_root or
      String.starts_with?(expanded_candidate, expanded_root <> "/")
  end

  defp bounded_walk(root, max_files) do
    ignored_dirs = MapSet.new([".git", "node_modules", "_build", "deps", ".elixir_ls", "target"])
    do_walk([""], root, ignored_dirs, max_files, [], false)
  end

  defp do_walk([], _root, _ignored, _max, acc, truncated?), do: {Enum.sort(acc), truncated?}

  defp do_walk(_queue, _root, _ignored, max, acc, _truncated?) when length(acc) >= max,
    do: {Enum.sort(acc), true}

  defp do_walk([rel_dir | rest], root, ignored, max, acc, truncated?) do
    abs_dir = if(rel_dir == "", do: root, else: Path.join(root, rel_dir))

    case File.ls(abs_dir) do
      {:ok, entries} ->
        {dirs, files} =
          entries
          |> Enum.sort()
          |> Enum.reduce({[], []}, fn name, {d_acc, f_acc} ->
            rel = if(rel_dir == "", do: name, else: Path.join(rel_dir, name))
            abs = Path.join(abs_dir, name)

            case File.lstat(abs) do
              {:ok, %File.Stat{type: :directory}} ->
                if MapSet.member?(ignored, name), do: {d_acc, f_acc}, else: {[rel | d_acc], f_acc}

              {:ok, %File.Stat{type: type}} when type in [:regular, :symlink] ->
                {d_acc, [rel | f_acc]}

              _ ->
                {d_acc, f_acc}
            end
          end)

        remaining = max - length(acc)

        if length(files) > remaining do
          {Enum.sort(Enum.take(Enum.reverse(files), remaining) ++ acc), true}
        else
          do_walk(
            rest ++ Enum.reverse(dirs),
            root,
            ignored,
            max,
            Enum.reverse(files) ++ acc,
            truncated?
          )
        end

      {:error, _} ->
        do_walk(rest, root, ignored, max, acc, truncated?)
    end
  end

  defp format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_bytes(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KiB"
  defp format_bytes(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MiB"

  defp format_error(:git_not_found), do: "git executable not found on PATH."
  defp format_error(:timeout), do: "git command timed out."
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  # --- Bounded Port execution ---

  @doc false
  @spec run_git(String.t(), [String.t()], keyword()) ::
          {:ok, binary(), integer()} | {:truncated, binary()} | {:error, term()}
  def run_git(cwd, args, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    max_bytes = Keyword.get(opts, :max_bytes, 2_000_000)

    case System.find_executable("git") do
      nil ->
        {:error, :git_not_found}

      git ->
        port =
          Port.open({:spawn_executable, git}, [
            :binary,
            :exit_status,
            :use_stdio,
            :stderr_to_stdout,
            {:args, args},
            {:cd, String.to_charlist(cwd)},
            {:env,
             [
               {~c"GIT_OPTIONAL_LOCKS", ~c"0"},
               {~c"GIT_TERMINAL_PROMPT", ~c"0"},
               {~c"LC_ALL", ~c"C"}
             ]}
          ])

        deadline = System.monotonic_time(:millisecond) + timeout_ms
        collect_port(port, [], 0, max_bytes, deadline)
    end
  end

  defp collect_port(port, chunks, size, max_bytes, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        next_size = size + byte_size(chunk)

        if next_size > max_bytes do
          needed = max(max_bytes - size, 0)
          partial = IO.iodata_to_binary(Enum.reverse([binary_part(chunk, 0, needed) | chunks]))
          kill_port(port)
          {:truncated, partial}
        else
          collect_port(port, [chunk | chunks], next_size, max_bytes, deadline)
        end

      {^port, {:exit_status, code}} ->
        {:ok, IO.iodata_to_binary(Enum.reverse(chunks)), code}
    after
      remaining ->
        kill_port(port)
        {:error, :timeout}
    end
  end

  defp kill_port(port) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    try do
      Port.close(port)
    catch
      :error, _ -> :ok
    end

    if is_integer(os_pid) do
      System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end

    drain_port(port)
  end

  defp drain_port(port) do
    receive do
      {^port, _} -> drain_port(port)
    after
      0 -> :ok
    end
  end
end
