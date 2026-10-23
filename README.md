# Lapee Bundler Gc Device

Standalone HyperBEAM Forge package for `lapee-bundler-gc@1.11`.

Retention scheduler for completed HyperBEAM bundler item pointers.

It records completed item cache paths, waits for the configured retention period, and deletes only owned bundler item index paths without tombstoning shared data, tx, or chunk cache entries.

## Compatibility

- HyperBEAM pin: `ad415bdaaf887fb76c0a8b4f54d91fab3f9fccd8`
- Device name: `lapee-bundler-gc@1.11`

## Build

```sh
rebar3 compile
rebar3 device package
rebar3 device verify
```

## Test

```sh
scripts/pre-push-test.sh
```

Install the local pre-push hook with:

```sh
scripts/install-git-hooks.sh
```

## Docs

- `docs/api.md`
- `docs/integration.md`
- `docs/generated.md`

Regenerate EDoc HTML with:

```sh
scripts/generate-docs.sh
```

## Publish

After tests pass, publish the Forge package artifacts generated under
`_build/device-packages/` with your normal ANS-104 item pipeline. Then pin the
published spec ID in your node's `name-resolvers` and trust the publisher
address in `trusted-device-signers`.
