defmodule SonioxOpenaiBridge.ImageVersionTest do
  use ExUnit.Case, async: true

  @script Path.expand("../scripts/image-version.sh", __DIR__)

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "image_version_test_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, mix_file: Path.join(dir, "mix.exs")}
  end

  defp sample_mix(version) do
    """
    defmodule Example.MixProject do
      use Mix.Project

      def project do
        [
          app: :example,
          version: "#{version}",
          elixir: "~> 1.19"
        ]
      end
    end
    """
  end

  defp run_script(args, mix_file) do
    System.cmd("sh", [@script | args],
      env: [{"MIX_FILE", mix_file}],
      stderr_to_stdout: true
    )
  end

  test "prints the mix.exs version when given no arguments", %{mix_file: mix_file} do
    File.write!(mix_file, sample_mix("1.2.3"))

    assert {"1.2.3\n", 0} = run_script([], mix_file)
  end

  test "accepts a matching vX.Y.Z tag and prints the version", %{mix_file: mix_file} do
    File.write!(mix_file, sample_mix("2.4.6"))

    assert {"2.4.6\n", 0} = run_script(["v2.4.6"], mix_file)
  end

  test "fails with a clear error when the tag differs from mix.exs", %{mix_file: mix_file} do
    File.write!(mix_file, sample_mix("2.4.6"))

    assert {output, status} = run_script(["v2.4.7"], mix_file)
    assert status != 0
    assert output =~ "v2.4.7"
    assert output =~ "2.4.6"
  end

  test "rejects malformed tags", %{mix_file: mix_file} do
    File.write!(mix_file, sample_mix("0.1.0"))

    for tag <- ["0.1.0", "v0.1", "v0.1.0-rc1", "v0.1.0.0", "latest"] do
      assert {output, status} = run_script([tag], mix_file)
      assert status != 0, "expected #{inspect(tag)} to be rejected"
      assert output =~ "malformed"
    end
  end

  test "fails when mix.exs has no version", %{mix_file: mix_file} do
    File.write!(mix_file, "defmodule Example.MixProject do\n  use Mix.Project\nend\n")

    assert {output, status} = run_script([], mix_file)
    assert status != 0
    assert output =~ "no version"
  end

  test "fails when the mix file does not exist", %{dir: dir} do
    missing = Path.join(dir, "nope.exs")

    assert {output, status} = run_script([], missing)
    assert status != 0
    assert output =~ "cannot read"
  end

  test "reads the repository mix.exs by default" do
    repo_root = Path.expand("..", __DIR__)
    mix_file = File.read!(Path.join(repo_root, "mix.exs"))
    [_, expected] = Regex.run(~r/version:\s*"([^"]+)"/, mix_file)

    assert {output, 0} =
             System.cmd("sh", [@script],
               cd: repo_root,
               env: [{"MIX_FILE", nil}],
               stderr_to_stdout: true
             )

    assert String.trim(output) == expected
  end
end
