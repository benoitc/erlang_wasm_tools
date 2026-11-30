defmodule WasmToolsExampleTest do
  use ExUnit.Case
  import Bitwise

  setup_all do
    {:ok, _} = Application.ensure_all_started(:wasm_tools)
    :ok
  end

  test "calls a component" do
    assert {:ok, 42} = WasmToolsExample.add(20, 22)
  end

  test "refuses a value that does not fit" do
    assert {:error, %{class: :argument, ctx: %{path: ["a"]}}} =
             WasmToolsExample.add(1 <<< 40, 1)
  end

  test "passes records and reads results" do
    person = %{"name" => " Ada ", "age" => 36, "email" => :none, "tags" => ["b", "A"]}
    assert {:ok, {:ok, %{"name" => "Ada", "tags" => ["a", "b"]}}} =
             WasmToolsExample.normalize(person)

    assert {:ok, {:error, {"too-old", 200}}} =
             WasmToolsExample.normalize(%{person | "age" => 200})
  end

  test "runs a registry under a supervisor" do
    {:ok, sup, names} = WasmToolsExample.start_registry(:elixir_tools)
    assert names == ["calc_add", "calc_multiply"]
    assert {:ok, 42} = :wasm_tools.call(:elixir_tools, "calc_multiply", %{"a" => 6, "b" => 7})
    Supervisor.stop(sup)
  end

  test "gives a host interface" do
    assert {:ok, "k=acme/k"} = WasmToolsExample.run_with_host("k")
  end

end
