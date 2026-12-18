# File copy-paste on macOS

macOS does not rely on FUSE or `/tmp/.rustdesk_<uuid>` placeholder files.

1. When the remote peer advertises clipboard files (`FormatList`), macOS immediately requests the descriptor list (`FormatDataRequest`) without touching the local pasteboard.
2. When `FormatDataResponse` arrives, macOS validates the file count, total byte size (default 100 MiB / 500 entries), path safety, and free disk headroom.
3. Eligible files/folders are downloaded in the background into a private `0700` per-batch directory under `~/Library/Caches/rustdesk-clipboard-files/<uuid>/` with their real names and hierarchy.
4. Once downloaded — and only if the local pasteboard was not modified in the meantime — the real top-level file URLs are written to `NSPasteboard` together with the `dyn.com.rustdesk.owner` loopback marker and tracked `changeCount`, and older cache batches are pruned.

## Files

### `pasteboard_context.rs`

Manages metadata requests, cache limits, loopback tracking, `NSPasteboard` publication, and cache cleanup.

### `paste_task.rs`

Downloads remote file contents over `FileContentsRequest`/`FileContentsResponse` using monotonic `stream_id`s to prevent stale chunks from corrupting newer copies.
