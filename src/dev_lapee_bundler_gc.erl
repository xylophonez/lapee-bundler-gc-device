%%% @doc LapEE retention scheduler for completed bundler data items.
%%%
%%% The upstream bundler emits `bundled-message-complete' only after the bundle
%%% TX and chunks have completed. This hook records only item IDs plus cache
%%% paths and schedules a later GC pass, so the retention queue does not keep
%%% full dataitems alive.
%%%
%%% Purge is intentionally delete-only and restricted to the bundler item index
%%% path this device owns. HyperBEAM stores all binary cache leaves globally
%%% under `data/<hashpath>'; deleting derived message/cache leaves here can
%%% corrupt unrelated cached objects that happen to share the same store.
-module(dev_lapee_bundler_gc).
-implements(<<"lapee-bundler-gc@1.11">>).
-export([device_info/0, info/1, bundled_message_complete/3, status/3]).

-include_lib("hb/include/hb.hrl").
-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-endif.

-define(DEFAULT_RETENTION_MS, 15 * 60 * 1000).
-define(BUNDLER_PREFIX, <<"~bundler@1.0">>).

%% @doc Export the completion hook and status through the RC4 device interface.
device_info() ->
    #{exports => [<<"bundled-message-complete">>, <<"status">>]}.

%% @doc Legacy metadata entry point for existing Erlang callers.
info(_) -> device_info().

bundled_message_complete(_Base, Req, Opts) ->
    case {retention_ms(Opts), item_purge_targets(Req, Opts)} of
        {RetentionMs, {ok, ItemID, Targets}} when RetentionMs > 0 ->
            ensure_worker(Opts) !
                {
                    schedule,
                    ItemID,
                    RetentionMs,
                    Targets,
                    hb_opts:get(store, no_viable_store, Opts)
                },
            {ok, Req};
        _ ->
            {ok, Req}
    end.

status(_Base, _Req, Opts) ->
    Worker = ensure_worker(Opts),
    Ref = make_ref(),
    Worker ! {status, self(), Ref},
    receive
        {status, Ref, Status} ->
            {ok, #{<<"status">> => 200, <<"body">> => Status}}
    after 1000 ->
        {error, #{
            <<"status">> => 504,
            <<"body">> => <<"LapEE bundler GC status timed out.">>
        }}
    end.

ensure_worker(Opts) ->
    hb_name:singleton(server_name(Opts), fun() -> loop(initial_state(Opts)) end).

server_name(Opts) ->
    case hb_opts:get(priv_wallet, undefined, Opts) of
        undefined ->
            {?MODULE, hb_opts:get(port, default, Opts)};
        Wallet ->
            {?MODULE, hb_util:human_id(ar_wallet:to_address(Wallet))}
    end.

initial_state(Opts) ->
    #{
        items => #{},
        timer => undefined,
        scheduled => 0,
        expired => 0,
        failed => 0,
        last_error => undefined,
        retention_ms => retention_ms(Opts),
        purged_targets => 0,
        purge_mode => <<"bundler-index-only">>
    }.

loop(State) ->
    receive
        {schedule, ItemID, RetentionMs, Targets, Store} ->
            Now = erlang:monotonic_time(millisecond),
            Due = Now + RetentionMs,
            Items0 = maps:get(items, State),
            WasKnown = maps:is_key(ItemID, Items0),
            State1 =
                State#{
                    items =>
                        Items0#{
                            ItemID =>
                                #{
                                    due_at => Due,
                                    targets => Targets,
                                    store => Store
                                }
                        },
                    retention_ms => RetentionMs,
                    scheduled =>
                        maps:get(scheduled, State) + case WasKnown of
                            true -> 0;
                            false -> 1
                        end
                },
            loop(schedule_timer(State1));
        gc_tick ->
            loop(schedule_timer(expire_due(State)));
        {status, From, Ref} ->
            From ! {status, Ref, status_body(State)},
            loop(State);
        stop ->
            ok;
        _Other ->
            loop(State)
    end.

