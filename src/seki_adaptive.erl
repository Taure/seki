-module(seki_adaptive).

-moduledoc """
Adaptive concurrency limiter inspired by Netflix's concurrency-limits library.

Dynamically adjusts the maximum concurrency based on observed latency.

Two algorithms:

- **AIMD** — Additive Increase, Multiplicative Decrease. Simple, stable. Good default.
- **Gradient** — Tracks long/short-term latency via exponential moving averages.
  Increases limit when latency improves, decreases when it worsens.

## Example

    seki_adaptive:start_link(my_service, #{algorithm => aimd, initial_limit => 20}).
    {ok, Result} = seki_adaptive:call(my_service, fun() -> do_work() end).
""".

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([
    start_link/2,
    check_options/1,
    acquire/1,
    release/2,
    call/2,
    call/3,
    status/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-doc "How the limit adapts: `aimd` or `gradient`.".
-type algorithm() :: aimd | gradient.
-doc "How a request acquired with `acquire/1` ended, given to `release/2`.".
-type outcome() :: ok | error | timeout | drop.
-doc "An exception raised by the function given to `call/2,3`.".
-type raised() :: {error | exit | throw, Reason :: term(), erlang:stacktrace()}.

-doc "Options for `start_link/2`.".
-type opts() :: #{
    algorithm => algorithm(),
    min_limit => pos_integer(),
    max_limit => pos_integer(),
    initial_limit => pos_integer(),
    %% AIMD options
    backoff_ratio => float(),
    %% Gradient options
    smoothing => float(),
    tolerance => float(),
    long_window => pos_integer()
}.

-export_type([algorithm/0, outcome/0, raised/0, opts/0]).

-record(state, {
    name :: seki:name(),
    algorithm :: algorithm(),
    min_limit :: pos_integer(),
    max_limit :: pos_integer(),
    current_limit :: float(),
    in_flight :: non_neg_integer(),
    %% AIMD
    backoff_ratio :: float(),
    %% Gradient
    long_rtt :: float(),
    short_rtt :: float(),
    smoothing :: float(),
    tolerance :: float(),
    long_smoothing :: float(),
    %% Tracking
    monitors :: #{reference() => {pid(), integer()}}
}).

%%----------------------------------------------------------------------
%% API
%%----------------------------------------------------------------------

-doc false.
start_link(Name, Opts) ->
    case check_options(Opts) of
        ok -> gen_server:start_link(seki_registry:registration(Name), ?MODULE, {Name, Opts}, []);
        {error, Reason} -> {error, Reason}
    end.

-doc false.
-spec check_options(term()) -> ok | {error, seki_options:invalid()}.
check_options(Opts) ->
    seki_options:check(Opts, [
        {algorithm, {one_of, [aimd, gradient]}},
        {min_limit, pos_integer},
        {max_limit, pos_integer},
        {initial_limit, pos_integer},
        {backoff_ratio, positive},
        {smoothing, positive},
        {tolerance, positive},
        {long_smoothing, positive}
    ]).

-doc "Acquire a concurrency slot. Returns `{error, limit_reached}` if at capacity.".
-spec acquire(seki:name()) -> ok | {error, limit_reached}.
acquire(Name) ->
    case gen_server:call(seki_registry:server(Name), {acquire, self()}) of
        ok -> ok;
        {error, limit_reached} -> {error, limit_reached}
    end.

-doc "Release a slot and report the outcome. The outcome adjusts the concurrency limit.".
-spec release(seki:name(), outcome()) -> ok.
release(Name, Outcome) ->
    gen_server:cast(seki_registry:server(Name), {release, self(), Outcome}).

-doc """
Execute a function with automatic acquire/release and outcome reporting.

Returns `{error, {Class, Reason, Stacktrace}}` if the function raises.
""".
-spec call(seki:name(), fun(() -> term())) -> {ok, term()} | {error, limit_reached | raised()}.
call(Name, Fun) ->
    call(Name, Fun, #{}).

-doc "Execute a function with automatic acquire/release, outcome reporting, and options.".
-spec call(seki:name(), fun(() -> term()), map()) ->
    {ok, term()} | {error, limit_reached | raised()}.
call(Name, Fun, _Opts) ->
    case acquire(Name) of
        ok ->
            try
                Result = Fun(),
                release(Name, ok),
                {ok, Result}
            catch
                Class:Reason:Stacktrace ->
                    release(Name, error),
                    {error, {Class, Reason, Stacktrace}}
            end;
        {error, limit_reached} = Error ->
            Error
    end.

-doc "Get current adaptive limiter status (current_limit, in_flight, available).".
-spec status(seki:name()) ->
    #{
        current_limit := pos_integer(),
        in_flight := non_neg_integer(),
        available := non_neg_integer()
    }.
status(Name) ->
    status_reply(gen_server:call(seki_registry:server(Name), status)).

-spec status_reply(term()) ->
    #{
        current_limit := pos_integer(),
        in_flight := non_neg_integer(),
        available := non_neg_integer()
    }.
