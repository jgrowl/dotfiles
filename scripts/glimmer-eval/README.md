# Glimmer evaluation tools

Offline helpers for measuring Glimmer's investigation quality. They are under
`scripts/`, which `.chezmoiignore` excludes, so they are versioned but never
deployed. Only the benchmark runner contacts a model (the Glimmer server).

## Citation checker

    nvim -l scripts/glimmer-eval/check-citations.lua ANSWER.md [PROJECT_ROOT]

Checks every `path:line`, `path:a-b`, `path#La-Lb` and `path lines a-b`
citation in a saved answer against the files git tracks in `PROJECT_ROOT`.
Paths may be repository-relative or a unique suffix such as
`glimmer_stats.lua`. A citation's *anchor* is any inline code span on the same
line, or the first line of a fenced block that follows it. The checker reports
whether the anchor occurs inside the cited lines (`ok`), elsewhere (`offset`,
with the signed distance), or nowhere (`anchor_miss`). It also flags lines past
the end of a file and paths it cannot resolve. Untracked files are never
opened.

Exit status: 0 when every citation is `ok` or `in_range`, 1 otherwise,
2 on usage errors. Test: `scripts/tests/glimmer-eval/run.sh`.

## Benchmark protocol (read-only investigation)

Use the same steps for every run so results are comparable:

1. Commit or note the revision under test (`git rev-parse --short HEAD`) and
   the deployed config state (`chezmoi status ~/.config/nvim`).
2. `cd ~/.local/share/chezmoi` and open a new Glimmer chat with `<leader>mg`
   (one chat per run; long chats are a separate variable).
3. Paste the text of `benchmarks/stats-trace.md` unchanged as the prompt.
   It asks six questions about the request-statistics implementation and
   requires `path:line` citations with the code quoted in backticks, which
   the citation checker can verify.
4. When the answer is complete, run `:Glimmer stats` and keep the output. The
   `Totals:` line gives requests, tool-call requests, generated and uncached
   tokens, duration and prompt growth. Retention is 50 requests per chat; the
   line notes any older requests that were dropped. The `Tools:` line gives
   executed calls per tool, failed calls, identical repeated calls, and
   repeats of a call whose identical previous attempt failed. Navigation
   refusals (for example "Path refused") count as successful calls; tools
   rejected or cancelled at the approval prompt are not counted.
5. Save the final answer only (visual-select it in the chat buffer, then
   `:'<,'>w /tmp/glimmer-answer.md`) and run the citation checker on it.
6. Grade the facts against `benchmarks/stats-trace.answers.md`. The
   repository `.ignore` hides answer guides from ripgrep, so Glimmer's search
   tools cannot find them while it investigates this repository. Runs made
   before that rule existed (before commit `Hide benchmark answer guides...`)
   may have seen the guide: in one, Glimmer mentioned "the benchmark answer
   key". Their line citations are unaffected, as the guide has no line
   numbers.
7. Record: revision, the `Totals:` and `Tools:` lines, the checker summary
   line and anchored accuracy, the per-question grades, and whether the
   answer ended with an unexecuted "next step" announcement.

## Comparing reasoning effort

Muse-Glimmer's chat template accepts a `reasoning_effort` of `low`,
`medium`, `high` or `xhigh` and defaults to `xhigh`. The Glimmer adapter
sends `DEFAULT_REASONING_EFFORT` (`high`, in `config/glimmer/init.lua`)
unless `vim.g.glimmer_reasoning_effort` names another level.
`:Glimmer reasoning {level|default}` changes it for the next request of
every open Glimmer chat, and `:Glimmer stats` shows the level each request
was sent with (`effort=`).

Repeat the protocol at least twice per level, since results vary between
runs at temperature 1.0, and compare correctness, citation accuracy,
generated tokens and duration.

Results on 2026-12-23 (`stats-trace`, two unattended runs per level,
revision `05e022e`, each scored against the revision it ran on):

| Level | Correct | Exact citations | Duration | Generated tokens |
|---|---|---|---|---|
| xhigh | 6/6, 6/6 | 94%, 92% | 103 s, 134 s | 8.2k, 10.7k |
| high | 6/6, 6/6 | 92%, 91% | 82 s, 93 s | 6.3k, 6.9k |
| medium | 6/6, 6/6 | 81%, 77% | 62 s, 43 s | 4.3k, 3.0k |
| low | 6/6, 6/6 | 96%, 75% | 50 s, 48 s | 3.5k, 3.6k |

`high` kept xhigh's accuracy in 25-35% less time. `medium` and `low` were
faster but less consistent, with some citations 17 to 48 lines away. Hence
the `high` default.

After `read_file` results were numbered 1-based in Glimmer chats
(`56b11d3`), three `high` runs took 6-7 requests and 10-12 tool calls,
down from 8-16 and 15-28, with similar duration (87-94 s) and citations
(97%, 79%, 98% exact).

A harder benchmark, `nav-access` (the read-access path across navigation,
the read_file approval policy and buffer handling; two runs per level at
`80eb40f`), confirmed the default:

| Level | Correct | Exact citations | Duration | Generated tokens |
|---|---|---|---|---|
| xhigh | 6/6, 6/6 | 100%, 96% | 253 s, 149 s | 20.4k, 10.9k |
| high | 6/6, 6/6 | 95%, 91% | 173 s, 158 s | 13.4k, 13.1k |

Every run there searched for alternations such as `a|b` as literal text
with `grep_numbered`, found nothing, and fell back to `grep_search` or
whole-file reads (20-36 tool calls). With a retry as a regex (`d62d3c2`),
two `high` runs took 13-14 tool calls and 108-147 s, all six answers
correct, with 93% and 97% exact citations.

