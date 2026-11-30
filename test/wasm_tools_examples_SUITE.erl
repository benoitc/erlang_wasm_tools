-module(wasm_tools_examples_SUITE).
-moduledoc """
Every example in `examples/` runs as written.

The Erlang examples are compiled with the test profile and each `run/0` is
called from the root of the repository. The Elixir example is a Mix project:
`mix test` runs in it when `mix` is on the path, and the case is skipped
otherwise.
""".

-include_lib("common_test/include/ct.hrl").

-export([all/0, init_per_testcase/2, end_per_testcase/2]).
-export([calculator/1, data_transform/1, http_client/1, custom_host/1, mcp_server/1,
         elixir/1]).

all() ->
    [calculator, data_transform, http_client, custom_host, mcp_server, elixir].

%% Common Test runs each case in its log directory: the examples name their
%% components from the root of the repository.
init_per_testcase(_TC, Config) ->
    {ok, Cwd} = file:get_cwd(),
    ok = file:set_cwd(root()),
    [{cwd, Cwd} | Config].

end_per_testcase(_TC, Config) ->
    ok = file:set_cwd(?config(cwd, Config)).

calculator(_) -> ok = example_calculator:run().
data_transform(_) -> ok = example_data_transform:run().
http_client(_) -> ok = example_http_client:run().
custom_host(_) -> ok = example_custom_host:run().

mcp_server(_) ->
    ok = example_mcp_server:run(),
    _ = application:stop(barrel_mcp),
    ok.

elixir(_) ->
    case os:find_executable("mix") of
        false ->
            {skip, "mix is not installed"};
        Mix ->
            Dir = filename:join([root(), "examples", "elixir"]),
            Port = open_port({spawn_executable, Mix},
                             [{args, ["test"]}, {cd, Dir}, exit_status, stderr_to_stdout,
                              binary, {env, [{"MIX_ENV", "test"}]}]),
            {Status, Output} = collect(Port, <<>>),
            ct:log("~s", [Output]),
            case Status of
                0 -> ok;
                _ -> ct:fail({mix_test, Status})
            end
    end.

collect(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect(Port, <<Acc/binary, Data/binary>>);
        {Port, {exit_status, Status}} -> {Status, Acc}
    after 900000 ->
        port_close(Port),
        {timeout, Acc}
    end.

root() ->
    Source = proplists:get_value(source, ?MODULE:module_info(compile)),
    filename:dirname(filename:dirname(Source)).
