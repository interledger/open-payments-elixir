defmodule OpenPayments.LiveCoverageTest do
  # Offline check that the opt-in live suite covers every HTTP operation of the
  # bundled specification and every scenario in the live manifest.
  use ExUnit.Case, async: true

  alias OpenPayments.Specification
  alias OpenPayments.Test.Live

  @live_dir Path.expand("../integration/live", __DIR__)

  test "every specification operation has a live test" do
    covered = @live_dir |> live_tags(:operations) |> List.flatten() |> MapSet.new()
    expected = MapSet.new(Specification.operations(), & &1.id)

    assert MapSet.difference(expected, covered) == MapSet.new(),
           "operations without a live test"

    assert MapSet.difference(covered, expected) == MapSet.new(),
           "live tests name unknown operations"
  end

  test "every live operation test carries a unique scenario ID" do
    ids = live_tags(Path.join(@live_dir, "operations_test.exs"), :scenario)
    assert ids != [] and ids == Enum.uniq(ids)
    assert MapSet.disjoint?(MapSet.new(ids), MapSet.new(Map.keys(Live.scenarios())))
  end

  test "the scenario test generates one tagged test per manifest scenario" do
    source = File.read!(Path.join(@live_dir, "scenarios_test.exs"))
    assert source =~ "for {id, recipe} <- Live.scenarios()"
    assert source =~ "@tag scenario: id"
  end

  defp live_tags(path, name) do
    path
    |> files()
    |> Enum.flat_map(fn file ->
      {_ast, tags} =
        file
        |> File.read!()
        |> Code.string_to_quoted!()
        |> Macro.prewalk([], fn
          {:@, _, [{:tag, _, [[{^name, value}]]}]} = node, acc -> {node, [literal(value) | acc]}
          node, acc -> {node, acc}
        end)

      Enum.reverse(tags)
    end)
  end

  defp files(path) do
    if File.dir?(path), do: Path.wildcard(Path.join(path, "*_test.exs")), else: [path]
  end

  defp literal({:sigil_w, _, [{:<<>>, _, [words]}, []]}), do: String.split(words)
  defp literal(value) when is_binary(value), do: value
  defp literal(value) when is_list(value), do: value
end
