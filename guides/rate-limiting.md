# Rate Limiting

Seki provides four rate limiting algorithms, each with different trade-offs for burst
handling, memory usage, and accuracy.

## Algorithms

| Algorithm | Best For | Burst Handling | Memory |
|-----------|----------|----------------|--------|
| `sliding_window` | General purpose | Prevents boundary bursts | 2 counters/key |
| `token_bucket` | APIs with burst allowance | Controlled bursts up to burst size | 2 values/key |
| `gcra` | High-performance, minimal state | Configurable tolerance | 1 timestamp/key |
| `leaky_bucket` | Traffic shaping, smooth output | No bursts allowed | 2 values/key |

## Sliding Window

The default algorithm. Uses Cloudflare-style two-window interpolation to prevent
burst at window boundaries.

```erlang
ok = seki:new_limiter(api_limit, #{
    algorithm => sliding_window,
    limit => 100,
    window => timer:minutes(1)
}).
```

With a fixed window counter, a client could send 100 requests at 0:59 and another 100
at 1:01 — 200 requests in 2 seconds. Sliding window interpolates between the current
and previous window to prevent this.

## Token Bucket

Allows controlled bursts up to a configurable burst size. Tokens refill at a steady rate.

```erlang
ok = seki:new_limiter(api_limit, #{
    algorithm => token_bucket,
    limit => 100,         %% refill rate: 100 per window
    window => timer:minutes(1),
    burst => 20           %% allow up to 20 requests in a burst
}).
```

A freshly created bucket starts with `burst` tokens. Use this when you want to allow
short bursts (e.g., page loads that trigger several API calls) while enforcing a
steady-state rate.

## GCRA (Generic Cell Rate Algorithm)

Minimal state — stores only a single timestamp per key. Used by telecom networks
and CDNs for its simplicity and precision.

```erlang
ok = seki:new_limiter(cdn_limit, #{
    algorithm => gcra,
    limit => 1000,
    window => timer:seconds(1)
}).
```

## Leaky Bucket

Smooths traffic into a steady output rate. Requests that arrive too fast are rejected.
No bursts are allowed.

```erlang
ok = seki:new_limiter(outbound_limit, #{
    algorithm => leaky_bucket,
    limit => 50,
    window => timer:seconds(1)
}).
```

Use this for shaping outbound traffic to an external API with strict rate limits.

## Multi-Cost Requests

Some operations consume more capacity than others. Use the cost parameter to
weight requests accordingly:

```erlang
%% A search query costs 5 tokens
case seki:check(api_limit, UserId, 5) of
    {allow, #{remaining := Remaining}} -> do_search();
    {deny, #{retry_after := Ms}} -> rate_limited(Ms)
end.

%% A simple read costs 1 token (default)
case seki:check(api_limit, UserId) of
    {allow, _} -> do_read();
    {deny, _} -> rate_limited()
end.
```

## Inspecting Without Consuming

Use `inspect/2,3` to check the current state without consuming tokens. Useful for
displaying rate limit information or making routing decisions:

```erlang
case seki:inspect(api_limit, UserId) of
    {allow, #{remaining := R}} when R < 10 ->
        logger:info("User ~p approaching rate limit: ~p remaining", [UserId, R]);
    {deny, _} ->
        logger:warning("User ~p is rate limited", [UserId]);
    _ ->
        ok
end.
```

## Per-Key Rate Limiting

The second argument to `check/2` is the key. Use it to rate limit by user, IP,
API key, or any other dimension:

```erlang
%% Per user
seki:check(api_limit, UserId).

%% Per IP
seki:check(api_limit, ClientIP).

%% Per API key + endpoint
seki:check(api_limit, {ApiKey, "/search"}).
```

## Resetting and Cleanup

```erlang
%% Reset a specific key (e.g., after a user upgrades their plan)
seki:reset(api_limit, UserId).

%% Delete a limiter entirely
seki:delete_limiter(api_limit).
```

## Testing Without Sleeping

