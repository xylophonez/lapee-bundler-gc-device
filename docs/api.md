# API

## `bundled_message_complete/3`

Records a completed bundled item and schedules a purge after the configured
retention period. The purge is limited to the bundler item pointer/index paths
owned by the local cache.

## `status/3`

Returns retention and queue state for the GC worker.

Configuration keys:

- `lapee-bundler-completed-item-retention-ms`: retention window in milliseconds.
- `priv-wallet` and `port`: used to scope the local singleton worker.
- `store`: HyperBEAM store config; only delete-capable `hb_store_fs` stores are purged.
