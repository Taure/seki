-module(seki_retry).

-moduledoc """
Composable retry with configurable backoff, jitter, and deadline awareness.

Supports constant, exponential, and linear backoff with four jitter strategies
(none, full, equal, decorrelated). Integrates with `seki_deadline` to stop
retrying when a deadline is reached.

## Example

    seki_retry:run(fun() -> http:get(Url) end, #{
        max_attempts => 5,
        backoff => exponential,
        jitter => full
    }).
""".

-export([
    run/2,
    run/3
]).

-doc "How the delay grows between attempts.".
-type backoff() :: constant | exponential | linear.
-doc "How the delay is randomised.".
-type jitter() :: none | full | equal | decorrelated.

-doc "Options for `run/2,3`. Delays are in milliseconds.".
-type retry_opts() :: #{
    max_attempts => pos_integer(),
    backoff => backoff(),
    base_delay => pos_integer(),
    max_delay => pos_integer(),
    jitter => jitter(),
    retry_on => fun((term()) -> boolean()),
    on_retry => fun((pos_integer(), term(), pos_integer()) -> ok)
}.

-export_type([backoff/0, jitter/0, retry_opts/0]).

-doc """
Run a function with retry. Retries on `{error, _}` by default.

A result that is not retried is returned as `{ok, Result}`; when the attempts
run out, the last result is returned as `{error, Result}`.

```erlang
1> seki_retry:run(fun() -> 42 end, #{}).
{ok,42}
2> seki_retry:run(fun() -> {error, down} end, #{max_attempts => 2, base_delay => 1}).
{error,{error,down}}
```
""".
-spec run(fun(() -> term()), retry_opts()) -> {ok, term()} | {error, term()}.
run(Fun, Opts) ->
    run(undefined, Fun, Opts).

-doc "Run a function with retry and a name for telemetry events.".
-spec run(atom() | undefined, fun(() -> term()), retry_opts()) -> {ok, term()} | {error, term()}.
run(Name, Fun, Opts) ->
    MaxAttempts = maps:get(max_attempts, Opts, 3),
    RetryOn = maps:get(retry_on, Opts, fun default_retry_on/1),
    attempt(Name, Fun, Opts, RetryOn, 1, MaxAttempts, undefined).

%%----------------------------------------------------------------------
%% Internal
%%----------------------------------------------------------------------

attempt(Name, _Fun, _Opts, _RetryOn, Attempt, MaxAttempts, LastError) when Attempt > MaxAttempts ->
    logger:warning(
        "Retry ~p exhausted after ~p attempts: ~p",
        [Name, MaxAttempts, LastError],
        #{domain => [seki]}
    ),
    emit_exhausted(Name, MaxAttempts, LastError),
    {error, LastError};
attempt(Name, Fun, Opts, RetryOn, Attempt, MaxAttempts, LastError) ->
    %% Check deadline before attempting
    case seki_deadline:check() of
        {error, deadline_exceeded} ->
            logger:warning(
                "Retry ~p stopped: deadline exceeded after ~p attempts",
                [Name, Attempt - 1],
                #{domain => [seki]}
            ),
            emit_exhausted(Name, Attempt - 1, LastError),
            {error, deadline_exceeded};
        ok ->
            do_attempt(Name, Fun, Opts, RetryOn, Attempt, MaxAttempts)
    end.

do_attempt(Name, Fun, Opts, RetryOn, Attempt, MaxAttempts) ->
    emit_attempt(Name, Attempt),
    try Fun() of
        Result ->
            case RetryOn(Result) of
                true when Attempt < MaxAttempts ->
                    attempt_again(Name, Fun, Opts, RetryOn, Attempt, MaxAttempts, Result);
                true ->
                    emit_exhausted(Name, Attempt, Result),
                    {error, Result};
                false ->
                    emit_success(Name, Attempt),
                    {ok, Result}
            end
    catch
        Class:Reason:Stacktrace ->
            logger:warning(
                "Retry ~p attempt ~p exception: ~p:~p",
                [Name, Attempt, Class, Reason],
                #{domain => [seki]}
            ),
            Error = {Class, Reason, Stacktrace},
            case RetryOn({error, Reason}) of
                true when Attempt < MaxAttempts ->
                    attempt_again(Name, Fun, Opts, RetryOn, Attempt, MaxAttempts, Error);
                _ ->
                    emit_exhausted(Name, Attempt, Error),
                    {error, Error}
            end
    end.

attempt_again(Name, Fun, Opts, RetryOn, Attempt, MaxAttempts, Failure) ->
    Delay = cap_delay_to_deadline(compute_delay(Attempt, Opts)),
    emit_retry(Name, Attempt, Failure, Delay, Opts),
    timer:sleep(Delay),
    attempt(Name, Fun, Opts, RetryOn, Attempt + 1, MaxAttempts, Failure).

default_retry_on({error, _}) -> true;
default_retry_on(_) -> false.

compute_delay(Attempt, Opts) ->
    Backoff = maps:get(backoff, Opts, exponential),
    BaseDelay = maps:get(base_delay, Opts, 100),
    MaxDelay = maps:get(max_delay, Opts, 30000),
    Jitter = maps:get(jitter, Opts, full),
    RawDelay = raw_delay(Backoff, BaseDelay, Attempt),
    Capped = seki_number:smaller(RawDelay, MaxDelay),
    apply_jitter(Jitter, Capped, BaseDelay).

raw_delay(constant, BaseDelay, _Attempt) ->
    BaseDelay;
raw_delay(exponential, BaseDelay, Attempt) ->
    BaseDelay * (1 bsl (Attempt - 1));
raw_delay(linear, BaseDelay, Attempt) ->
    BaseDelay * Attempt.

cap_delay_to_deadline(Delay) ->
    case seki_deadline:time_remaining() of
        infinity -> Delay;
        Remaining -> seki_number:smaller(Delay, seki_number:larger(0, Remaining))
    end.

apply_jitter(none, Delay, _Base) ->
    Delay;
apply_jitter(full, Delay, _Base) ->
    rand:uniform(seki_number:larger(1, Delay));
apply_jitter(equal, Delay, _Base) ->
    Half = seki_number:larger(1, Delay div 2),
    Half + rand:uniform(Half);
apply_jitter(decorrelated, Delay, Base) ->
    seki_number:smaller(
        Delay, seki_number:larger(Base, rand:uniform(seki_number:larger(1, Delay * 3)))
    ).

%%----------------------------------------------------------------------
%% Telemetry
%%----------------------------------------------------------------------

emit_attempt(Name, Attempt) ->
    telemetry:execute(
        [seki, retry, attempt],
        #{attempt => Attempt},
        #{name => Name}
    ).

emit_retry(Name, Attempt, Error, Delay, Opts) ->
    OnRetry = maps:get(on_retry, Opts, undefined),
    case OnRetry of
        undefined -> ok;
        Fun when is_function(Fun, 3) -> Fun(Attempt, Error, Delay)
    end,
    telemetry:execute(
        [seki, retry, retry],
        #{attempt => Attempt, delay => Delay},
        #{name => Name, error => Error}
    ).

emit_success(Name, Attempt) ->
    telemetry:execute(
        [seki, retry, success],
        #{attempt => Attempt},
        #{name => Name}
    ).

emit_exhausted(Name, Attempts, LastError) ->
    telemetry:execute(
        [seki, retry, exhausted],
        #{attempts => Attempts},
        #{name => Name, error => LastError}
    ).