A test that waits for tokens to refill does not have to sleep. The `clock`
option names the module the limiter reads the time from, `erlang` unless
given. Any module with `monotonic_time/1` works; `proctor_clock` from
[proctor](https://hex.pm/packages/proctor) is one the test moves forward:

```erlang
refill_test() ->
    ok = proctor_clock:start(),
    ok = seki:new_limiter(refill, #{
        algorithm => token_bucket, limit => 10, window => 100, clock => proctor_clock
    }),
    [{allow, _} = seki:check(refill, key) || _ <- lists:seq(1, 10)],
    {deny, _} = seki:check(refill, key),
    ok = proctor_clock:advance(100),
    {allow, _} = seki:check(refill, key).
```

The periodic cleanup of old keys runs on real time whatever the clock.

## Distributed Rate Limiting

For multi-node deployments, use the `pg`-based backend for eventually consistent
distributed rate limiting:

```erlang
ok = seki:new_limiter(api_limit, #{
    algorithm => sliding_window,
    limit => 1000,
    window => timer:minutes(1),
    backend => seki_backend_pg,
    backend_opts => #{
        scope => seki_pg,
        group => api_limiters,
        gossip_interval => 1000  %% broadcast every second
    }
}).
```

Each node maintains local state and periodically gossips with peers via Erlang's
`pg` module. Merges are algorithm-aware:

- Sliding window: takes the maximum count (conservative)
- Token bucket: takes the lower token count (conservative)
- GCRA: takes the higher TAT timestamp

This is eventually consistent — under normal conditions, rate limits converge within
one gossip interval. During partitions, each node enforces its local view independently.

Each limiter gossips in its own `pg` group by default: `{seki_limiter, Name}`,
whatever term it is named by. Up to 0.5 the group of a limiter named `Name` was
`{seki_limiters, seki_limiter_Name}`, so nodes on 0.5 and on 0.6 do not gossip
with each other (see [Upgrading to 0.6](getting-started.md#upgrading-to-0-6)).
If you set `group` yourself, use a different group per limiter: limiters that share
a group merge each other's keys. Timestamps travel relative to the sender's clock,
so nodes with different uptimes merge token bucket, leaky bucket and GCRA state
correctly. Each node aligns sliding windows to its own clock, so windows that
start less than one window apart are merged as the same window, keeping the higher
counts. Configure a limiter with the same algorithm on every node: gossip for
another algorithm is ignored. Gossip from seki 0.4.x nodes is ignored too, so
during a rolling upgrade old and new nodes enforce their limits independently
until every node runs the new version.

seki starts the `pg` scope under its own supervisor unless a scope of that
name is already running. A scope your application started stays yours: seki
never starts it, and when it stops the limiter counts on its own node until
you have started it again. The gossip process of a limiter is supervised too and
is not linked to the limiters: if it dies it is restarted on the same table,
and no limiter is lost (see [Architecture](architecture.md#what-is-kept)).

## Telemetry Events

| Event | Measurements | Metadata |
|-------|-------------|----------|
| `[seki, rate_limit, allow]` | `remaining`, `cost` | `name`, `key` |
| `[seki, rate_limit, deny]` | `retry_after`, `cost` | `name`, `key` |
| `[seki, rate_limit, contention]` | `count` | `key` |

A `contention` event means a check was denied because its key stayed contended
past the worker deadline (1 s) or 1000 compare-and-swap attempts. The denial also
emits `deny` with `retry_after => 1`.

## Custom Backends

Implement the `seki_backend` behaviour to store rate limit state in Redis, Mnesia,
or any other store:

```erlang
-module(my_redis_backend).
-behaviour(seki_backend).

-export([init/1, get/2, put/3, update/4, atomic_update/3, delete/2, cleanup/2, terminate/1]).

atomic_update(State, Key, {Module, Function, Args}) ->
    %% Read Key as Current (not_found or {ok, Value}), then
    %% apply(Module, Function, [Current | Args]) returns
    %% {Result, keep} or {Result, {write, NewValue}}.
    %% Write NewValue only if Key still holds the value that was read
    %% (e.g. WATCH/MULTI or a Lua script in Redis), otherwise retry.
    %% Return {ok, Result}, or {error, contention} to deny the check.
    ...
```

`seki:check/3` runs every check through `atomic_update/3`, so concurrent checks of
one key cannot let more requests through than the limit allows. `seki:new_limiter/2`
refuses a backend without it with `{error, {backend_not_atomic, Backend}}`. To use
such a backend anyway, pass `allow_non_atomic => true`: checks then use `get/2` and
`put/3`, which is not atomic. See the `seki_backend` module docs for the full contract.
