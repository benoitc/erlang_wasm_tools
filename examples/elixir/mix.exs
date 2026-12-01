defmodule WasmToolsExample.MixProject do
  use Mix.Project

  # wasm_tools from this repository. In your project, depend on the Hex package:
  #   {:wasm_tools, "~> 0.2.0", hex: :erlang_wasm_tools}
  def project do
    [
      app: :wasm_tools_example,
      version: "0.1.0",
      elixir: "~> 1.15",
      deps: [{:wasm_tools, path: "../..", manager: :rebar3}]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end
end
