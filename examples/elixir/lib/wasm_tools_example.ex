defmodule WasmToolsExample do
  @moduledoc """
  wasm_tools from Elixir: load components, call them, use a registry and a host
  interface. Every function here is run by `mix test`.
  """

  @fixtures Path.expand("../../../test/fixtures/component", __DIR__)

  def fixture(name), do: {:file, Path.join(@fixtures, name <> ".component.wasm")}

  @doc "Load the calculator and add two numbers."
  def add(a, b) do
    {:ok, calc} = :wasm_tools.load(fixture("calculator"))

    try do
      :wasm_tools.call(calc, "add", %{"a" => a, "b" => b})
    after
      :wasm_tools.unload(calc)
    end
  end

  @doc "Normalize a person record: a record in, a result out."
  def normalize(person) do
    {:ok, data} = :wasm_tools.load(fixture("data_transform"))

    try do
      :wasm_tools.call(data, "normalize", %{"p" => person})
    after
      :wasm_tools.unload(data)
    end
  end

  @doc "A registry under a supervisor, with the calculator in it."
  def start_registry(name) do
    children = [:wasm_tools.child_spec(%{name: name, max_concurrency: 8})]
    {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)
    {:ok, calc} = :wasm_tools.load(fixture("calculator"))
    {:ok, names} = :wasm_tools.add(name, calc, %{namespace: "calc"})
    :ok = :wasm_tools.unload(calc)
    {:ok, sup, names}
  end

  @doc "A host interface written as an Elixir function."
  def run_with_host(key) do
    kv = fn
      "get", [k], %{context: %{tenant: tenant}} -> {:some, tenant <> "/" <> k}
      "put", [_k, _v], _ctx -> :undefined
    end

    {:ok, app} = :wasm_tools.load(fixture("custom_host"), %{host: %{"example:app/kv" => kv}})

    try do
      :wasm_tools.call(app, "run", %{"key" => key}, %{context: %{tenant: "acme"}})
    after
      :wasm_tools.unload(app)
    end
  end
end