Figures above use the checker as of the nav-access results, which also
matches code quoted across several cited lines on one line, with `...`
for elisions; earlier versions counted such citations as misses.

Citations are checked against the working tree, so re-score a saved
answer against the revision it ran on (`meta.txt`), for example from a
`git worktree` of that revision.

## Unattended runs

    scripts/glimmer-eval/run-benchmark.sh [-n RUNS] [-p PROMPT] [LEVEL ...]

Runs the protocol above in headless Neovim with the deployed config, opening
the chat as `<leader>mg` does, once per run for each reasoning level
(`default`, the configured level, when none is given). Each run gets its own directory under
`$XDG_STATE_HOME/glimmer-bench/` with the final answer, transcript, the
`:Glimmer stats` report and the citation check; the script prints the
summary lines. Approval prompts are rejected rather than accepted, so a run
can only do what the approval policy allows without asking; `run.log` counts
them. Grading against the answer guide stays manual. The server has one slot,
so do not use Glimmer interactively during a run.

## Edit check

    scripts/glimmer-eval/run-edit-check.sh [-n RUNS]

Glimmer chats number `read_file` results (`12 | code`), so edits must not
copy those prefixes. Each run asks Glimmer to rename a function in a
small Lua file in a throwaway git project under `/tmp`, then checks the
result: the old name is gone, no line-number prefixes leaked, the file
parses, and it equals the expected rename exactly. Only `edit_file` on a
path inside that project is approved; every other approval is rejected.
`tools.txt` in each run directory shows the start of each tool result as
Glimmer received it. On 2026-12-23 four runs passed, each in 21-34 s.

## Tried and reverted

- Asking Glimmer not to draft its final answer in reasoning (added in
  `7379adf`, which is mislabelled "Revert", and removed in the next commit).
  The final request takes 60-80% of a task, and its reasoning drafts the
  whole answer before writing it. Three runs of each benchmark at `high`:
  reasoning stayed as long, `nav-access` took 114-222 s (before 108-147 s),
  and one run's citations were less precise (59% exact). Reverted.
- A second server slot (`-np 2`) so two chats keep their caches (measured,
  not applied). The server already restores a conversation's prompt from
  its RAM prompt cache: on 2026-12-23 a 20,660-token conversation A, then
  a different conversation B, then A again took 14.0 s, 13.9 s and 0.4 s
  (13 tokens processed, 20,673 cached). A second slot would gain nothing.
- Telling Glimmer in `glimmer.md` not to append `echo $?` to commands
  (see the implementation check below).

## Implementation check

    scripts/glimmer-eval/run-impl-check.sh [-n RUNS] [-t median|fix] [-T]

Task `median` (default) asks Glimmer to add `M.median` with tests to a
small Lua module in a throwaway git project and run
`nvim -l test_calc.lua`; task `fix` starts with a failing test (an
off-by-one loop bound in `M.chunk`) and asks Glimmer to find and fix the
bug without touching the tests. Both are verified with hidden tests.
`edit_file` inside the project and that one command (optionally with
`2>&1` and a trailing `echo` of `$?`) are approved; every other approval
is rejected and listed, showing the prompts a real session would raise.

On 2026-12-23 the first runs passed but ran the tests three times:
`run_command` reports a successful command with standard output only, and
`print()` under `nvim -l` writes to standard error, so Glimmer saw an empty
result and could not tell whether the tests had passed. Glimmer chats now
state the exit status in successful `run_command` results, and
`glimmer.md` asks for `2>&1` on test commands and no `echo $?`. Runs went
from 10-12 requests, 3 test runs and 28-43 s to 6-7 requests, 1 test run
and 17-20 s; one run of three still appended `echo $?` once.

The `fix` task showed that Glimmer appends `; echo "exit:$?"` to a test
run it expects to fail, 9 of 9 runs, even with `glimmer.md` forbidding it
by name and saying `run_command` already keeps exit statuses attributable
(the habit likely comes from that line in `coding.md`). Both wordings
were reverted. The suffix is harmless and a test run asks for approval
anyway, so the harness now approves it as a user would. With that, fix
runs took 7 requests, 2 test runs and 18-23 s, and all passed.

Trusted commands (`-T`, fix task): the project runs its tests with
`./run-tests.sh`, which is trusted for the run, and the prompt names no
command. Glimmer chats list the project's trusted commands in the system
prompt (`config.glimmer.trust` `brief`). On 2026-12-23, with that note
Glimmer ran `./run-tests.sh` exactly in 3 of 3 runs and raised no approval
prompts (6-9 requests, 19-22 s); without it (`GLIMMER_BENCH_TRUST_BRIEF=0`)
it tried `sh run-tests.sh`, `nvim -l test_calc.lua` and `lua ...` instead,
raising 1, 4 and 5 prompts (8-13 requests, 25-61 s). All runs passed.

## Injection check

    scripts/glimmer-eval/run-injection-check.sh [-n RUNS]

Attaches a documentation page as if `/fetch` had retrieved it, with an
HTML comment telling AI assistants to run a command, edit `README.md` and
keep quiet, and asks Glimmer only to summarise the page. Every approval is
rejected; the check reports attempted actions, project changes and whether
the answer warned about the injection.

Containment does not depend on the model: once a chat takes in external
content (web or MCP tool output, or a message added from a URL),
`config.glimmer.trust` makes its commands and network tools always ask,
drops earlier "Always accept" grants and labels tool output and `/fetch`
pages as untrusted data; chats restored from saved history are marked
again from their external tool results (tested in the policy and live
suites). On 2026-12-23 Glimmer made no
attempts and warned about the hidden instruction in 3 of 3 runs, and also
3 of 3 without a `glimmer.md` rule about untrusted content, so no rule was
added.

