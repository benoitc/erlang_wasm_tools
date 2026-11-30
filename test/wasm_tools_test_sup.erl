-module(wasm_tools_test_sup).
-moduledoc "A supervisor for the suites: it starts the child specs it is given.".
-behaviour(supervisor).
-export([init/1]).

init(Children) ->
    {ok, {#{strategy => one_for_one, intensity => 1, period => 5}, Children}}.
