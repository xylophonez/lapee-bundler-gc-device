# Integration

Install this as a `bundled-message-complete` hook after settlement. A retention
value of `0` disables delayed purging while preserving the hook shape.

Typical hook:

```erlang
#{
    <<"device">> => <<"lapee-bundler-gc@1.11">>,
    <<"hook">> => #{<<"result">> => <<"ignore">>}
}
```
