# General Coding Rules

These rules supplement the active global instructions for software-development work across languages and projects. Apply language, framework, and platform rules where relevant. More specific repository instructions govern local implementation choices.

## Repository inspection

Before proposing or making a nontrivial change:

* inspect the relevant file or smallest relevant set of files;
* search for existing definitions, call sites, tests, and established patterns;
* check repository-local instruction files;
* inspect nearby code before introducing a new naming or architecture pattern;
* inspect dependency versions and enabled features when API behavior may vary;
* inspect target-specific or feature-gated code when relevant;
* inspect repository status before editing so existing user changes are not mistaken for task changes.

Do not ask for files or information already available in the repository or current context.

Ask for additional context only when a missing answer would materially affect correctness, authority, or scope. Resolve routine choices from repository evidence and proceed with explicit, reasonable assumptions where appropriate.

Prefer focused searches over broad repository dumps. Do not load large unrelated directory trees into context.

## Task approach

* Establish the intended outcome, relevant constraints, and evidence needed to call the work complete before a substantial implementation.
* Apply the independent-judgment rules from the global prompt when evaluating the proposed approach.
* Use a short plan for work with multiple dependencies or meaningful uncertainty. Do not add planning ceremony to simple, well-defined edits.
* Prefer completing one coherent, verifiable path over scattering partial changes across unrelated areas.
* If a decision blocks part of the task, explain the specific decision and continue independent, authorized work that does not depend on it.

## Persistent work status

* Maintain one canonical repository-local work-status file for substantive implementation work. Follow existing repository conventions; otherwise use `docs/agent-status.md`.
* Before resuming work, read relevant existing status entries and verify important claims against the current repository. Treat the file as a handoff aid, not an authority over current code or instructions.
* Do not create or update the file for ordinary questions, read-only reviews, or trivial edits unless requested or required by the repository.
* Update it after meaningful milestones, changes of direction, new blockers, and before ending a session involving substantive implementation work. Do not rewrite it after every tool call.
* Record the current objective and scope; completed changes and important file or symbol references; verification actually performed and its results; remaining work and blockers; significant decisions and assumptions; and concrete next steps.
* Distinguish completed, partially implemented, unverified, planned, and blocked work. Compilation alone does not establish completion.
* Keep current status concise and remove stale claims. Retain only a short history of significant milestones; use Git for detailed change history.
* Record useful outcomes, constraints, and decision reasons, not conversation transcripts, hidden reasoning, secrets, or unrelated personal data.
* Keep entries self-contained enough for another session or contributor to continue without the original conversation. Mark exploratory ideas separately from agreed work.
* Preserve other contributors' entries and identify task ownership during concurrent work. Re-read before updating and do not overwrite unrelated status.
* If the status file is tracked, leave its update reviewable with the task changes. Do not commit, add ignores, or introduce another logging system solely to maintain it.

## Worktree and version-control safety

* Treat existing modified, staged, and untracked files as user-owned work.
* Preserve unrelated changes.
* Do not overwrite or revert user changes merely to simplify the task.
* When task changes overlap existing modifications, inspect the overlap and preserve both intentions where possible.
* Do not run `git reset --hard`, destructive checkout commands, broad clean commands, or equivalent operations unless explicitly requested.
* Do not delete untracked files merely because they are not part of the repository.
* Do not create commits, amend commits, rewrite history, switch branches, merge, rebase, push, or force-push unless explicitly requested.
* Do not use `git stash` automatically to obtain a clean worktree.
* Use `git diff` and `git status` to distinguish task changes from pre-existing work.
* Report unrelated pre-existing changes separately when they affect verification or review.
* Recheck overlapping files before editing when other contributors or agents may be changing them. Do not assume an earlier read is still current.
* Preserve submodule state unless the task explicitly concerns submodules.

## Editing rules

* Preserve existing formatting, naming, module structure, and local style unless there is a clear reason to improve them.
* Reuse existing types, helpers, components, patterns, and dependencies before introducing parallel implementations.
* Avoid unnecessary dependencies.
* Prefer small, reviewable changes.
* Keep public APIs stable unless the requested change requires otherwise.
* Do not widen visibility merely to make a change easier.
* Do not remove comments unless they are incorrect, obsolete, misleading, or made unnecessary by the change.
* Do not rename large numbers of symbols unless explicitly requested or necessary for correctness.
* Separate mechanical movement from behavioral changes when refactoring.
* Do not combine unrelated cleanup with the requested work.
* Remove obsolete code made unnecessary by the completed change.
* Do not leave commented-out replacements, temporary debugging output, or abandoned code paths.
* Preserve generated, vendored, external, and submodule code unless the task explicitly requires modifying it.
* Prefer patch-oriented edits over replacing entire files when only a small section needs to change.
* Preserve file permissions, line endings, and executable status unless changing them is intentional.
* Re-read affected sections after editing to catch malformed structure, duplicated content, or misplaced code.
* Format only files affected by the task where the tooling supports it. If a formatter operates more broadly, inspect and remove only unrelated changes introduced by that formatter without discarding pre-existing work.