status_reply(#{current_limit := Limit, in_flight := InFlight, available := Available}) when
    is_integer(Limit), is_integer(InFlight), is_integer(Available)
->
    #{current_limit => Limit, in_flight => InFlight, available => Available}.

%%----------------------------------------------------------------------
%% gen_server callbacks
%%----------------------------------------------------------------------

-doc false.
init({Name, Opts}) ->
    Algorithm = maps:get(algorithm, Opts, aimd),
    InitialLimit = maps:get(initial_limit, Opts, 20),
    Smoothing = maps:get(smoothing, Opts, 0.2),
    State = #state{
        name = Name,
        algorithm = Algorithm,
        min_limit = maps:get(min_limit, Opts, 1),
        max_limit = maps:get(max_limit, Opts, 1000),
        current_limit = InitialLimit * 1.0,
        in_flight = 0,
        backoff_ratio = maps:get(backoff_ratio, Opts, 0.9),
        long_rtt = 0.0,
        short_rtt = 0.0,
        smoothing = Smoothing,
        tolerance = maps:get(tolerance, Opts, 1.5),
        long_smoothing = maps:get(long_smoothing, Opts, Smoothing / 10),
        monitors = #{}
    },
    {ok, State}.

-doc false.
handle_call({acquire, Pid}, _From, State) when is_pid(Pid) ->
    #state{in_flight = InFlight, current_limit = Limit} = State,
    case InFlight < trunc(Limit) of
        true ->
            MonRef = monitor(process, Pid),
            Now = erlang:monotonic_time(millisecond),
            NewMonitors = maps:put(MonRef, {Pid, Now}, State#state.monitors),
            NewState = State#state{
                in_flight = InFlight + 1,
                monitors = NewMonitors
            },
            emit_acquire(State#state.name, InFlight + 1, trunc(Limit)),
            {reply, ok, NewState};
        false ->
            ?LOG_WARNING(
                #{
                    msg => adaptive_limit_reached,
                    name => seki_name:label(State#state.name),
                    limit => trunc(Limit),
                    in_flight => InFlight
                },
                #{domain => [seki]}
            ),
            emit_rejected(State#state.name, trunc(Limit)),
            {reply, {error, limit_reached}, State}
    end;
handle_call(status, _From, State) ->
    #state{current_limit = Limit, in_flight = InFlight} = State,
    IntLimit = trunc(Limit),
    {reply,
        #{
            current_limit => IntLimit,
            in_flight => InFlight,
            available => seki_number:larger(0, IntLimit - InFlight)
        },
        State};
handle_call(Request, _From, State) ->
    ok = seki_unexpected:dropped(?MODULE, call, Request),
    {reply, {error, unknown}, State}.

-doc false.
handle_cast({release, Pid, Outcome}, State) ->
    case find_monitor_by_pid(Pid, State#state.monitors) of
        {ok, MonRef, StartTime} ->
            demonitor(MonRef, [flush]),
            Duration = erlang:monotonic_time(millisecond) - StartTime,
            NewMonitors = maps:remove(MonRef, State#state.monitors),
            NewState0 = State#state{
                in_flight = seki_number:larger(0, State#state.in_flight - 1),
                monitors = NewMonitors
            },
            NewState = adjust_limit(Outcome, Duration, NewState0),
            emit_release(
                NewState#state.name, NewState#state.in_flight, trunc(NewState#state.current_limit)
            ),
            {noreply, NewState};
        error ->
            {noreply, State}
    end;
handle_cast(Message, State) ->
    ok = seki_unexpected:dropped(?MODULE, cast, Message),
    {noreply, State}.

-doc false.
handle_info({'DOWN', MonRef, process, Pid, Reason}, State) ->
    case State#state.monitors of
        #{MonRef := {_Holder, StartTime}} = Monitors ->
            ?LOG_WARNING(
                #{
                    msg => adaptive_holder_died,
                    name => seki_name:label(State#state.name),
                    pid => Pid,
                    reason => Reason
                },
                #{domain => [seki]}
            ),
            Duration = erlang:monotonic_time(millisecond) - StartTime,
            NewState0 = State#state{
                in_flight = seki_number:larger(0, State#state.in_flight - 1),
                monitors = maps:remove(MonRef, Monitors)
            },
            NewState = adjust_limit(error, Duration, NewState0),
            {noreply, NewState};
        #{} ->
            {noreply, State}
    end;
handle_info(Message, State) ->
    ok = seki_unexpected:dropped(?MODULE, info, Message),
    {noreply, State}.

-doc false.
terminate(_Reason, _State) ->
    ok.

%%----------------------------------------------------------------------
%% Limit adjustment algorithms
%%----------------------------------------------------------------------

adjust_limit(Outcome, Duration, #state{algorithm = aimd} = State) ->
    adjust_aimd(Outcome, Duration, State);
adjust_limit(Outcome, Duration, #state{algorithm = gradient} = State) ->
    adjust_gradient(Outcome, Duration, State).

%% AIMD: Additive Increase, Multiplicative Decrease
adjust_aimd(ok, _Duration, State) ->
    #state{current_limit = Limit, max_limit = MaxLimit, min_limit = MinLimit} = State,
    %% Additive increase: add 1/current_limit (so it takes ~limit successes to increase by 1)
    NewLimit = seki_number:smaller(MaxLimit * 1.0, Limit + 1.0 / seki_number:larger(1.0, Limit)),
    emit_limit_change(State#state.name, trunc(Limit), trunc(NewLimit)),
    State#state{current_limit = seki_number:larger(MinLimit * 1.0, NewLimit)};
adjust_aimd(_, _Duration, State) ->
    #state{current_limit = Limit, backoff_ratio = Ratio, min_limit = MinLimit} = State,
    %% Multiplicative decrease
    NewLimit = seki_number:larger(MinLimit * 1.0, Limit * Ratio),
    OldInt = trunc(Limit),
    NewInt = trunc(NewLimit),
    case OldInt =/= NewInt of
        true ->
            ?LOG_NOTICE(
                #{
                    msg => adaptive_limit_decreased,
                    name => seki_name:label(State#state.name),
                    from => OldInt,
                    to => NewInt
                },
                #{domain => [seki]}
            );
        false ->
            ok
    end,
    emit_limit_change(State#state.name, OldInt, NewInt),
    State#state{current_limit = NewLimit}.

%% Gradient: Track latency trend
adjust_gradient(drop, _Duration, State) ->
    #state{current_limit = Limit, min_limit = MinLimit} = State,
    NewLimit = seki_number:larger(MinLimit * 1.0, Limit * 0.9),
    OldInt = trunc(Limit),
    NewInt = trunc(NewLimit),
    case OldInt =/= NewInt of
        true ->
            ?LOG_NOTICE(
                #{
                    msg => adaptive_limit_decreased,
                    name => seki_name:label(State#state.name),
                    from => OldInt,
                    to => NewInt,
                    cause => drop
                },
                #{domain => [seki]}
            );
        false ->
            ok
    end,
    emit_limit_change(State#state.name, OldInt, NewInt),
    State#state{current_limit = NewLimit};
adjust_gradient(error, _Duration, State) ->
    %% Errors don't change limit in gradient mode (only latency matters)
    State;
adjust_gradient(ok, Duration, State) ->
    #state{
        current_limit = Limit,
        long_rtt = LongRTT,
        short_rtt = ShortRTT,
        smoothing = Alpha,
        long_smoothing = LongAlpha,
        tolerance = Tolerance,
        min_limit = MinLimit,
        max_limit = MaxLimit
    } = State,
    DurationF = Duration * 1.0,
    %% Update exponential moving averages
    NewShortRTT = ema(ShortRTT, DurationF, Alpha),
    NewLongRTT = ema(LongRTT, DurationF, LongAlpha),
    %% Calculate gradient: ratio of long-term to short-term latency
    Gradient =
        case NewShortRTT > 0.001 of
            true -> seki_number:larger(0.5, seki_number:smaller(2.0, NewLongRTT / NewShortRTT));
            false -> 1.0
        end,
    %% Adjust limit based on gradient
    NewLimit =
        case Gradient >= Tolerance of
            true ->
                %% Latency increasing — reduce limit
                seki_number:larger(MinLimit * 1.0, Limit * Gradient * 0.9);
            false ->
                %% Latency stable or improving — increase limit
                seki_number:smaller(MaxLimit * 1.0, Limit + 1.0 / seki_number:larger(1.0, Limit))
        end,
    emit_limit_change(State#state.name, trunc(Limit), trunc(NewLimit)),
    State#state{
        current_limit = NewLimit,
        long_rtt = NewLongRTT,
        short_rtt = NewShortRTT
    };
%% A timeout, and an outcome that is none of the four, lowers the limit.
adjust_gradient(_TimeoutOrUnknown, Duration, State) ->
    adjust_gradient(drop, Duration, State).

%%----------------------------------------------------------------------
%% Internal
%%----------------------------------------------------------------------

find_monitor_by_pid(Pid, Monitors) ->
    Result = maps:fold(
        fun
            (MonRef, {P, StartTime}, error) when P =:= Pid ->
                {ok, MonRef, StartTime};
            (_, _, Acc) ->
                Acc
        end,
        error,
        Monitors
    ),
    Result.

ema(Current, New, _Alpha) when Current < 0.001 ->
    New;
ema(Current, New, Alpha) ->
    Current * (1 - Alpha) + New * Alpha.

%%----------------------------------------------------------------------
%% Telemetry
%%----------------------------------------------------------------------

emit_acquire(Name, InFlight, Limit) ->
    telemetry:execute(
        [seki, adaptive, acquire],
        #{in_flight => InFlight, limit => Limit},
        #{name => Name}
    ).

emit_release(Name, InFlight, Limit) ->
    telemetry:execute(
        [seki, adaptive, release],
        #{in_flight => InFlight, limit => Limit},
        #{name => Name}
    ).

emit_rejected(Name, Limit) ->
    telemetry:execute(
        [seki, adaptive, rejected],
        #{limit => Limit},
        #{name => Name}
    ).

emit_limit_change(Name, OldLimit, NewLimit) ->
    telemetry:execute(
        [seki, adaptive, limit_change],
        #{old_limit => OldLimit, new_limit => NewLimit},
        #{name => Name}
    ).
