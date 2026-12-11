defmodule Sigma.Coding.GitWorktree do
  @moduledoc """
  Read-only Git worktree inspection, identity/merge verification, and standard
  worktree removal helpers.

  All Git commands run with `GIT_OPTIONAL_LOCKS=0` and `core.quotepath=false`.
  Worktree removal always uses standard `git worktree remove` without `--force`.
  """

  alias Sigma.Coding.GitWorkspace

  @default_timeout_ms 10_000
  @max_symlink_hops 16
  @ownership_marker_file "sigma-worktree-instance"

  @type origin :: :sigma_created | :user_attached | :inherited | :unknown | :none

  @doc """
  Normalizes persisted session metadata into a worktree ownership origin.

  Legacy sessions that only recorded `"worktree" => true` without an explicit
  `"worktree_origin"` resolve to `:unknown` and are never treated as
  `:sigma_created`.
  """
  @spec normalize_origin(map() | nil) :: origin()
  def normalize_origin(meta) when is_map(meta) do
    raw = Map.get(meta, "worktree_origin") || Map.get(meta, :worktree_origin)
    worktree? = Map.get(meta, "worktree") == true or Map.get(meta, :worktree) == true

    case raw do
      "sigma_created" -> :sigma_created
      :sigma_created -> :sigma_created
      "user_attached" -> :user_attached
      :user_attached -> :user_attached
      "inherited" -> :inherited
      :inherited -> :inherited
      "none" -> if(worktree?, do: :unknown, else: :none)
      :none -> if(worktree?, do: :unknown, else: :none)
      _ -> if(worktree?, do: :unknown, else: :none)
    end
  end

  def normalize_origin(_meta), do: :none

  @spec origin_label(origin()) :: String.t()
  def origin_label(:sigma_created), do: "Sigma created"
  def origin_label(:user_attached), do: "User attached"
  def origin_label(:inherited), do: "Shared (inherited)"
  def origin_label(:unknown), do: "Unknown (legacy)"
  def origin_label(:none), do: "Main workspace"

  @doc """
  Resolves symlinks along existing path prefixes so paths compare consistently
  across platforms (e.g. `/var` vs `/private/var` on macOS).
  """
  @spec canonical_path(String.t() | nil) :: String.t() | nil
  def canonical_path(nil), do: nil
  def canonical_path(""), do: nil

  def canonical_path(path) when is_binary(path) do
    expanded = Path.expand(path)
    resolve_realpath(expanded, @max_symlink_hops)
  end

  @doc """
  Lists all Git worktrees registered with `repo_root` via
  `git worktree list --porcelain`. The first entry is marked `main?: true`.
  """
  @spec list_worktrees(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_worktrees(repo_root, opts \\ []) when is_binary(repo_root) do
    expanded = Path.expand(repo_root)

    if not File.dir?(expanded) do
      {:error, :missing_directory}
    else
      case run_git(expanded, ["worktree", "list", "--porcelain"], opts) do
        {:ok, output, 0} ->
          entries =
            output
            |> String.split("\n\n", trim: true)
            |> Enum.with_index()
            |> Enum.map(fn {block, idx} -> parse_porcelain_entry(block, idx == 0) end)
            |> Enum.reject(&is_nil/1)

          {:ok, entries}

        {:ok, output, _code} ->
          {:error, {:git_worktree_list_failed, String.trim(output)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Verifies that `worktree_cwd` is a real, non-main linked Git worktree
  registered to `repo_root`'s Git common directory.
  """
  @spec verify_linked_worktree(String.t(), String.t(), keyword()) ::
          {:ok, %{entry: map(), status: map(), main_worktree: map()}} | {:error, term()}
  def verify_linked_worktree(repo_root, worktree_cwd, opts \\ [])
      when is_binary(repo_root) and is_binary(worktree_cwd) do
    expanded_cwd = Path.expand(worktree_cwd)
    canonical_cwd = canonical_path(expanded_cwd)

    with true <- File.dir?(expanded_cwd) || {:error, :missing_directory},
         {:ok, %{status: :ok} = repo_status} <- GitWorkspace.worktree_status(repo_root, opts),
         {:ok, wt_status} <- GitWorkspace.worktree_status(expanded_cwd, opts),
         :ok <- validate_wt_status(wt_status),
         {:ok, entries} <- list_worktrees(repo_root, opts),
         main_entry when is_map(main_entry) <-
           Enum.find(entries, & &1.main?) || {:error, :not_git_repo} do
      case Enum.find(entries, fn entry -> entry.canonical_path == canonical_cwd end) do
        nil ->
          {:error, :not_registered_worktree}

        %{main?: true} ->
          {:error, :main_worktree}

        entry ->
          repo_common = canonical_path(repo_status.git_common_dir)
          wt_common = canonical_path(wt_status.git_common_dir)

          if repo_common != nil and repo_common == wt_common do
            {:ok, %{entry: entry, status: wt_status, main_worktree: main_entry}}
          else
            {:error, :worktree_repo_mismatch}
          end
      end
    else
      {:ok, %{status: status}} -> {:error, status}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Determines a default target branch in `repo_root` when none is explicitly
  supplied.
  """
  @spec default_target_branch(String.t(), keyword()) :: String.t() | nil
  def default_target_branch(repo_root, opts \\ []) when is_binary(repo_root) do
    expanded = Path.expand(repo_root)

    explicit =
      case Keyword.get(opts, :target_branch) do
        branch when is_binary(branch) ->
          trimmed = String.trim(branch)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end

    explicit ||
      current_branch(expanded, opts) ||
      origin_head_branch(expanded, opts) ||
      first_existing_branch(expanded, ["main", "master"], opts)
  end

  @doc """
  Checks whether `head_sha` is an ancestor of `target_branch` inside `repo_root`.
  """
  @spec head_contained_in?(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def head_contained_in?(repo_root, head_sha, target_branch, opts \\ [])
      when is_binary(repo_root) and is_binary(head_sha) and is_binary(target_branch) do
    expanded = Path.expand(repo_root)

    with {:ok, resolved_head} <- GitWorkspace.resolve_ref(expanded, head_sha, opts),
         {:ok, resolved_target} <- GitWorkspace.resolve_ref(expanded, target_branch, opts) do
      case run_git(
             expanded,
             ["merge-base", "--is-ancestor", resolved_head, resolved_target],
             opts
           ) do
        {:ok, _output, 0} -> {:ok, true}
        {:ok, _output, 1} -> {:ok, false}
        {:ok, output, _code} -> {:error, {:ancestor_check_failed, String.trim(output)}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Checks whether `worktree_cwd` has no staged, unstaged, or untracked files.
  """
  @spec working_tree_clean?(String.t(), keyword()) ::
          {:ok, true} | {:ok, false, [String.t()]} | {:error, term()}
  def working_tree_clean?(worktree_cwd, opts \\ []) when is_binary(worktree_cwd) do
    expanded = Path.expand(worktree_cwd)

    case run_git(
           expanded,
           ["-c", "core.quotepath=false", "status", "--porcelain=v1", "-z", "-uall"],
           opts
         ) do
      {:ok, "", 0} ->
        {:ok, true}

      {:ok, output, 0} ->
        {:ok, false, extract_dirty_paths(output)}

      {:ok, output, _code} ->
        {:error, {:git_status_failed, String.trim(output)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Creates and marks the linked worktree before publishing it at the chosen path.
  Git moves it into the existing parent and refuses a colliding basename.
  """
  def create_owned_worktree(repo, destination, branch) do
    parent = Path.dirname(destination)
    nonce = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    staging = Path.join(parent, ".sigma-create-#{nonce}")
    staged_tree = Path.join(staging, Path.basename(destination))

    with {:error, :enoent} <- File.lstat(destination),
         :ok <- File.mkdir(staging) do
      try do
        with :ok <- File.chmod(staging, 0o700),
             {:ok, _, 0} <-
               run_git(repo, ["worktree", "add", staged_tree, branch], timeout_ms: :infinity),
             {:ok, id} <- record_instance_ownership(staged_tree) do
          publish_created_worktree(repo, staged_tree, destination, id)
        else
          {:ok, output, _code} -> {:error, String.trim(output)}
          {:error, reason} -> {:error, reason}
        end
      after
        File.rmdir(staging)
      end
      |> case do
        {:ok, _id} = created ->
          created

        {:error, reason} ->
          kept =
            if File.exists?(staged_tree),
              do: " Worktree files preserved at #{staged_tree}.",
              else: ""

          {:error, "Failed to create worktree: #{inspect(reason)}." <> kept}
      end
    else
      _ -> {:error, "Invalid worktree path"}
    end
  end

  defp publish_created_worktree(repo, staged_tree, destination, id) do
    case move_into(repo, staged_tree, Path.dirname(destination), []) do
      :ok ->
        with :ok <- verify_instance_ownership(destination, id), do: {:ok, id}

      {:error, _} = failure ->
        # Leave dirty or unrecognized directories available for recovery.
        with :ok <- verify_instance_ownership(staged_tree, id) do
          remove_worktree(repo, staged_tree)
        end

        failure
    end
  end

  @doc """
  Records a random instance ownership marker inside a linked worktree's dedicated
  Git admin directory (`<git_dir>/sigma-worktree-instance`) so ownership is bound
  to this exact worktree instance rather than just its path or branch name.
  """
  @spec record_instance_ownership(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def record_instance_ownership(worktree_cwd, opts \\ []) when is_binary(worktree_cwd) do
    with {:ok, git_dir} <- linked_worktree_git_dir(worktree_cwd, opts) do
      instance_id = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
      marker_path = Path.join(git_dir, @ownership_marker_file)

      with :ok <- File.write(marker_path, instance_id <> "\n", [:exclusive]) do
        {:ok, instance_id}
      end
    end
  end

  @doc """
  Verifies that `worktree_cwd`'s dedicated Git admin directory contains the exact
  `expected_instance_id` recorded when Sigma created the worktree.
  """
  @spec verify_instance_ownership(String.t(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def verify_instance_ownership(worktree_cwd, expected_instance_id, opts \\ [])

  def verify_instance_ownership(_worktree_cwd, expected, _opts)
      when not is_binary(expected) or expected == "" do
    {:error, :missing_worktree_instance_id}
  end

  def verify_instance_ownership(worktree_cwd, expected_instance_id, opts)
      when is_binary(worktree_cwd) do
    with {:ok, git_dir} <- linked_worktree_git_dir(worktree_cwd, opts) do
      marker_path = Path.join(git_dir, @ownership_marker_file)

      case File.read(marker_path) do
        {:ok, raw} ->
          if raw == expected_instance_id <> "\n" do
            :ok
          else
            {:error, :worktree_instance_mismatch}
          end

        {:error, :enoent} ->
          {:error, :worktree_instance_unverified}

        {:error, reason} ->
          {:error, {:worktree_instance_read_failed, reason}}
      end
    end
  end

  defp linked_worktree_git_dir(worktree_cwd, opts) do
    expanded = Path.expand(worktree_cwd)

    with true <- File.dir?(expanded) || {:error, :missing_directory},
         {:ok, git_dir_out, 0} <- run_git(expanded, ["rev-parse", "--git-dir"], opts),
         {:ok, common_dir_out, 0} <- run_git(expanded, ["rev-parse", "--git-common-dir"], opts) do
      git_dir = canonical_path(Path.expand(String.trim(git_dir_out), expanded))
      common_dir = canonical_path(Path.expand(String.trim(common_dir_out), expanded))

      cond do
        is_nil(git_dir) or is_nil(common_dir) ->
          {:error, :invalid_worktree_git_dir}

        git_dir == common_dir ->
          {:error, :main_worktree}

        not File.dir?(git_dir) ->
          {:error, :invalid_worktree_git_dir}

        not String.starts_with?(git_dir, common_dir <> "/") ->
          {:error, :invalid_worktree_git_dir}

        true ->
          {:ok, git_dir}
      end
    else
      {:ok, _out, _code} -> {:error, :not_git_repo}
      {:error, _} = err -> err
    end
  end

  @doc "Moves a worktree into an existing directory under its original basename."
  def move_into(repo_root, source, parent, opts) do
    case run_git(repo_root, ["worktree", "move", source, parent], opts) do
      {:ok, _, 0} -> :ok
      {:ok, output, code} -> {:error, {:git_worktree_move_failed, code, String.trim(output)}}
      error -> error
    end
  end

  @doc """
  Removes `worktree_cwd` using Git's standard `git worktree remove` command
  (never `--force`).
  """
  @spec remove_worktree(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def remove_worktree(repo_root, worktree_cwd, opts \\ [])
      when is_binary(repo_root) and is_binary(worktree_cwd) do
    expanded_repo = Path.expand(repo_root)
    expanded_wt = Path.expand(worktree_cwd)

    case run_git(expanded_repo, ["worktree", "remove", expanded_wt], opts) do
      {:ok, _output, 0} ->
        :ok

      {:ok, output, code} ->
        {:error, {:git_worktree_remove_failed, code, String.trim(output)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- Private helpers ---

  defp validate_wt_status(%{status: :ok, is_worktree: true}), do: :ok
  defp validate_wt_status(%{status: :ok, is_worktree: false}), do: {:error, :main_worktree}
  defp validate_wt_status(%{status: status}), do: {:error, status}

  defp parse_porcelain_entry(block, main?) do
    lines = String.split(block, "\n", trim: true)

    raw_path =
      Enum.find_value(lines, fn line ->
        case String.split(line, " ", parts: 2) do
          ["worktree", p] -> p
          _ -> nil
        end
      end)

    if is_binary(raw_path) and raw_path != "" do
      head =
        Enum.find_value(lines, fn line ->
          case String.split(line, " ", parts: 2) do
            ["HEAD", sha] -> sha
            _ -> nil
          end
        end)

      branch =
        Enum.find_value(lines, fn line ->
          case String.split(line, " ", parts: 2) do
            ["branch", "refs/heads/" <> short] -> short
            ["branch", other] -> Path.basename(other)
            _ -> nil
          end
        end)

      %{
        path: Path.expand(raw_path),
        canonical_path: canonical_path(raw_path),
        head: head,
        branch: branch,
        detached: Enum.any?(lines, &(&1 == "detached")),
        bare: Enum.any?(lines, &(&1 == "bare")),
        locked: Enum.any?(lines, &String.starts_with?(&1, "locked")),
        prunable: Enum.any?(lines, &String.starts_with?(&1, "prunable")),
        main?: main?
      }
    else
      nil
    end
  end

  defp current_branch(repo_root, opts) do
    case run_git(repo_root, ["symbolic-ref", "--short", "-q", "HEAD"], opts) do
      {:ok, output, 0} ->
        trimmed = String.trim(output)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp origin_head_branch(repo_root, opts) do
    case run_git(repo_root, ["symbolic-ref", "--short", "-q", "refs/remotes/origin/HEAD"], opts) do
      {:ok, output, 0} ->
        trimmed = String.trim(output)

        case String.replace_prefix(trimmed, "origin/", "") do
          "" -> nil
          branch -> branch
        end

      _ ->
        nil
    end
  end

  defp first_existing_branch(repo_root, candidates, opts) do
    Enum.find(candidates, fn branch ->
      match?({:ok, _sha}, GitWorkspace.resolve_ref(repo_root, branch, opts))
    end)
  end

  defp extract_dirty_paths(raw) do
    raw
    |> String.split(<<0>>, trim: true)
    |> Enum.reduce([], fn token, acc ->
      case token do
        <<_x::binary-size(1), _y::binary-size(1), " ", path::binary>> when path != "" ->
          [path | acc]

        _ ->
          acc
      end
    end)
    |> Enum.reverse()
    |> Enum.uniq()
    |> Enum.take(10)
  end

  defp run_git(cwd, args, opts) do
    case Keyword.get(opts, :git_runner) do
      runner when is_function(runner, 2) ->
        runner.(cwd, args)

      _ ->
        timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
        exec_git(cwd, args, timeout_ms)
    end
  end

  defp exec_git(cwd, args, timeout_ms) do
    case System.find_executable("git") do
      nil ->
        {:error, :git_not_found}

      git ->
        task =
          Task.async(fn ->
            System.cmd(git, args,
              cd: cwd,
              env: [{"GIT_OPTIONAL_LOCKS", "0"}],
              stderr_to_stdout: true
            )
          end)

        case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
          {:ok, {output, code}} -> {:ok, output, code}
          nil -> {:error, :timeout}
        end
    end
  end

  defp resolve_realpath(path, hops) when hops <= 0, do: Path.expand(path)

  defp resolve_realpath(path, hops) do
    parts = Path.split(Path.expand(path))

    case parts do
      [] ->
        path

      [root | rest] ->
        walk_realpath(root, rest, hops)
    end
  end

  defp walk_realpath(acc, [], _hops), do: acc

  defp walk_realpath(acc, [segment | rest], hops) do
    candidate = Path.join(acc, segment)

    case File.read_link(candidate) do
      {:ok, target} ->
        resolved_target =
          if Path.type(target) == :absolute do
            target
          else
            Path.expand(target, acc)
          end

        next_path =
          case rest do
            [] -> resolved_target
            _ -> Path.join([resolved_target | rest])
          end

        resolve_realpath(next_path, hops - 1)

      {:error, _} ->
        walk_realpath(candidate, rest, hops)
    end
  end
end
