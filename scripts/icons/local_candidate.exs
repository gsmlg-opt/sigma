defmodule DuskmoonIconsCandidate do
  @moduledoc false

  # This opt-in path is for the unpublished icon pilot. Published dependencies
  # stay pinned in the owning apps; production releases cannot use this switch.
  def deps do
    case System.get_env("DUSKMOON_WEB_PATH") do
      nil ->
        []

      root ->
        if Mix.env() not in [:dev, :test] do
          Mix.raise("DUSKMOON_WEB_PATH is only supported in dev/test")
        end

        package = Path.expand(Path.join(root, "phoenix/apps/duskmoon_phoenix"))
        renderer = Path.join(package, "lib/duskmoon_phoenix/component/icon/original.ex")
        generated = Path.join(package, "lib/duskmoon_phoenix/generated/icons.ex")

        unless File.regular?(renderer) and File.regular?(generated) do
          Mix.raise("DUSKMOON_WEB_PATH must contain the original icon candidate")
        end

        [{:duskmoon_phoenix, path: package, override: true}]
    end
  end
end