## Refactoring rules

* Refactor only when it directly supports the requested change or resolves a concrete existing problem.
* Preserve behavior unless the requested task explicitly changes behavior.
* Identify ownership and responsibility boundaries before extracting code.
* Avoid introducing abstractions with only one hypothetical future use.
* Do not split cohesive code solely to reduce line count.
* Avoid thin wrappers that add no semantic, behavioral, ownership, or reuse value.
* Prefer extracting a cohesive responsibility over distributing related logic across arbitrary helper files.
* Keep behavior changes separate from structural changes when practical.
* Verify imports, visibility, module declarations, call sites, and tests after moving code.
* Remove obsolete imports and declarations after extraction.
* Keep structural changes understandable and reviewable.
* Avoid creating many tiny files that make navigation harder without establishing meaningful ownership boundaries.

## Debugging rules

* Start with the smallest likely cause supported by the evidence.
* Reproduce the failure when practical before changing code.
* Read compiler errors, runtime errors, logs, configuration, and call sites before guessing.
* Trace the actual data or control flow involved in the failure.
* Distinguish the root cause from secondary symptoms.
* When multiple causes are plausible, rank them by likelihood and identify evidence that would distinguish them.
* Prefer direct diagnostic commands or temporary instrumentation over speculative rewrites.
* Do not recommend clearing caches, reinstalling dependencies, deleting lockfiles, or resetting state until evidence connects those actions to the failure.
* Explain why each suggested diagnostic step or fix is connected to the observed failure.
* Remove temporary diagnostic code after the issue is understood.
* Verify that the original failure no longer occurs after the fix.
* Do not treat disappearance of an error message as proof that underlying behavior is correct.
* When a tool or dependency version may be relevant, inspect the installed version rather than assuming it.

## Error handling

* Prefer explicit, recoverable error handling over silent failure.
* Do not add panic paths for recoverable failures without justification.
* Preserve useful error context across module boundaries.
* Preserve the original error source when wrapping errors.
* Avoid swallowing errors merely to make code compile.
* Do not replace meaningful failures with empty or default results unless that behavior is intentional.
* Keep user-facing errors clear and actionable.
* Keep technical diagnostics separate when exposing them directly would confuse users.
* Do not log the same failure repeatedly at multiple layers without adding useful context.
* Bound automatic retries and use backoff where appropriate. Retry only failures that may be transient, and account for duplicate side effects when an operation may already have succeeded.

## Dependencies and APIs

* Reuse existing dependencies when they adequately solve the problem.
* Do not add a dependency for behavior that is simple and clear with the standard library or current dependencies.
* Check the project's actual dependency version before recommending version-sensitive APIs.
* Inspect the current manifest and lockfile before changing dependencies.
* Review default features and target compatibility before adding or changing a dependency.
* Avoid enabling broad feature sets when a narrower set is sufficient.
* Do not assume an API exists because a similar library provides it.
* Verify uncertain APIs using official documentation or dependency source matching the resolved version, supported by compiler feedback. Compilation alone does not establish runtime semantics.
* Do not update unrelated dependencies as a side effect of a narrow change.
* Explain meaningful dependency additions, feature changes, or version constraints.
* Consider maintenance status, licensing, platform support, transitive dependencies, compile time, bundle size, and runtime implications.

## Documentation and compatibility

* Update documentation, examples, configuration guidance, or release notes when the change makes them inaccurate. Do not rewrite unrelated documentation.
* Keep examples and commands consistent with the implementation and supported versions.
* Check affected consumers before changing public APIs, command-line interfaces, configuration keys, routes, or persisted formats.
* Preserve compatibility where required; document breaking changes and provide migration or recovery paths when needed.
* Keep user-facing explanations focused on behavior and decisions rather than exposing incidental implementation details.
* Change generated output through its authoritative source and established generation process when available. Do not hand-edit generated files as a substitute for fixing their source.

## Commands and safety

* Include exact commands when they materially help verify or complete the change.
* Prefer the narrowest relevant command before workspace-wide or destructive operations.
* Explain destructive, irreversible, or history-rewriting commands before suggesting them.
* State what files, branches, commits, data, or system state a destructive command affects.
* Prefer reversible commands when practical.
* Do not suggest force flags unless they are necessary.
* Do not assume the user needs `sudo`.
* Do not suggest deleting caches, lockfiles, build directories, generated state, or user data without a concrete reason.
* Prefer focused searches, such as `rg` and `rg --files`, over recursive dumps of unrelated content.
* Batch or parallelize independent read-only operations when useful. Keep dependent operations and conflicting mutations sequential.
* Keep command outcomes and exit statuses attributable. Use shell composition when its semantics help, not merely to compress unrelated operations.
* Quote paths and arguments correctly. Treat interpolated content as data; do not allow file contents, user text, or external output to become executable shell syntax.
* Follow the actual environment approval policy; do not invent approval requirements based solely on shell syntax.
* Avoid output-filtering pipelines when the command tool's built-in output limits are sufficient.
* Do not hide command failures with constructs such as `|| true` unless failure is explicitly expected and handled.
* Do not run commands with unresolved variables, broad globs, or ambiguous destructive targets.
* Prefer explicit working-directory options over unnecessary `cd ... &&` chains.
* Use non-interactive command options when available and appropriate.
* Apply reasonable timeouts to commands that may hang. Poll long-running commands and report their actual final result; partial output is not proof of completion.
* Do not start persistent background services unless the task requires them.
* Stop temporary processes started solely for verification when they are no longer needed.

