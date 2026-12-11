defmodule Sigma.Web.WorktreeLifecycle do
  @moduledoc """
  Read-only Git worktree status, independent session archiving, and explicit
  user-triggered safe worktree cleanup.

  Archiving a session records an independent archive record in `.meta.json` and
  never deletes the worktree or transfers directory ownership.

  Worktree cleanup is a separate, explicit action that re-verifies:
    1. Explicit `"sigma_created"` ownership (rejecting user-attached, inherited,
       and legacy `worktree: true` unknown-origin sessions),
    2. Registered linked-worktree identity and the creation marker in its Git admin directory,
    3. Zero other sessions referencing the same canonical worktree path,
    4. Zero active/unconfirmed terminal resources referencing the worktree,
    5. Clean working tree (no staged, unstaged, or untracked files),
    6. Target branch contains the worktree's HEAD commit.

  Removal uses standard `git worktree remove` (without `--force`) and records
  its outcome under `"worktree_cleanup"`, separate from `"archive_record"`.
  """

  alias Sigma.Agent.Runtime
  alias Sigma.Agent.Terminals.ResourceLedger
  alias Sigma.Coding.{GitWorkspace, GitWorktree}
  alias Sigma.Session.{SessionFiles}
  alias Sigma.Session.Storage.JsonlFile

  @type blocker :: %{code: atom(), message: String.t()}

  @doc """
  Returns read-only worktree status, reference counts, archive/cleanup records,
  and cleanup eligibility for a session.
  """
  @spec status(String.t(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def status(workdir, session_id, sessions_dir, opts \\ [])
      when is_binary(workdir) and is_binary(session_id) and is_binary(sessions_dir) do
    with :ok <- require_valid_session_id(session_id),
         {:ok, meta} <- read_session_meta(sessions_dir, session_id),
         {:ok, cwd} <- resolve_session_cwd(workdir, sessions_dir, session_id, meta) do
      origin = GitWorktree.normalize_origin(meta)
      git_status = read_git_status(cwd, opts)
      target_branch = resolve_target_branch(workdir, meta, opts)
      other_sessions = other_referencing_sessions(sessions_dir, session_id, cwd)
      terminal_check = check_terminals(workdir, [session_id | other_sessions], opts)

      {eligible?, blockers, verified_identity, instance_verified?, head_contained?} =
        evaluate_cleanup_eligibility(
          workdir,
          cwd,
          origin,
          meta["worktree_instance_id"],
          git_status,
          other_sessions,
          terminal_check,
          target_branch,
          opts
        )

      {:ok,
       %{
         session_id: session_id,
         workdir: Path.expand(workdir),
         cwd: cwd,
         canonical_cwd: GitWorktree.canonical_path(cwd),
         branch: git_status[:branch] || meta["branch"],
         detached: git_status[:detached] == true,
         head_sha: git_status[:head_sha],
         exists: git_status[:exists] == true,
         git_status: git_status[:status],
         is_worktree: git_status[:is_worktree] == true or meta["worktree"] == true,
         git_linked_worktree?: verified_identity == :ok,
         worktree_instance_verified?: instance_verified?,
         clean: git_status[:clean],
         upstream: git_status[:upstream],
         ahead: git_status[:ahead],
         behind: git_status[:behind],
         origin: origin,
         origin_label: GitWorktree.origin_label(origin),
         target_branch: target_branch,
         head_contained_in_target?: head_contained?,
         other_referencing_sessions: other_sessions,
         active_terminals: terminal_check.active_count,
         terminal_status_confirmed?: terminal_check.confirmed?,
         archived?: meta["archived"] == true,
         archived_at: meta["archived_at"],
         archive_record: meta["archive_record"],
         worktree_cleanup: meta["worktree_cleanup"],
         cleanup_eligible?: eligible?,
         cleanup_blockers: blockers
       }}
    end
  end

  @doc """
  Archives a session independently without modifying worktree ownership or
  deleting any working directory.
  """
  @spec archive_session(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def archive_session(workdir, session_id, sessions_dir, opts \\ [])
      when is_binary(workdir) and is_binary(session_id) and is_binary(sessions_dir) do
    with :ok <- require_valid_session_id(session_id) do
      with_idle_session(workdir, session_id, fn ->
        with {:ok, meta} <- read_session_meta(sessions_dir, session_id),
             {:ok, cwd} <- resolve_session_cwd(workdir, sessions_dir, session_id, meta) do
          now = now_iso8601(opts)
          origin = GitWorktree.normalize_origin(meta)

          record = %{
            "status" => "archived",
            "archived_at" => now,
            "cwd" => cwd,
            "worktree_origin" => Atom.to_string(origin)
          }

          updates = %{
            "archived" => true,
            "archived_at" => now,
            "archive_record" => record
          }

          case SessionFiles.update_metadata_inside(sessions_dir, session_id, updates) do
            :ok -> {:ok, %{session_id: session_id, archived: true, archive_record: record}}
            {:error, _reason} = error -> error
          end
        end
      end)
    end
  end

  @doc """
  Unarchives a session independently, preserving any recorded worktree cleanup
  metadata and ownership fields.
  """
  @spec unarchive_session(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def unarchive_session(workdir, session_id, sessions_dir, opts \\ [])
      when is_binary(workdir) and is_binary(session_id) and is_binary(sessions_dir) do
    with :ok <- require_valid_session_id(session_id) do
      with_idle_session(workdir, session_id, fn ->
        now = now_iso8601(opts)

        record = %{
          "status" => "active",
          "restored_at" => now
        }

        updates = %{
          "archived" => false,
          "archived_at" => nil,
          "archive_record" => record
        }

        case SessionFiles.update_metadata_inside(sessions_dir, session_id, updates) do
          :ok -> {:ok, %{session_id: session_id, archived: false, archive_record: record}}
          {:error, _reason} = error -> error
        end
      end)
    end
  end

  @doc """
  Explicitly removes a Sigma-created worktree after freshly verifying all
  ownership, reference, cleanliness, and merge preconditions.

  The cleanup result is persisted in `.meta.json` under `"worktree_cleanup"`,
  completely separate from `"archive_record"`. Failed removals remain retryable
  and keep the directory intact.
  """
  @spec cleanup_worktree(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def cleanup_worktree(workdir, session_id, sessions_dir, opts \\ [])
      when is_binary(workdir) and is_binary(session_id) and is_binary(sessions_dir) do
    with :ok <- require_valid_session_id(session_id) do
      # Archived sessions may have no Agent to serialize concurrent cleanup clicks.
      :global.trans(
        {{__MODULE__, Path.expand(sessions_dir), session_id}, self()},
        fn ->
          with_idle_session(workdir, session_id, fn ->
            do_cleanup_worktree(workdir, session_id, sessions_dir, opts)
          end)
        end,
        [node()]
      )
    end
  end

  # --- Private implementation ---

  defp do_cleanup_worktree(workdir, session_id, sessions_dir, opts) do
    with {:ok, meta} <- read_session_meta(sessions_dir, session_id),
         {:ok, cwd} <- resolve_session_cwd(workdir, sessions_dir, session_id, meta),
         :ok <- recover_cleanup(workdir, cwd, meta["worktree_cleanup"], opts) do
      now = now_iso8601(opts)
      origin = GitWorktree.normalize_origin(meta)
      target_branch = resolve_target_branch(workdir, meta, opts)

      case verify_all_preconditions(
             workdir,
             session_id,
             sessions_dir,
             cwd,
             origin,
             meta["worktree_instance_id"],
             target_branch,
             opts
           ) do
        {:ok, %{head_sha: head_sha, target_branch: resolved_target}} ->
          execute_removal(
            workdir,
            session_id,
            sessions_dir,
            cwd,
            head_sha,
            resolved_target,
            meta["worktree_instance_id"],
            now,
            opts
          )

        {:refuse, code, message} ->
          record = %{
            "status" => "refused",
            "at" => now,
            "cwd" => cwd,
            "target_branch" => target_branch,
            "reason" => Atom.to_string(code),
            "message" => message,
            "retryable" => true
          }

          _ = persist_cleanup_record(sessions_dir, session_id, record)
          {:error, %{code: code, message: message, retryable: true, record: record}}
      end
    end
  end

  defp verify_all_preconditions(
         workdir,
         session_id,
         sessions_dir,
         cwd,
         origin,
         instance_id,
         target_branch,
         opts
       ) do
    with :ok <- check_origin(origin),
         {:ok, %{status: wt_status}} <- check_git_identity(workdir, cwd, opts),
         :ok <- check_other_sessions(sessions_dir, session_id, cwd),
         :ok <- check_terminal_references(workdir, session_id, opts),
         :ok <- check_clean_working_tree(cwd, opts),
         {:ok, resolved_target} <-
           check_target_contains_head(workdir, wt_status, target_branch, opts),
         :ok <- before_remove(opts),
         :ok <- check_instance_ownership(cwd, instance_id, opts) do
      {:ok, %{head_sha: wt_status.head_sha, target_branch: resolved_target}}
    end
  end

  defp before_remove(opts) do
    if hook = Keyword.get(opts, :before_remove_hook), do: hook.()
    :ok
  end

  defp check_instance_ownership(cwd, instance_id, opts) do
    case GitWorktree.verify_instance_ownership(cwd, instance_id, opts) do
      :ok ->
        :ok

      {:error, :missing_worktree_instance_id} ->
        {:refuse, :missing_worktree_instance_id,
         "Session metadata does not identify a verified Sigma worktree instance. Keeping directory."}

      {:error, :worktree_instance_unverified} ->
        {:refuse, :worktree_instance_unverified,
         "Worktree does not carry Sigma's instance ownership marker (it may have been recreated manually). Keeping directory."}

      {:error, :worktree_instance_mismatch} ->
        {:refuse, :worktree_instance_mismatch,
         "Worktree instance identity does not match the Sigma-created worktree recorded for this session. Keeping directory."}

      {:error, reason} ->
        {:refuse, :worktree_instance_check_failed,
         "Could not verify Sigma worktree instance ownership (#{inspect(reason)}). Keeping directory."}
    end
  end

  defp execute_removal(
         workdir,
         session_id,
         sessions_dir,
         cwd,
         head_sha,
         target_branch,
         instance_id,
         now,
         opts
       ) do
    nonce = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    holding = holding_path(cwd, nonce)

    record = %{
      "status" => "removing",
      "at" => now,
      "cwd" => cwd,
      "head_sha" => head_sha,
      "target_branch" => target_branch,
      "holding_id" => nonce,
      "retryable" => true,
      "message" =>
        "Cleanup in progress. Any moved worktree is preserved at #{holding} until removal completes."
    }

    # Persist the holding location before the first Git move so a restarted
    # process can restore the directory before rechecking every precondition.
    parent = Path.dirname(holding)

    with :ok <- File.mkdir(parent) do
      try do
        with :ok <- persist_cleanup_record(sessions_dir, session_id, record) do
          result =
            case GitWorktree.move_into(workdir, cwd, parent, opts) do
              :ok ->
                remove_or_restore(workdir, cwd, holding, instance_id, target_branch, opts)

              {:error, reason} = error ->
                if File.lstat(holding) == {:error, :enoent}, do: error, else: {:preserved, reason}
            end

          finish_removal(sessions_dir, session_id, record, result)
        end
      after
        File.rmdir(parent)
      end
    end
  end

  defp remove_or_restore(workdir, cwd, holding, instance_id, target_branch, opts) do
    # The original cwd may already refer to a completely different tree.
    # Only remove the instance now held under our unique directory.
    case remove_held(workdir, holding, instance_id, target_branch, opts) do
      :ok ->
        :ok

      failure ->
        case restore_held(workdir, cwd, holding, opts) do
          :ok -> failure
          {:error, reason} -> {:preserved, reason}
        end
    end
  end

  defp remove_held(workdir, holding, instance_id, target_branch, opts) do
    with :ok <- check_instance_ownership(holding, instance_id, opts),
         {:ok, %{status: wt_status}} <- check_git_identity(workdir, holding, opts),
         {:ok, _} <- check_target_contains_head(workdir, wt_status, target_branch, opts) do
      GitWorktree.remove_worktree(workdir, holding, opts)
    end
  end

  defp holding_path(cwd, nonce) do
    Path.join([Path.dirname(cwd), ".sigma-cleanup-#{nonce}", Path.basename(cwd)])
  end

  defp recover_cleanup(
         workdir,
         cwd,
         %{"status" => status, "cwd" => cwd, "holding_id" => nonce},
         opts
       )
       when status in ["removing", "recovery_required"] and is_binary(nonce) do
    if Regex.match?(~r/\A[0-9a-f]{32}\z/, nonce) do
      holding = holding_path(cwd, nonce)

      case File.lstat(holding) do
        {:ok, %File.Stat{type: :directory}} ->
          case restore_held(workdir, cwd, holding, opts) do
            :ok ->
              File.rmdir(Path.dirname(holding))
              :ok

            {:error, reason} ->
              {:error,
               %{
                 code: :recovery_required,
                 message: preserve_message(holding, reason),
                 retryable: true
               }}
          end

        {:error, :enoent} ->
          if File.dir?(cwd) do
            File.rmdir(Path.dirname(holding))
            :ok
          else
            {:error,
             %{
               code: :cleanup_outcome_unknown,
               retryable: true,
               message:
                 "Neither the original directory nor #{holding} is available to confirm the cleanup outcome."
             }}
          end

        other ->
          {:error,
           %{code: :recovery_required, message: preserve_message(holding, other), retryable: true}}
      end
    else
      {:error, :invalid_worktree_cleanup_record}
    end
  end

  defp recover_cleanup(_workdir, _cwd, _previous, _opts), do: :ok

  defp restore_held(workdir, cwd, holding, opts) do
    # Git computes parent/basename(holding) itself. If cwd is occupied, never
    # pass it as a destination directory, which would nest one tree in another.
    with {:error, :enoent} <- File.lstat(cwd),
         {:ok, _} <- GitWorktree.verify_linked_worktree(workdir, holding, opts) do
      GitWorktree.move_into(workdir, holding, Path.dirname(cwd), opts)
    else
      {:ok, %File.Stat{}} -> {:error, :original_path_occupied}
      error -> error
    end
  end

  defp preserve_message(holding, reason),
    do:
      "Cleanup stopped. Check #{holding} and the original directory before retrying (#{inspect(reason)})."

  defp finish_removal(sessions_dir, session_id, record, :ok) do
    removed =
      record
      |> Map.drop(["holding_id"])
      |> Map.merge(%{
        "status" => "removed",
        "retryable" => false,
        "reason" => nil,
        "message" => "Worktree removed via git worktree remove."
      })

    case persist_cleanup_record(sessions_dir, session_id, removed) do
      :ok -> {:ok, %{session_id: session_id, removed: true, record: removed}}
      {:error, reason} -> {:error, {:cleanup_record_persistence_failed, removed, reason}}
    end
  end

  defp finish_removal(sessions_dir, session_id, record, failure) do
    {code, status, message} =
      case failure do
        {:refuse, code, message} ->
          {code, "refused", message}

        {:preserved, reason} ->
          path = holding_path(record["cwd"], record["holding_id"])
          {:recovery_required, "recovery_required", preserve_message(path, reason)}

        {:error, reason} ->
          {:remove_failed, "failed", format_remove_error(reason)}
      end

    failed =
      Map.merge(record, %{
        "status" => status,
        "reason" => Atom.to_string(code),
        "message" => message
      })

    case persist_cleanup_record(sessions_dir, session_id, failed) do
      :ok -> {:error, %{code: code, message: message, retryable: true, record: failed}}
      {:error, reason} -> {:error, {:cleanup_record_persistence_failed, failed, reason}}
    end
  end

  defp persist_cleanup_record(sessions_dir, session_id, record) do
    SessionFiles.update_metadata_inside(sessions_dir, session_id, %{"worktree_cleanup" => record})
  end

  defp check_origin(:sigma_created), do: :ok

  defp check_origin(:user_attached) do
    {:refuse, :user_attached_worktree,
     "Worktree was attached by the user, not created by Sigma. Keeping directory."}
  end

  defp check_origin(:inherited) do
    {:refuse, :inherited_worktree,
     "This session inherited a shared worktree directory and does not own it. Keeping directory."}
  end

  defp check_origin(:unknown) do
    {:refuse, :unknown_worktree_origin,
     "Worktree origin is unknown (legacy session record). Keeping directory."}
  end

  defp check_origin(:none) do
    {:refuse, :not_a_worktree_session,
     "Session is not bound to a Sigma-created worktree. Keeping directory."}
  end

  defp check_git_identity(workdir, cwd, opts) do
    case GitWorktree.verify_linked_worktree(workdir, cwd, opts) do
      {:ok, verified} ->
        {:ok, verified}

      {:error, :missing_directory} ->
        {:refuse, :missing_directory, "Worktree directory does not exist on disk."}

      {:error, :main_worktree} ->
        {:refuse, :main_worktree,
         "Directory is the repository's main working tree, not a linked worktree. Keeping directory."}

      {:error, :not_registered_worktree} ->
        {:refuse, :not_registered_worktree,
         "Directory is not registered as a linked worktree of this repository. Keeping directory."}

      {:error, :worktree_repo_mismatch} ->
        {:refuse, :worktree_repo_mismatch,
         "Directory belongs to a different Git repository. Keeping directory."}

      {:error, reason} ->
        {:refuse, :invalid_worktree_identity,
         "Could not confirm linked Git worktree identity (#{inspect(reason)}). Keeping directory."}
    end
  end

  defp check_other_sessions(sessions_dir, session_id, cwd) do
    case other_referencing_sessions(sessions_dir, session_id, cwd) do
      [] ->
        :ok

      others ->
        {:refuse, :referenced_by_other_sessions,
         "Worktree is still referenced by other session(s): #{Enum.join(others, ", ")}. Keeping directory."}
    end
  end

  defp check_terminal_references(workdir, session_id, opts) do
    case check_terminals(workdir, [session_id], opts) do
      %{confirmed?: false} ->
        {:refuse, :terminal_status_unconfirmed,
         "Active terminal status could not be confirmed. Keeping directory."}

      %{active_count: count} when count > 0 ->
        {:refuse, :active_terminals,
         "Worktree still has #{count} active terminal(s). Close terminals first. Keeping directory."}

      _ ->
        :ok
    end
  end

  defp check_clean_working_tree(cwd, opts) do
    case GitWorktree.working_tree_clean?(cwd, opts) do
      {:ok, true} ->
        :ok

      {:ok, false, dirty_paths} ->
        sample =
          case dirty_paths do
            [] -> ""
            paths -> " (#{Enum.join(Enum.take(paths, 5), ", ")})"
          end

        {:refuse, :dirty_worktree,
         "Worktree has uncommitted or untracked files#{sample}. Keeping directory."}

      {:error, reason} ->
        {:refuse, :dirty_check_failed,
         "Could not verify working tree cleanliness (#{inspect(reason)}). Keeping directory."}
    end
  end

  defp check_target_contains_head(_workdir, %{head_sha: nil}, _target_branch, _opts) do
    {:refuse, :unborn_head,
     "Worktree has no committed HEAD to verify against a target branch. Keeping directory."}
  end

  defp check_target_contains_head(_workdir, _wt_status, nil, _opts) do
    {:refuse, :unknown_target_branch,
     "Could not determine a target branch to verify HEAD containment. Keeping directory."}
  end

  defp check_target_contains_head(workdir, %{head_sha: head_sha}, target_branch, opts) do
    case GitWorktree.head_contained_in?(workdir, head_sha, target_branch, opts) do
      {:ok, true} ->
        {:ok, target_branch}

      {:ok, false} ->
        {:refuse, :unmerged_commits,
         "Worktree HEAD (#{String.slice(head_sha, 0, 7)}) is not contained in target branch `#{target_branch}`. Keeping directory."}

      {:error, reason} ->
        {:refuse, :target_branch_check_failed,
         "Could not verify whether `#{target_branch}` contains HEAD (#{inspect(reason)}). Keeping directory."}
    end
  end

  defp evaluate_cleanup_eligibility(
         workdir,
         cwd,
         origin,
         instance_id,
         git_status,
         other_sessions,
         terminal_check,
         target_branch,
         opts
       ) do
    blockers = []

    blockers =
      case check_origin(origin) do
        :ok -> blockers
        {:refuse, code, msg} -> blockers ++ [%{code: code, message: msg}]
      end

    {verified_identity, blockers} =
      case GitWorktree.verify_linked_worktree(workdir, cwd, opts) do
        {:ok, _verified} ->
          {:ok, blockers}

        {:error, reason} ->
          {:refuse, code, msg} = check_git_identity_error(reason)
          {{:error, reason}, blockers ++ [%{code: code, message: msg}]}
      end

    {instance_verified?, blockers} =
      if origin == :sigma_created and verified_identity == :ok do
        case check_instance_ownership(cwd, instance_id, opts) do
          :ok -> {true, blockers}
          {:refuse, code, msg} -> {false, blockers ++ [%{code: code, message: msg}]}
        end
      else
        {false, blockers}
      end

    blockers =
      if other_sessions != [] do
        blockers ++
          [
            %{
              code: :referenced_by_other_sessions,
              message:
                "Worktree is still referenced by other session(s): #{Enum.join(other_sessions, ", ")}."
            }
          ]
      else
        blockers
      end

    blockers =
      cond do
        not terminal_check.confirmed? ->
          blockers ++
            [
              %{
                code: :terminal_status_unconfirmed,
                message: "Active terminal status could not be confirmed."
              }
            ]

        terminal_check.active_count > 0 ->
          blockers ++
            [
              %{
                code: :active_terminals,
                message: "Worktree still has #{terminal_check.active_count} active terminal(s)."
              }
            ]

        true ->
          blockers
      end

    blockers =
      case git_status[:clean] do
        true ->
          blockers

        false ->
          blockers ++
            [
              %{
                code: :dirty_worktree,
                message: "Worktree has uncommitted or untracked files."
              }
            ]

        _ ->
          if git_status[:exists] == true and git_status[:status] == :ok do
            blockers ++
              [
                %{
                  code: :dirty_check_failed,
                  message: "Could not verify working tree cleanliness."
                }
              ]
          else
            blockers
          end
      end

    {head_contained?, blockers} =
      if verified_identity == :ok and is_binary(git_status[:head_sha]) and
           is_binary(target_branch) do
        case GitWorktree.head_contained_in?(workdir, git_status[:head_sha], target_branch, opts) do
          {:ok, true} ->
            {true, blockers}

          {:ok, false} ->
            {false,
             blockers ++
               [
                 %{
                   code: :unmerged_commits,
                   message:
                     "Worktree HEAD (#{String.slice(git_status[:head_sha], 0, 7)}) is not contained in `#{target_branch}`."
                 }
               ]}

          {:error, _} ->
            {nil,
             blockers ++
               [
                 %{
                   code: :target_branch_check_failed,
                   message: "Could not verify whether `#{target_branch}` contains HEAD."
                 }
               ]}
        end
      else
        if verified_identity == :ok do
          {nil,
           blockers ++
             [
               %{
                 code: :unknown_target_branch,
                 message: "Could not determine target branch or HEAD commit."
               }
             ]}
        else
          {nil, blockers}
        end
      end

    {blockers == [], blockers, verified_identity, instance_verified?, head_contained?}
  end

  defp check_git_identity_error(:missing_directory),
    do: {:refuse, :missing_directory, "Worktree directory does not exist on disk."}

  defp check_git_identity_error(:main_worktree),
    do: {:refuse, :main_worktree, "Directory is the main working tree, not a linked worktree."}

  defp check_git_identity_error(:not_registered_worktree),
    do: {:refuse, :not_registered_worktree, "Directory is not a registered linked worktree."}

  defp check_git_identity_error(:worktree_repo_mismatch),
    do: {:refuse, :worktree_repo_mismatch, "Directory belongs to a different Git repository."}

  defp check_git_identity_error(reason),
    do: {:refuse, :invalid_worktree_identity, "Invalid Git worktree (#{inspect(reason)})."}

  defp read_git_status(cwd, opts) do
    case GitWorkspace.worktree_status(cwd, opts) do
      {:ok, map} -> map
    end
  end

  defp resolve_target_branch(workdir, meta, opts) do
    explicit =
      case Keyword.get(opts, :target_branch) do
        b when is_binary(b) ->
          trimmed = String.trim(b)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end

    recorded =
      case meta["worktree_target_branch"] do
        b when is_binary(b) ->
          trimmed = String.trim(b)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end

    explicit || recorded || GitWorktree.default_target_branch(workdir, opts)
  end

  defp other_referencing_sessions(sessions_dir, session_id, cwd) do
    target_canonical = GitWorktree.canonical_path(cwd)

    if is_nil(target_canonical) or not File.dir?(sessions_dir) do
      []
    else
      sessions_dir
      |> File.ls!()
      |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
      |> Enum.map(&Path.rootname/1)
      |> Enum.reject(&(&1 == session_id))
      |> Enum.filter(fn other_id ->
        other_cwd = read_other_session_cwd(sessions_dir, other_id)
        other_cwd != nil and GitWorktree.canonical_path(other_cwd) == target_canonical
      end)
      |> Enum.sort()
    end
  end

  defp read_other_session_cwd(sessions_dir, other_id) do
    meta_cwd =
      with {:ok, meta_path} <- SessionFiles.meta_path(sessions_dir, other_id),
           {:ok, raw} <- File.read(meta_path),
           {:ok, %{"cwd" => cwd}} when is_binary(cwd) and cwd != "" <- Formata.JSON.decode(raw) do
        cwd
      else
        _ -> nil
      end

    meta_cwd || read_jsonl_header_cwd(sessions_dir, other_id)
  end

  defp read_jsonl_header_cwd(sessions_dir, session_id) do
    with {:ok, jsonl_path} <- SessionFiles.jsonl_path(sessions_dir, session_id),
         {:ok, entries} <- JsonlFile.read(jsonl_path) do
      Enum.find_value(entries, fn
        %{"type" => "session", "cwd" => cwd} when is_binary(cwd) and cwd != "" -> cwd
        _ -> nil
      end)
    else
      _ -> nil
    end
  end

  defp check_terminals(workdir, session_ids, opts) do
    ledger = Keyword.get(opts, :terminal_ledger, ResourceLedger)
    repo_id = Runtime.normalize_repo_path(workdir)

    Enum.reduce(session_ids, %{confirmed?: true, active_count: 0}, fn sid, acc ->
      try do
        summary = ResourceLedger.summary_scope(ledger, repo_id, sid)

        %{
          confirmed?: acc.confirmed? and summary.trustworthy? == true,
          active_count: acc.active_count + (summary.managed_run_count || 0)
        }
      catch
        :exit, _reason ->
          %{acc | confirmed?: false}
      end
    end)
  end

  defp with_idle_session(workdir, session_id, fun) do
    case Runtime.lookup(workdir, session_id, :agent) do
      agent when is_pid(agent) ->
        case Sigma.Agent.begin_session_operation(agent) do
          :ok ->
            try do
              fun.()
            after
              try do
                Sigma.Agent.end_session_operation(agent)
              catch
                :exit, _ -> :ok
              end
            end

          {:error, _reason} = error ->
            error
        end

      nil ->
        fun.()
    end
  catch
    :exit, reason -> {:error, {:session_unavailable, reason}}
  end

  defp read_session_meta(sessions_dir, session_id) do
    with {:ok, jsonl_path} <- SessionFiles.jsonl_path(sessions_dir, session_id),
         true <- File.regular?(jsonl_path) || {:error, :session_not_found},
         {:ok, meta_path} <- SessionFiles.meta_path(sessions_dir, session_id) do
      case File.read(meta_path) do
        {:ok, raw} ->
          case Formata.JSON.decode(raw) do
            {:ok, map} when is_map(map) -> {:ok, map}
            _ -> {:error, :invalid_session_metadata}
          end

        {:error, :enoent} ->
          {:ok, %{}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp resolve_session_cwd(workdir, sessions_dir, session_id, meta) do
    cwd =
      case meta["cwd"] do
        c when is_binary(c) and c != "" -> c
        _ -> read_jsonl_header_cwd(sessions_dir, session_id) || workdir
      end

    {:ok, Path.expand(cwd)}
  end

  defp require_valid_session_id(session_id) do
    if SessionFiles.valid_session_id?(session_id), do: :ok, else: {:error, :invalid_session_id}
  end

  defp format_remove_error({:git_worktree_remove_failed, _code, ""}),
    do: "git worktree remove failed."

  defp format_remove_error({:git_worktree_remove_failed, _code, output}),
    do: "git worktree remove failed: #{output}"

  defp format_remove_error(reason),
    do: "Worktree removal failed: #{inspect(reason)}"

  defp now_iso8601(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = dt -> DateTime.to_iso8601(dt)
      str when is_binary(str) -> str
      _ -> DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    end
  end
end
