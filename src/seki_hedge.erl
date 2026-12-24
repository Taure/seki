-module(seki_hedge).

-moduledoc """
Request hedging — race redundant requests and use the first response.

Reduces tail latency by spawning backup requests after a delay.
The first successful response wins; others are killed.
Inspired by Google's "The Tail at Scale" paper.

## Example

    seki_hedge:race(fun() -> http:get(Url) end, #{delay => 100, max_extra => 1}).
""".

-export([
    race/2,
    race/3
]).

-doc "Options for `race/2,3`: `delay` in milliseconds before each backup, and `max_extra` backups at most.".
-type hedge_opts() :: #{
    delay => pos_integer(),
    max_extra => pos_integer()
}.

-export_type([hedge_opts/0]).

-doc "Race multiple invocations, returning the first success. Spawns backups after `delay` ms.".
-spec race(fun(() -> term()), hedge_opts()) -> {ok, term()} | {error, all_failed}.
race(Fun, Opts) ->
    race(undefined, Fun, Opts).

-doc "Race with a name for telemetry events.".
-spec race(atom() | undefined, fun(() -> term()), hedge_opts()) ->
    {ok, term()} | {error, all_failed}.
race(Name, Fun, Opts) ->
    Delay = maps:get(delay, Opts, 100),
    MaxExtra = maps:get(max_extra, Opts, 1),
    Parent = self(),
    Ref = make_ref(),
    %% Start primary request
    Pid1 = spawn_monitor_fun(Fun, Parent, Ref),
    %% Wait for result or timeout
    Result = wait_or_hedge(Fun, Parent, Ref, Delay, MaxExtra, [Pid1], 0),
    emit_telemetry(Name, Result),
    Result.

%%----------------------------------------------------------------------
%% Internal
%%----------------------------------------------------------------------

spawn_monitor_fun(Fun, Parent, Ref) ->
    spawn(fun() ->
        try
            Result = Fun(),
            Parent ! {hedge_result, Ref, self(), {ok, Result}}
        catch
            Class:Reason ->
                Parent ! {hedge_result, Ref, self(), {error, {Class, Reason}}}
        end
    end).

wait_or_hedge(Fun, Parent, Ref, Delay, MaxExtra, Pids, ExtraCount) ->
    receive
        {hedge_result, Ref, FromPid, {ok, Result}} ->
            %% Got a result — kill remaining
            kill_others(Pids, FromPid),
            {ok, Result};
        {hedge_result, Ref, FromPid, {error, Err}} ->
            %% One attempt failed — wait for others if any
            logger:warning(
                "Hedge request failed: ~p, ~p remaining",
                [Err, length(Pids) - 1],
                #{domain => [seki]}
            ),
            RemainingPids = [Pid || Pid <- Pids, Pid =/= FromPid],
            case RemainingPids of
                [] ->
                    logger:error("Hedge: all attempts failed", #{domain => [seki]}),
                    {error, all_failed};
                _ ->
                    wait_for_remaining(Ref, RemainingPids)
            end
    after Delay ->
        case ExtraCount < MaxExtra of
            true ->
                %% Spawn backup
                logger:notice(
                    "Hedge: primary timed out after ~pms, spawning backup ~p/~p",
                    [Delay, ExtraCount + 1, MaxExtra],
                    #{domain => [seki]}
                ),
                NewPid = spawn_monitor_fun(Fun, Parent, Ref),
                wait_or_hedge(
                    Fun, Parent, Ref, Delay, MaxExtra, [NewPid | Pids], ExtraCount + 1
                );
            false ->
                %% No more backups — just wait
                wait_for_remaining(Ref, Pids)
        end
    end.

-spec wait_for_remaining(reference(), [pid()]) -> {ok, term()} | {error, all_failed}.
wait_for_remaining(Ref, Pids) ->
    receive
        {hedge_result, Ref, FromPid, {ok, Result}} ->
            kill_others(Pids, FromPid),
            {ok, Result};
        {hedge_result, Ref, FromPid, {error, _}} ->
            RemainingPids = [Pid || Pid <- Pids, Pid =/= FromPid],
            case RemainingPids of
                [] -> {error, all_failed};
                _ -> wait_for_remaining(Ref, RemainingPids)
            end
    after 30000 ->
        logger:error(
            "Hedge timed out after 30s, killing ~p remaining processes",
            [length(Pids)],
            #{domain => [seki]}
        ),
        _ = [exit(Pid, kill) || Pid <- Pids],
        {error, all_failed}
    end.

-spec kill_others([pid()], pid()) -> ok.
kill_others(Pids, WinnerPid) ->
    _ = [exit(Pid, kill) || Pid <- Pids, Pid =/= WinnerPid],
    ok.

emit_telemetry(Name, Result) ->
    Status =
        case Result of
            {ok, _} -> ok;
            {error, _} -> error
        end,
    telemetry:execute(
        [seki, hedge, complete],
        #{count => 1},
        #{name => Name, status => Status}
    ).