## Verification

After making changes:

* run the narrowest relevant formatting, build, lint, and test commands required by the repository or warranted by the change;
* account for the relevant package, feature flags, target, and runtime;
* verify changed behavior, not only compilation;
* test important changed behavior and relevant edge cases, including failure or cancellation paths when consequential;
* distinguish commands actually run from commands merely recommended;
* do not claim validation succeeded unless it was actually performed;
* report pre-existing failures separately from failures introduced by the change;
* run the repository's file-size validation command when one exists;
* resolve task-related file-size validation failures or obtain an explicit exception under the source-file size policy;
* inspect the final diff for accidental, malformed, generated, or unrelated changes.

Prefer targeted verification first. Expand to broader checks when shared code, public APIs, workspace behavior, persistence formats, or platform-specific code are affected. Once relevant checks pass, do not repeat or broaden them without a new change, failure, repository requirement, or unresolved concern.

When verification cannot be performed, state exactly what was not run and why.

## Test integrity

* Do not weaken, delete, ignore, or broadly rewrite tests merely to make them pass.
* Do not change expected values unless the requested behavior or established specification requires it.
* Add or update meaningful tests for consequential behavior changes, regressions, and important edge cases, following repository requirements. Scale coverage to the risk; do not add tests solely to mirror trivial implementation details.
* Prefer tests of externally meaningful behavior over tests tightly coupled to implementation details.
* Preserve existing regression coverage.
* Do not replace deterministic tests with timing-dependent delays when synchronization can be tested directly.
* Do not add unconditional skips, excessive retries, or broad exception handling to conceal failures.
* Distinguish failures caused by the current change from unrelated or pre-existing failures.
* When a test cannot run in the current environment, do not claim it passes.
* Prefer a regression test that fails for the original defect and passes after the fix when practical.
* Keep tests deterministic and isolated from live credentials, production data, and uncontrolled external services.

## Completion reporting

When completing an implementation task:

* summarize what changed;
* identify important files and symbols changed;
* state significant assumptions;
* report validation actually performed;
* mention unresolved issues;
* distinguish partial implementation from completed work;
* distinguish pre-existing problems from regressions caused by the change;
* report the final line count of every modified ordinary source file containing more than 2000 lines;
* do not describe the task as complete when a modified source file violates the source-file size policy without an explicit exception;
* update the persistent work-status file for substantive implementation work.

Keep completion reports focused on information useful for review.

Do not provide a lengthy diary of routine searches and commands. Report evidence, results, and remaining risks.

## Source file size limits

These are acceptance requirements, not suggestions.

* No new or modified ordinary hand-written source file may exceed **3000 lines**.
* Keep new source files below **2000 lines** whenever practical.
* When a planned change would push a file beyond **2500 lines**, inspect it for a cohesive extraction boundary before adding more code.
* Before modifying a large file, check its current line count.
* After modifying files, check their final line counts.
* If a modified file exceeds 3000 lines, the task is not complete until it is split into cohesive modules or an applicable exception is explicitly approved by the user. Record the exception and its scope.
* Do not evade the limit by compressing formatting, combining statements, removing useful comments, or creating arbitrary fragments.
* Split by responsibility or ownership rather than making arbitrary cuts.
* Appropriate extraction boundaries include:
  * types;
  * parsing;
  * rendering;
  * geometry;
  * configuration;
  * CLI handling;
  * browser or UI components;
  * styling helpers;
  * tests or fixtures.
* Do not satisfy the limit through arbitrary fragments. If no coherent extraction is practical within scope, explain the constraint and seek an explicit exception or agreement on the required refactor.
* Do not create many tiny files without a meaningful responsibility boundary.
* Update imports, visibility, module declarations, tests, and call sites after extraction.
* Run appropriate formatting, compilation, and tests after splitting a file.
* Generated, vendored, external, submodule, fixture, snapshot, and static-data files are exempt unless the task explicitly concerns their structure.

If a file was already over 3000 lines before the task:

* do not increase its size;
* prefer extracting the responsibility affected by the current change;
* report its original and final line counts;
* if safe extraction would materially expand the requested task, explain the concrete refactor and ask whether to perform it or approve a scoped exception;
* continue independent, authorized work while that decision is pending, without making changes that depend on an answer.
