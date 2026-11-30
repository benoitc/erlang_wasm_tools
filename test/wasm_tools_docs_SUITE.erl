-module(wasm_tools_docs_SUITE).
-moduledoc """
Every Erlang block of the documentation, checked, so a page cannot drift away
from the code without the build saying so.

The README and every page of `docs/` (but the design, which proposes code
that did not exist yet) are read. Each fenced `erlang` block is parsed, and
every call into a `wasm_tools` module is checked against what that module
exports: a rename breaks the page's check, not the reader's paste.

A block marked with an HTML comment on the line before its fence is also run:

    <!-- check: run -->     run this block, after the page's previous run blocks
    <!-- check: fresh -->   run it with no bindings from earlier blocks
    <!-- check: skip -->    do not even parse it (a module, a shell session)

Run blocks share their bindings in page order, as a shell does, from the root
of the repository, so `test/fixtures/component/...` paths work. A block passes
when it evaluates without an exception; when its last line is
`%% => Pattern`, the value must match the pattern too.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([pages_parse/1, run_blocks/1]).

all() -> [pages_parse, run_blocks].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm_tools),
    Config.

end_per_suite(_Config) ->
    ok.

%%% ---------------------------------------------------------------- cases ---

pages_parse(_) ->
    Problems = [{Page, Line, Why}
                || Page <- pages(),
                   {Line, Marks, Code} <- blocks(Page),
                   not lists:member(skip, Marks),
                   Why <- check_block(Code)],
    case Problems of
        [] -> ok;
        _ -> ct:fail({doc_blocks, Problems})
    end.

run_blocks(_) ->
    Root = root(),
    {ok, Cwd} = file:get_cwd(),
    ok = file:set_cwd(Root),
    try
        Runs = [{Page, run_page(Page)} || Page <- pages()],
        ct:log("ran ~p blocks in ~p pages",
               [lists:sum([N || {_, N} <- Runs]), length([P || {P, N} <- Runs, N > 0])])
    after
        file:set_cwd(Cwd)
    end.

%%% ---------------------------------------------------------------- pages ---

root() ->
    Source = proplists:get_value(source, ?MODULE:module_info(compile)),
    filename:dirname(filename:dirname(Source)).

pages() ->
    Root = root(),
    Docs = filelib:wildcard(filename:join([Root, "docs", "*.md"])),
    [filename:join(Root, "README.md") | [D || D <- Docs, filename:basename(D) =/= "design.md"]].

%% `{Line, Marks, Code}' for every ```erlang block of a page.
blocks(Page) ->
    {ok, Bin} = file:read_file(Page),
    Lines = string:split(unicode:characters_to_list(Bin), "\n", all),
    blocks(lists:zip(lists:seq(1, length(Lines)), Lines), [], []).

blocks([], _Marks, Acc) ->
    lists:reverse(Acc);
blocks([{N, Line} | Rest], Marks, Acc) ->
    case string:trim(Line) of
        "<!-- check: " ++ Mark ->
            blocks(Rest, [mark(Mark) | Marks], Acc);
        "```erlang" ->
            {Code, After} = fence(Rest, []),
            blocks(After, [], [{N, Marks, Code} | Acc]);
        "" ->
            blocks(Rest, Marks, Acc);
        _ ->
            blocks(Rest, [], Acc)
    end.

mark("run -->") -> run;
mark("fresh -->") -> fresh;
mark("skip -->") -> skip;
mark(Other) -> {unknown, Other}.

fence([{_, Line} | Rest], Acc) ->
    case string:trim(Line) of
        "```" -> {lists:flatten(lists:join("\n", lists:reverse(Acc))), Rest};
        _ -> fence(Rest, [Line | Acc])
    end;
fence([], Acc) ->
    {lists:flatten(lists:join("\n", lists:reverse(Acc))), []}.

%%% ---------------------------------------------------------------- parse ---

%% Every problem of one block: it does not parse, or it calls a wasm_tools
%% function that does not exist.
check_block(Code) ->
    case parse(Code) of
        {ok, Forms} -> [{undefined_function, MFA} || MFA <- calls(Forms), not exists(MFA)];
        {error, Why} -> [{parse, Why}]
    end.

%% A block is expressions, or forms (a module the reader writes).
parse(Code) ->
    case exprs(Code) of
        {ok, Exprs} -> {ok, Exprs};
        {error, _} = E ->
            case forms(Code) of
                {ok, Forms} -> {ok, Forms};
                {error, _} -> E
            end
    end.

exprs(Code) ->
    case erl_scan:string(Code ++ "\n", 1, [text]) of
        {ok, Tokens, _} ->
            case erl_parse:parse_exprs(strip_dot(Tokens) ++ [{dot, 1}]) of
                {ok, Exprs} -> {ok, Exprs};
                {error, {L, M, D}} -> {error, {L, M:format_error(D)}}
            end;
        {error, {L, M, D}, _} -> {error, {L, M:format_error(D)}}
    end.

strip_dot(Tokens) ->
    case lists:reverse(Tokens) of
        [{dot, _} | Rest] -> lists:reverse(Rest);
        _ -> Tokens
    end.

forms(Code) ->
    {ok, Tokens, _} = erl_scan:string(Code ++ "\n"),
    split_forms(Tokens, [], []).

split_forms([], [], Acc) ->
    {ok, lists:reverse(Acc)};
split_forms([], _Partial, _Acc) ->
    {error, unterminated_form};
split_forms([{dot, _} = Dot | Rest], Partial, Acc) ->
    case erl_parse:parse_form(lists:reverse([Dot | Partial])) of
        {ok, Form} -> split_forms(Rest, [], [Form | Acc]);
        {error, _} = E -> E
    end;
split_forms([T | Rest], Partial, Acc) ->
    split_forms(Rest, [T | Partial], Acc).

calls(Forms) ->
    lists:usort(lists:flatmap(fun calls_in/1, Forms)).

calls_in({call, _, {remote, _, {atom, _, M}, {atom, _, F}}, Args} = Call) ->
    [{M, F, length(Args)} || is_ours(M)] ++ sub(Call);
calls_in({'fun', _, {function, {atom, _, M}, {atom, _, F}, {integer, _, A}}}) ->
    [{M, F, A} || is_ours(M)];
calls_in(T) ->
    sub(T).

sub(T) when is_tuple(T) -> lists:flatmap(fun calls_in/1, tuple_to_list(T));
sub(L) when is_list(L) -> lists:flatmap(fun calls_in/1, L);
sub(_) -> [].

is_ours(M) ->
    lists:prefix("wasm_tools", atom_to_list(M)).

exists({M, F, A}) ->
    _ = code:ensure_loaded(M),
    erlang:function_exported(M, F, A).

%%% ------------------------------------------------------------------ run ---

run_page(Page) ->
    Runs = [{L, M, C} || {L, M, C} <- blocks(Page), lists:member(run, M)],
    Self = self(),
    %% Each page in a process of its own, as a fresh shell, trapping exits so
    %% a process a block links to cannot take the suite down.
    {Pid, Ref} = spawn_monitor(
                   fun() ->
                           process_flag(trap_exit, true),
                           Self ! {self(), run_blocks(Page, Runs, erl_eval:new_bindings())}
                   end),
    receive
        {Pid, ok} ->
            erlang:demonitor(Ref, [flush]),
            length(Runs);
        {Pid, {failed, Line, Why}} ->
            erlang:demonitor(Ref, [flush]),
            ct:fail({doc_block_failed, Page, Line, Why});
        {'DOWN', Ref, process, Pid, Why} ->
            ct:fail({doc_page_crashed, Page, Why})
    after 120000 ->
        exit(Pid, kill),
        ct:fail({doc_page_timeout, Page})
    end.

run_blocks(_Page, [], _Bindings) ->
    ok;
run_blocks(Page, [{Line, Marks, Code} | Rest], Bindings0) ->
    Bindings = case lists:member(fresh, Marks) of
                   true -> erl_eval:new_bindings();
                   false -> Bindings0
               end,
    case eval(Code, Bindings) of
        {ok, Value, Bindings1} ->
            case expected(Code) of
                none ->
                    run_blocks(Page, Rest, Bindings1);
                Pattern ->
                    case matches(Pattern, Value, Bindings1) of
                        true -> run_blocks(Page, Rest, Bindings1);
                        false -> {failed, Line, {no_match, Pattern, Value}}
                    end
            end;
        {error, Why} ->
            {failed, Line, Why}
    end.

eval(Code, Bindings) ->
    try
        {ok, Exprs} = exprs(Code),
        {value, Value, B} = erl_eval:exprs(Exprs, Bindings),
        {ok, Value, B}
    catch
        Class:Reason:Stack -> {error, {Class, Reason, lists:sublist(Stack, 3)}}
    end.

%% `%% => Pattern' on the last non-empty line.
expected(Code) ->
    Lines = [string:trim(L) || L <- string:split(Code, "\n", all), string:trim(L) =/= ""],
    case lists:reverse(Lines) of
        ["%% =>" ++ P | _] -> string:trim(P);
        _ -> none
    end.

matches(Pattern, Value, Bindings) ->
    {ok, [Expr]} = exprs("case V__ of " ++ Pattern ++ " -> true; _ -> false end"),
    {value, R, _} = erl_eval:expr(Expr, erl_eval:add_binding('V__', Value, Bindings)),
    R.
