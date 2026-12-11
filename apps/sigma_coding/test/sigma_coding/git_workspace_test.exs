defmodule Sigma.Coding.GitWorkspaceTest do
  use ExUnit.Case, async: true

  alias Sigma.Coding.GitWorkspace

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
        "sigma_git_workspace_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base}
  end

  defp init_repo!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "-b", "main"])
    git!(dir, ["config", "user.email", "test@sigma.local"])
    git!(dir, ["config", "user.name", "Sigma Test"])
    dir
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  test "returns recognizable states for missing directory and non-git directory", %{base: base} do
    missing = Path.join(base, "does_not_exist")
    assert {:ok, summary} = GitWorkspace.summary(missing)
    assert summary.status == :missing_directory

    plain = Path.join(base, "plain_dir")
    File.mkdir_p!(plain)
    File.write!(Path.join(plain, "notes.txt"), "hello\n")

    assert {:ok, summary} = GitWorkspace.summary(plain)
    assert summary.status == :not_git_repo
    assert summary.staged == []
    assert summary.unstaged == []
    assert summary.untracked == []

    assert {:ok, patch} = GitWorkspace.file_patch(plain, :unstaged, "notes.txt")
    assert patch.status == :not_git_repo

    assert {:ok, listed} = GitWorkspace.list_files(plain)
    assert listed.source == :walk
    assert listed.files == ["notes.txt"]
  end

  test "identifies empty git repository before first commit and reads staged and untracked diffs",
       %{
         base: base
       } do
    repo = init_repo!(Path.join(base, "empty_repo"))

    assert {:ok, summary} = GitWorkspace.summary(repo)
    assert summary.status == :ok
    assert summary.empty_repo == true
    assert summary.head_sha == nil
    assert summary.branch == "main"
    assert summary.counts.total_entries == 0

    File.write!(Path.join(repo, "staged.txt"), "first line\nsecond line\n")
    git!(repo, ["add", "staged.txt"])
    File.write!(Path.join(repo, "untracked.txt"), "draft\n")

    assert {:ok, summary} = GitWorkspace.summary(repo)
    assert summary.empty_repo == true
    assert Enum.map(summary.staged, & &1.path) == ["staged.txt"]
    assert Enum.map(summary.untracked, & &1.path) == ["untracked.txt"]

    assert {:ok, staged_patch} = GitWorkspace.file_patch(repo, :staged, "staged.txt")
    assert staged_patch.status == :ok
    assert staged_patch.additions == 2
    assert Enum.any?(staged_patch.lines, &(&1.type == :add and &1.text == "+first line"))

    assert {:ok, untracked_patch} = GitWorkspace.file_patch(repo, :untracked, "untracked.txt")
    assert untracked_patch.status == :ok
    assert untracked_patch.additions == 1
    assert Enum.any?(untracked_patch.lines, &(&1.type == :add and &1.text == "+draft"))
  end

  test "places a file with both staged and unstaged changes in both views with distinct patches",
       %{
         base: base
       } do
    repo = init_repo!(Path.join(base, "both_scopes"))
    File.write!(Path.join(repo, "dual.ex"), "line1\nline2\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "initial"])

    # Stage one change
    File.write!(Path.join(repo, "dual.ex"), "line1\nstaged_change\n")
    git!(repo, ["add", "dual.ex"])

    # Make an additional unstaged change on the same file
    File.write!(Path.join(repo, "dual.ex"), "line1\nstaged_change\nunstaged_change\n")

    assert {:ok, summary} = GitWorkspace.summary(repo)
    assert summary.status == :ok
    assert summary.empty_repo == false
    assert Enum.map(summary.staged, & &1.path) == ["dual.ex"]
    assert Enum.map(summary.unstaged, & &1.path) == ["dual.ex"]
    assert summary.counts.staged == 1
    assert summary.counts.unstaged == 1
    assert summary.counts.unique_files == 1

    assert {:ok, staged_patch} = GitWorkspace.file_patch(repo, :staged, "dual.ex")
    assert staged_patch.status == :ok
    assert staged_patch.patch =~ "+staged_change"
    refute staged_patch.patch =~ "+unstaged_change"

    assert {:ok, unstaged_patch} = GitWorkspace.file_patch(repo, :unstaged, "dual.ex")
    assert unstaged_patch.status == :ok
    assert unstaged_patch.patch =~ "+unstaged_change"
  end

  test "handles renames, unicode/spaced paths, binary, large, and truncated diffs", %{base: base} do
    repo = init_repo!(Path.join(base, "rich_cases"))
    File.write!(Path.join(repo, "old name.txt"), "alpha\nbeta\n")
    File.write!(Path.join(repo, "big.txt"), "base\n")
    File.write!(Path.join(repo, "bin.dat"), <<1, 2, 3, 0, 4, 5>>)
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "base"])

    # Rename + edit in working tree
    git!(repo, ["mv", "old name.txt", "新 文件.txt"])
    File.write!(Path.join(repo, "新 文件.txt"), "alpha\nbeta\ngamma\n")

    # Binary tracked modification + binary untracked file
    File.write!(Path.join(repo, "bin.dat"), <<1, 2, 3, 0, 9, 9, 9>>)
    File.write!(Path.join(repo, "untracked.bin"), <<0, 1, 2, 3, 4>>)

    # Large untracked file
    File.write!(Path.join(repo, "huge.txt"), String.duplicate("x", 2_000))

    # Large tracked diff that hits truncation limit
    big_content = Enum.map_join(1..200, "\n", &"line #{&1}: #{String.duplicate("a", 40)}")
    File.write!(Path.join(repo, "big.txt"), big_content <> "\n")

    assert {:ok, summary} = GitWorkspace.summary(repo, max_file_bytes: 1_000)

    renamed = Enum.find(summary.staged, &(&1.path == "新 文件.txt"))
    assert renamed != nil
    assert renamed.status_code == "R"
    assert renamed.old_path == "old name.txt"

    assert Enum.any?(summary.unstaged, &(&1.path == "新 文件.txt"))
    assert Enum.find(summary.unstaged, &(&1.path == "bin.dat")).binary == true
    assert Enum.find(summary.untracked, &(&1.path == "untracked.bin")).binary == true
    assert Enum.find(summary.untracked, &(&1.path == "huge.txt")).large == true

    assert {:ok, rename_patch} =
             GitWorkspace.file_patch(repo, :staged, "新 文件.txt", old_path: "old name.txt")

    assert rename_patch.status == :ok
    assert rename_patch.patch =~ "rename from old name.txt"
    assert rename_patch.patch =~ "rename to 新 文件.txt"

    assert {:ok, bin_patch} = GitWorkspace.file_patch(repo, :unstaged, "bin.dat")
    assert bin_patch.status == :binary
    assert bin_patch.binary == true

    assert {:ok, bin_untracked} = GitWorkspace.file_patch(repo, :untracked, "untracked.bin")
    assert bin_untracked.status == :binary

    assert {:ok, large_untracked} =
             GitWorkspace.file_patch(repo, :untracked, "huge.txt", max_file_bytes: 1_000)

    assert large_untracked.status == :large
    assert large_untracked.large == true

    assert {:ok, truncated_patch} =
             GitWorkspace.file_patch(repo, :unstaged, "big.txt", max_bytes: 512, max_lines: 20)

    assert truncated_patch.status == :truncated
    assert truncated_patch.truncated == true
    assert length(truncated_patch.lines) <= 20
  end

  test "isolates linked git worktree status and branch from main repository", %{base: base} do
    repo = init_repo!(Path.join(base, "main_repo"))
    File.write!(Path.join(repo, "app.ex"), "v1\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "init"])

    wt = Path.join(base, "wt_feature")
    git!(repo, ["worktree", "add", "-b", "feat/diff-check", wt])

    # Modify main repo and worktree differently
    File.write!(Path.join(repo, "main_only.txt"), "main\n")
    File.write!(Path.join(wt, "wt_only.txt"), "worktree\n")

    assert {:ok, main_summary} = GitWorkspace.summary(repo)
    assert main_summary.branch == "main"
    assert main_summary.is_worktree == false
    assert Enum.map(main_summary.untracked, & &1.path) == ["main_only.txt"]

    assert {:ok, wt_summary} = GitWorkspace.summary(wt)
    assert wt_summary.branch == "feat/diff-check"
    assert wt_summary.is_worktree == true
    assert Enum.map(wt_summary.untracked, & &1.path) == ["wt_only.txt"]
  end

  test "bounds summary file list when max_files is exceeded", %{base: base} do
    repo = init_repo!(Path.join(base, "bounded_files"))
    File.write!(Path.join(repo, "seed.txt"), "seed\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "seed"])

    for i <- 1..5 do
      File.write!(Path.join(repo, "file_#{i}.txt"), "body #{i}\n")
    end

    assert {:ok, summary} = GitWorkspace.summary(repo, max_files: 2)
    assert summary.truncated_files == true
    assert summary.omitted_files == 3
    assert length(summary.untracked) == 2
    assert summary.counts.untracked == 5
  end

  test "parses apply_patch freeform input into structured previews" do
    patch = """
    *** Begin Patch
    *** Add File: lib/new.ex
    +defmodule New do
    +end
    *** Update File: lib/old.ex
    *** Move to: lib/renamed.ex
    @@ -1,2 +1,2 @@
     defmodule Old do
    -  def a, do: 1
    +  def a, do: 2
     end
    *** Delete File: lib/dead.ex
    *** End Patch
    """

    files = GitWorkspace.parse_apply_patch(patch)
    assert [add, move, del] = files
    assert add.action == "add" and add.path == "lib/new.ex" and add.additions == 2
    assert move.action == "move" and move.path == "lib/old.ex" and move.moveTo == "lib/renamed.ex"
    assert move.additions == 1 and move.deletions == 1
    assert del.action == "delete" and del.path == "lib/dead.ex"
  end

  test "file_patch uses literal pathspecs for glob-like filenames across staged, unstaged, and renames",
       %{base: base} do
    repo = init_repo!(Path.join(base, "literal_pathspec_repo"))
    File.mkdir_p!(Path.join(repo, "pages"))
    File.write!(Path.join(repo, "pages/[id].tsx"), "export const id = 1;\n")
    File.write!(Path.join(repo, "pages/i.tsx"), "export const i = 1;\n")
    File.write!(Path.join(repo, "pages/d.tsx"), "export const d = 1;\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "initial pages"])

    # Unstaged edits to both pages/[id].tsx and pages/i.tsx + pages/d.tsx
    File.write!(Path.join(repo, "pages/[id].tsx"), "export const id = 2;\n")
    File.write!(Path.join(repo, "pages/i.tsx"), "export const i = 2;\n")
    File.write!(Path.join(repo, "pages/d.tsx"), "export const d = 2;\n")

    assert {:ok, unstaged_patch} = GitWorkspace.file_patch(repo, :unstaged, "pages/[id].tsx")
    assert unstaged_patch.status == :ok
    assert unstaged_patch.patch =~ "pages/[id].tsx"
    assert unstaged_patch.patch =~ "+export const id = 2;"
    refute unstaged_patch.patch =~ "pages/i.tsx"
    refute unstaged_patch.patch =~ "pages/d.tsx"

    # Stage all and verify staged literal pathspec
    git!(repo, ["add", "pages/[id].tsx", "pages/i.tsx", "pages/d.tsx"])

    assert {:ok, staged_patch} = GitWorkspace.file_patch(repo, :staged, "pages/[id].tsx")
    assert staged_patch.status == :ok
    assert staged_patch.patch =~ "pages/[id].tsx"
    assert staged_patch.patch =~ "+export const id = 2;"
    refute staged_patch.patch =~ "pages/i.tsx"
    refute staged_patch.patch =~ "pages/d.tsx"

    # Commit, then rename pages/[id].tsx -> pages/[slug].tsx while editing pages/i.tsx and pages/s.tsx
    git!(repo, ["commit", "-m", "update pages"])
    File.write!(Path.join(repo, "pages/s.tsx"), "export const s = 1;\n")
    git!(repo, ["add", "pages/s.tsx"])
    git!(repo, ["commit", "-m", "add s"])

    git!(repo, ["mv", "pages/[id].tsx", "pages/[slug].tsx"])
    File.write!(Path.join(repo, "pages/i.tsx"), "export const i = 3;\n")
    File.write!(Path.join(repo, "pages/s.tsx"), "export const s = 2;\n")
    git!(repo, ["add", "pages/i.tsx", "pages/s.tsx"])

    assert {:ok, rename_patch} =
             GitWorkspace.file_patch(repo, :staged, "pages/[slug].tsx",
               old_path: "pages/[id].tsx"
             )

    assert rename_patch.status == :ok
    assert rename_patch.patch =~ "rename from pages/[id].tsx"
    assert rename_patch.patch =~ "rename to pages/[slug].tsx"
    refute rename_patch.patch =~ "pages/i.tsx"
    refute rename_patch.patch =~ "pages/s.tsx"
  end

  test "review_input keeps untracked symlinks within repository semantics and never reads symlink targets",
       %{base: base} do
    repo = init_repo!(Path.join(base, "symlink_review_repo"))
    File.write!(Path.join(repo, "tracked.ex"), "defmodule Tracked do end\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "base"])

    # External file outside repository
    external_secret = Path.join(base, "outside_shared_config.txt")
    File.write!(external_secret, "TOP_SECRET_OUTSIDE_REPO_CONTENT\n")

    # 1. Untracked symlink pointing outside repository
    File.ln_s!(external_secret, Path.join(repo, "shared_link.txt"))
    # 2. Broken/dangling untracked symlink
    File.ln_s!("/nonexistent/dangling/target.conf", Path.join(repo, "broken_link.txt"))
    # 3. Regular untracked file
    File.write!(
      Path.join(repo, "regular_new.ex"),
      "defmodule RegularNew do\n  def ok, do: :ok\nend\n"
    )

    assert {:ok, summary} = GitWorkspace.summary(repo)
    assert Enum.find(summary.untracked, &(&1.path == "shared_link.txt")).file_type == :symlink
    assert Enum.find(summary.untracked, &(&1.path == "broken_link.txt")).file_type == :symlink
    assert Enum.find(summary.untracked, &(&1.path == "regular_new.ex")).file_type == :regular

    assert {:ok, prepared} = GitWorkspace.review_input(repo, %{"type" => "uncommitted"})
    assert prepared.snapshot["input_complete"] == true

    # External symlink target content MUST NOT be leaked into review input
    refute prepared.content =~ "TOP_SECRET_OUTSIDE_REPO_CONTENT"

    # Git symlink semantics (mode 120000 + link target path) MUST be shown for both valid & broken links
    assert prepared.content =~ "shared_link.txt"
    assert prepared.content =~ "new file mode 120000"
    assert prepared.content =~ "+#{external_secret}"
    assert prepared.content =~ "broken_link.txt"
    assert prepared.content =~ "+/nonexistent/dangling/target.conf"
    # Regular untracked file content IS included
    assert prepared.content =~ "defmodule RegularNew"

    assert {:ok, before_edit} = GitWorkspace.mutation_snapshot(repo)
    File.write!(external_secret, "shared configuration updated outside the repository")
    assert {:ok, ^before_edit} = GitWorkspace.mutation_snapshot(repo)
  end
end