schedule_timer(State = #{items := Items, timer := Timer}) ->
    case is_reference(Timer) of
        true -> erlang:cancel_timer(Timer);
        false -> ok
    end,
    case next_due(Items) of
        none ->
            State#{timer => undefined};
        Due ->
            Delay = max(0, Due - erlang:monotonic_time(millisecond)),
            State#{timer => erlang:send_after(Delay, self(), gc_tick)}
    end.

next_due(Items) when map_size(Items) =:= 0 ->
    none;
next_due(Items) ->
    lists:min([maps:get(due_at, Entry) || Entry <- maps:values(Items)]).

expire_due(State = #{items := Items}) ->
    Now = erlang:monotonic_time(millisecond),
    {Due, Pending} =
        maps:fold(
            fun(ItemID, Entry, {DueAcc, PendingAcc}) ->
                case maps:get(due_at, Entry) =< Now of
                    true -> {[{ItemID, Entry} | DueAcc], PendingAcc};
                    false -> {DueAcc, PendingAcc#{ItemID => Entry}}
                end
            end,
            {[], #{}},
            Items
        ),
    expire_items(Due, State#{items => Pending}).

expire_items([], State) ->
    State;
expire_items([{_ItemID, Entry} | Rest], State) ->
    Targets = maps:get(targets, Entry),
    Store = maps:get(store, Entry),
    case purge_item(Targets, Store) of
        {ok, PurgedTargets} ->
            expire_items(
                Rest,
                State#{
                    expired => maps:get(expired, State) + 1,
                    purged_targets =>
                        maps:get(purged_targets, State) + PurgedTargets
                }
            );
        {error, Reason} ->
            expire_items(
                Rest,
                State#{
                    failed => maps:get(failed, State) + 1,
                    last_error => Reason
                }
            )
    end.

purge_item(Targets, no_viable_store) ->
    case map_size(Targets) of
        0 -> {ok, 0};
        _ -> {error, no_viable_store}
    end;
purge_item(Targets, Store) when map_size(Targets) =:= 0 ->
    _ = Store,
    {ok, 0};
purge_item(Targets, Store) ->
    purge_delete_stores(delete_capable_stores(Store), maps:keys(Targets)).

delete_capable_stores(no_viable_store) ->
    [];
delete_capable_stores(Stores) when is_list(Stores) ->
    [Store || Store <- Stores, delete_capable_store(Store)];
delete_capable_stores(Store) ->
    case delete_capable_store(Store) of
        true -> [Store];
        false -> []
    end.

delete_capable_store(#{<<"store-module">> := hb_store_fs}) -> true;
delete_capable_store(_) -> false.

purge_delete_stores([], _Paths) ->
    {ok, 0};
purge_delete_stores([Store | Rest], Paths) ->
    case purge_fs_targets(Store, Paths) of
        {ok, Count} ->
            case purge_delete_stores(Rest, Paths) of
                {ok, RestCount} -> {ok, Count + RestCount};
                Error -> Error
            end;
        Error ->
            Error
    end.

purge_fs_targets(Store, Paths) ->
    lists:foreach(
        fun(Path) ->
            lists:foreach(
                fun(FullPath) ->
                    case filelib:is_dir(FullPath) of
                        true -> _ = file:del_dir_r(FullPath);
                        false -> _ = file:delete(FullPath)
                    end
                end,
                fs_target_paths(Store, Path)
            )
        end,
        Paths
    ),
    {ok, length(Paths)}.

%% @doc Return both physical layouts for an owned logical bundler index key.
fs_target_paths(Store, Path) ->
    lists:usort([
        fs_add_prefix(Store, hb_escape:encode(Path)),
        fs_add_prefix(Store, Path)
    ]).

fs_add_prefix(#{<<"name">> := Prefix}, Path) ->
    Joined = hb_path:to_binary([Prefix, Path]),
    case is_abs_path(Prefix) andalso binary:first(Joined) =/= $/ of
        true -> <<"/", Joined/binary>>;
        false -> Joined
    end.

is_abs_path(Prefix) when is_binary(Prefix), byte_size(Prefix) > 0 ->
    binary:first(Prefix) =:= $/;
is_abs_path([$/ | _]) ->
    true;
is_abs_path(_) ->
    false.

status_body(State) ->
    #{
        <<"retention-ms">> => maps:get(retention_ms, State),
        <<"pending-items">> => map_size(maps:get(items, State)),
        <<"pending-purge-targets">> => pending_target_count(State),
        <<"scheduled-items">> => maps:get(scheduled, State),
        <<"retention-expired-items">> => maps:get(expired, State),
        <<"purged-targets">> => maps:get(purged_targets, State),
        <<"failed-items">> => maps:get(failed, State),
        <<"purge-mode">> => maps:get(purge_mode, State),
        <<"last-error">> => format_error(maps:get(last_error, State))
    }.

pending_target_count(State) ->
    maps:fold(
        fun(_ItemID, Entry, Count) ->
            Count + map_size(maps:get(targets, Entry))
        end,
        0,
        maps:get(items, State)
    ).

format_error(undefined) -> <<>>;
format_error(Reason) -> hb_util:bin(io_lib:format("~0p", [Reason])).

item_purge_targets(Req, Opts) ->
    case hb_maps:get(<<"body">>, Req, undefined, Opts) of
        Item when is_map(Item) ->
            try
                ItemID = hb_message:id(Item, signed, Opts),
                {ok,
                    ItemID,
                    #{item_path(ItemID, Opts) => <<>>}}
            catch _:_ -> error
            end;
        _ ->
            error
    end.

item_path(ItemID, _Opts) ->
    hb_path:to_binary([
        ?BUNDLER_PREFIX,
        <<"item">>,
        ItemID,
        <<"bundle">>
    ]).

retention_ms(Opts) ->
    opt_int(
        lapee_bundler_completed_item_retention_ms,
        ?DEFAULT_RETENTION_MS,
        Opts
    ).

opt_int(Key, Default, Opts) ->
    try hb_util:int(hb_opts:get(Key, Default, Opts))
    catch _:_ -> Default
    end.

-ifdef(TEST).

purge_mode_is_bundler_index_only_test() ->
    Status = status_body(initial_state(#{})),
    ?assertEqual(<<"bundler-index-only">>, maps:get(<<"purge-mode">>, Status)).

purge_item_preserves_shared_data_paths_test() ->
    StoreDir =
        list_to_binary(
            filename:join(
                "/tmp",
                "lapee-bundler-gc-" ++
                    integer_to_list(erlang:unique_integer([positive]))
            )
        ),
    Store = #{<<"store-module">> => hb_store_fs, <<"name">> => StoreDir},
    Opts = #{<<"store">> => Store},
    SharedPath = <<"data/shared-cache-object">>,
    BundlerPath = <<"~bundler@1.0/item/item-id/bundle">>,
    try
        ok =
            hb_store:write(
                Store,
                #{
                    SharedPath => <<"keep">>,
                    BundlerPath => <<"drop">>
                },
                Opts
            ),
        {ok, 1} = purge_item(#{BundlerPath => <<>>}, Store),
        ?assertEqual({ok, <<"keep">>}, hb_store:read(Store, SharedPath, Opts)),
        ?assertEqual({error, not_found}, hb_store:read(Store, BundlerPath, Opts))
    after
        _ = file:del_dir_r(StoreDir)
    end.


%% @doc The actual completion hook prunes both layouts and keeps shared data.
completion_hook_prunes_current_and_legacy_indexes_test() ->
    Store = hb_test_utils:test_store(hb_store_fs, <<"gc-layouts">>),
    Opts = #{
        <<"store">> => [Store],
        <<"priv-store">> => [Store],
        <<"priv-wallet">> => ar_wallet:new(),
        <<"cache-control">> => [<<"no-cache">>, <<"no-store">>],
        <<"lapee-bundler-completed-item-retention-ms">> => 25
    },
    Item = hb_message:commit(#{<<"body">> => <<"synthetic completed upload">>},
        Opts, <<"ans104@1.0">>),
    ID = hb_message:id(Item, signed, Opts),
    Logical = hb_path:to_binary([<<"~bundler@1.0">>, <<"item">>, ID, <<"bundle">>]),
    Shared = <<"data/shared-AO-object">>,
    ok = hb_store:write(Store, #{Logical => <<"encoded">>, Shared => <<"keep">>}, Opts),
    Prefix = maps:get(<<"name">>, Store),
    Current = filename:join(Prefix, hb_escape:encode(Logical)),
    Legacy = filename:join(Prefix, Logical),
    try
        ?assert(filelib:is_file(Current)),
        ok = filelib:ensure_dir(Legacy),
        ok = file:write_file(Legacy, <<"legacy">>),
        GC = #{<<"device">> => <<"lapee-bundler-gc@1.11">>},
        {ok, _} = hb_ao:resolve(GC,
            #{<<"path">> => <<"bundled-message-complete">>, <<"body">> => Item}, Opts),
        wait_for_test_expiry(GC, Opts, 100),
        ?assertNot(filelib:is_file(Current)),
        ?assertNot(filelib:is_file(Legacy)),
        ?assertEqual({ok, <<"keep">>}, hb_store:read(Store, Shared, Opts))
    after file:del_dir_r(Prefix) end.

wait_for_test_expiry(GC, Opts, Left) when Left > 0 ->
    {ok, Response} = hb_ao:resolve(GC, #{<<"path">> => <<"status">>}, Opts),
    Status = hb_maps:get(<<"body">>, Response, #{}, Opts),
    case hb_maps:get(<<"retention-expired-items">>, Status, 0, Opts) of
        1 ->
            ?assertEqual(1, hb_maps:get(<<"scheduled-items">>, Status, 0, Opts)),
            ?assertEqual(0, hb_maps:get(<<"failed-items">>, Status, 0, Opts));
        _ -> timer:sleep(20), wait_for_test_expiry(GC, Opts, Left - 1)
    end;
wait_for_test_expiry(_GC, _Opts, 0) -> error(gc_worker_did_not_expire_item).

-endif.
