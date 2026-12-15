Code.require_file("scripts/icons/local_candidate.exs", __DIR__)

defmodule Sigma.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "0.8.2",
      # On Elixir 1.18 Phoenix purges consolidated protocols during dev reloads,
      # including Inspect while session workers may still be using it.
      consolidate_protocols: Mix.env() != :dev or System.get_env("SIGMA_RELEASE") == "true",
      start_permanent: Mix.env() == :prod,
      deps: deps() ++ DuskmoonIconsCandidate.deps(),
      aliases: aliases(),
      releases: [
        sigma: [
          applications: [sigma_web: :permanent],
          steps: [&prepare_process_helper/1, :assemble, &assemble_code_mode_runner/1]
        ]
      ],
      listeners: [Phoenix.CodeReloader]
    ]
  end

  # Dependencies listed here are available only for this
  # project and cannot be accessed from applications inside
  # the apps folder.
  #
  # Run "mix help deps" for examples and options.
  defp deps, do: []

  defp aliases do
    [
      # LocalCommand pipe EOF requires the platform's packaged native helper.
      setup: [
        "deps.get",
        fn _args -> build_command_helper() end,
        "backplane.mcp.stdio.build",
        &build_code_mode_runner/1,
        "assets.setup",
        "assets.build"
      ],
      "phx.server": [
        fn _args -> build_command_helper() end,
        "backplane.mcp.stdio.build",
        "phx.server"
      ],
      "sigma.run": ["phx.server"],
      "sigma.rel-build": ["assets.build", &build_release/1],
      "sigma.rel-run": ["sigma.rel-build", &run_release/1],
      "assets.setup": [
        # TODO(upstream): duskmoon-dev/phoenix-duskmoon-ui#190
        "npm.install",
        "duskmoon.bundle"
      ],
      # TODO(upstream): duskmoon-dev/phoenix-duskmoon-ui#48
      "assets.build": ["compile", "duskmoon.bundle", "duskmoon_bundler.build --tailwind"],
      "assets.deploy": [
        "compile",
        "duskmoon.bundle",
        "duskmoon_bundler.build --tailwind",
        "phx.digest"
      ]
    ]
  end

  defp build_code_mode_runner([]) do
    output = Path.join(Mix.Project.build_path(), "backplane_code_mode_runner")
    File.rm_rf!(output)
    Mix.Task.reenable("backplane.code_mode.build")
    Mix.Task.run("backplane.code_mode.build", ["--output", output])
  end

  defp prepare_process_helper(release) do
    build_command_helper()
    release
  end

  defp build_command_helper do
    task =
      case :os.type() do
        {:unix, :darwin} -> "backplane.command.build"
        {:unix, :linux} -> "backplane.pty.build"
        platform -> Mix.raise("Unsupported command platform: #{inspect(platform)}")
      end

    Mix.Task.reenable(task)
    Mix.Task.run(task)
  end

  defp assemble_code_mode_runner(release) do
    output = Path.join(release.path, "backplane_code_mode_runner")
    File.rm_rf!(output)
    Mix.Task.reenable("backplane.code_mode.build")
    Mix.Task.run("backplane.code_mode.build", ["--output", output, "--no-compile"])
    release
  end

  defp build_release([]) do
    mix = System.find_executable("mix") || Mix.raise("mix executable not found")
    helper_builder = Path.expand("scripts/build-terminal-helper.sh", __DIR__)
    release_build_path = Path.join(Mix.Project.build_path(), "sigma_rel")

    env = [
      {"MIX_ENV", Atom.to_string(Mix.env())},
      {"MIX_BUILD_PATH", release_build_path},
      {"SIGMA_RELEASE", "true"}
    ]

    case Mix.shell().cmd({helper_builder, ["release"]}, use_stdio: true) do
      0 ->
        Mix.Task.run("backplane.mcp.stdio.build")
        build_command_helper()

        case Mix.shell().cmd({mix, ["release", "sigma", "--overwrite", "--force"]},
               env: env,
               use_stdio: true
             ) do
          0 -> :ok
          status -> Mix.raise("Failed to build Sigma release (status #{status})")
        end

      status ->
        Mix.raise("Failed to build terminal helper (status #{status})")
    end
  end

  defp build_release(_args) do
    Mix.raise("mix sigma.rel-build does not accept arguments")
  end

  defp run_release([]) do
    release_build_path = Path.join(Mix.Project.build_path(), "sigma_rel")

    executable = Path.join([release_build_path, "rel", "sigma", "bin", "sigma"])
    launcher = Path.expand("scripts/sigma-rel-run", __DIR__)

    env = [
      {"RELEASE_DISTRIBUTION", "none"},
      {"SIGMA_REL_RUN_PARENT_PID", to_string(:os.getpid())}
    ]

    case Mix.shell().cmd({launcher, [executable, "start"]}, env: env, use_stdio: true) do
      0 -> :ok
      status -> Mix.raise("Sigma release exited with status #{status}")
    end
  end

  defp run_release(_args) do
    Mix.raise("mix sigma.rel-run does not accept arguments")
  end
end
