defmodule Sigma.Web.SkillPreview do
  @moduledoc false

  alias Backplane.SkillProtocol.{PreparedSkill, Resource}
  alias Sigma.Session.Skills
  alias Sigma.Session.Skills.{Protocol, RemoteAdapter, Snapshot}

  @max_bytes 512 * 1024

  def load(%Skills.Skill{} = skill, path) do
    case Snapshot.prepare(skill) do
      {:ok, snapshot} ->
        try do
          preview(snapshot.manifest, path, &Snapshot.read(snapshot, &1, max_bytes: @max_bytes))
        after
          Snapshot.release(snapshot)
        end

      {:error, _} when path in [nil, "SKILL.md"] ->
        local_document(skill)

      error ->
        error
    end
  end

  def load(skill, path) do
    with {:ok, prepared} <- RemoteAdapter.preview(skill) do
      remote_file(prepared, path)
    end
  end

  def remote_file(%PreparedSkill{} = prepared, path) do
    with {:ok, preview} <-
           preview(prepared.manifest, path, &Resource.read(prepared, &1, max_bytes: @max_bytes)) do
      {:ok, Map.put(preview, :prepared, prepared)}
    end
  end

  defp preview(manifest, path, read) do
    path = path || manifest.entrypoint
    files = manifest.files |> Enum.map(& &1.path) |> Enum.sort()
    preview = %{entrypoint: manifest.entrypoint, files: files, path: path}

    if path == manifest.entrypoint do
      with {:ok, bytes} <- read.(path),
           {:ok, document} <- Protocol.parse_document(bytes) do
        {:ok, document_preview(preview, document)}
      end
    else
      content =
        case read.(path) do
          {:ok, bytes} -> file_content(path, bytes)
          {:error, %{code: :limit_exceeded}} -> :too_large
          {:error, _} -> :unavailable
        end

      {:ok, Map.put(preview, :content, content)}
    end
  end

  defp local_document(%Skills.Skill{source: :plugin, path: path}) when is_binary(path) do
    with {:ok, content} <- File.read(path),
         {:ok, document} <- Protocol.parse_document(content) do
      {:ok,
       document_preview(
         %{entrypoint: "SKILL.md", path: "SKILL.md", files: ["SKILL.md"]},
         document
       )}
    else
      _ -> {:error, :skill_not_found}
    end
  end

  defp local_document(skill) do
    catalog = Skills.discover_dir(Skills.global_skills_dir(), :global)
    identity = Skills.identity(skill)

    case Enum.find(catalog.entries, &(Skills.identity(&1.skill) == identity)) do
      %{document: document} ->
        {:ok,
         document_preview(
           %{entrypoint: "SKILL.md", path: "SKILL.md", files: ["SKILL.md"]},
           document
         )}

      nil ->
        {:error, :skill_not_found}
    end
  end

  defp document_preview(preview, document) do
    Map.put(preview, :content, {:document, document.frontmatter_raw, document.body_raw})
  end

  defp file_content(path, bytes) do
    case image_type(bytes) do
      nil ->
        cond do
          not String.valid?(bytes) or String.contains?(bytes, <<0>>) -> :unavailable
          String.downcase(Path.extname(path)) in [".md", ".markdown"] -> {:markdown, bytes}
          true -> {:text, bytes}
        end

      mime ->
        {:image, "data:#{mime};base64,#{Base.encode64(bytes)}"}
    end
  end

  defp image_type(<<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>), do: "image/png"
  defp image_type(<<255, 216, 255, _::binary>>), do: "image/jpeg"
  defp image_type(<<"GIF87a", _::binary>>), do: "image/gif"
  defp image_type(<<"GIF89a", _::binary>>), do: "image/gif"
  defp image_type(<<"RIFF", _::32, "WEBP", _::binary>>), do: "image/webp"
  defp image_type(_), do: nil
end
