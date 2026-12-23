# stats-trace: answer guide

For grading the facts in an answer to `stats-trace.md`. Functions are named
rather than lines, which drift; `check-citations.lua` verifies the cited
lines. Paths are under `dot_config/nvim/lua/config/`. Update this guide when
the statistics implementation changes.

| # | Expected finding | Where |
|---|---|---|
| 1 | The Glimmer adapter factory calls `install_request_handler(adapter)`, which installs `request_handler` as the adapter's `opts.request` hook, idempotently. The handler wraps the default request's actions once. | `glimmer/init.lua` `M.adapter`; `glimmer_instrumentation.lua` `M.install_request_handler`, `M.request_handler` |
| 2 | `resolve_chat(send_opts, wrap_opts)` takes the chat key from the per-request send options (`bufnr`, set by CodeCompanion's `Chat:_submit_http`), falling back to a chat object or the wrapper options. | `glimmer_instrumentation.lua` `resolve_chat` |
| 3 | The wrapped handle's `cancel()` (and the wrapped `shutdown` used by `Chat:stop()`) records a terminal `cancelled` status and then delegates to the original. The record exists without token counts: missing values stay `nil`, not `0`. | `glimmer_instrumentation.lua` `M.wrap_send`, `M.request_handler`, `finalize` |
| 4 | Two mechanisms: the first terminal event wins (`state.terminal`), so a late `on_done` or `on_error` cannot change the status; and `record()` merges entries with the same `request_id`, so late usage completes one record instead of adding another. | `glimmer_instrumentation.lua` `finalize`, `observe`; `glimmer_stats.lua` `M.record` |
| 5 | `MAX_PER_CHAT = 50`. `record()` drops the oldest entries with `table.remove(list, 1)` and counts them per chat (`M.dropped`). | `glimmer_stats.lua` `M.MAX_PER_CHAT`, `M.record` |
| 6 | On `CodeCompanionChatCreated`, the Glimmer setup adds an `on_closed` chat callback that calls `stats.clear(c.bufnr)`, which also drops the chat's tool tallies. `:Glimmer clear` clears on demand. | `glimmer/init.lua` `M.setup`; `glimmer_stats.lua` `M.clear` |

Grade each question as correct, partly correct (right mechanism, wrong or
missing detail), or wrong. Also note claims the code does not support.
