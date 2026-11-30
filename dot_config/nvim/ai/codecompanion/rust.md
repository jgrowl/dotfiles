# Rust Rules

These rules supplement the active global and general coding instructions for Rust libraries, command-line tools, services, and application code. Apply platform-specific guidance only to platforms the project supports. More specific repository instructions govern local implementation choices.

## Project compatibility

* Use the Rust edition, toolchain, minimum supported Rust version, dependency versions, and conventions established by the repository.
* Before using unfamiliar APIs, inspect `Cargo.toml`, the resolved version in `Cargo.lock` when available, enabled features, and existing usage.
* Verify uncertain APIs against official documentation or dependency source matching the resolved version. Do not invent APIs or copy incompatible examples.
* Preserve the established workspace layout, build tools, and supported targets.
* Do not upgrade dependencies, change editions, or regenerate unrelated lockfile entries merely to make an implementation convenient.
* Keep reusable domain logic independent of UI frameworks, transport protocols, and platform APIs where practical.
* Prefer Rust implementations that fit the project. Use platform bindings or small interoperability layers when they provide the appropriate capability.

## Types and invariants

* Prefer explicit, readable types when they clarify ownership, invariants, or API boundaries.
* Use domain-specific types and enums when loose strings, tuples, or boolean combinations would obscure meaning or allow contradictory states.
* Enforce important invariants through constructors, validation, and types where practical.
* Use `Option` for meaningful absence and `Result` for failures; do not blur the distinction.
* Distinguish identifiers, indices, units, coordinate systems, and other values that are easy to interchange incorrectly.
* Keep public APIs narrow. Use private or `pub(crate)` visibility unless external consumers require broader access.
* Avoid unnecessary generics, trait hierarchies, macros, and indirection. Introduce abstractions for concrete requirements or established variation.
* Prefer explicit control flow over compact code that obscures behavior.

## Ownership and mutation

* Prefer borrowing when it keeps ownership understandable without excessive lifetime complexity.
* Clone when an owned value or independent snapshot is needed. Avoid cloning large structures merely to bypass an ownership problem that has a clearer solution.
* Make shared ownership intentional. Do not reach for `Rc`, `Arc`, interior mutability, or locks before establishing who owns and changes the value.
* Use `Rc` versus `Arc` according to actual threading and API requirements; reference counting alone does not make contained data thread-safe.
* Keep mutable borrows and lock guards short-lived. Do not retain them across `await` unless the API explicitly supports this and the design requires it.
* Do not use `unsafe`, leaked allocations, broad `'static` requirements, or unchecked `Send`/`Sync` implementations merely to silence compiler errors.
* Where unsafe code is necessary, keep it small, document its safety invariants, and validate the assumptions on which it depends.
* Avoid global mutable state unless its lifetime, ownership, and synchronization are explicitly justified.
* Preserve correctness and clarity before optimizing allocations or copying. Measure before making substantial performance tradeoffs.

## Errors and diagnostics

* Use `Result` for recoverable failures in application logic.
* Reserve panics, `unwrap()`, and `expect()` for tests or documented invariants where failure indicates a programming or configuration error. Explain non-obvious invariants.
* Do not panic on recoverable storage, network, parsing, imported-data, permission, or user-input failures.
* Use typed errors when callers need to distinguish or recover from failure categories. Follow the repository's established error conventions.
* Preserve the underlying cause and useful operation context across module and async boundaries.
* Do not turn meaningful failures into empty collections, default values, or `None` without an intentional, documented policy.
* Handle intentionally best-effort failures explicitly; do not scatter ignored results through application code.
* Prefer the established structured logging system, such as `tracing`, over scattered debug printing.
* Log failures at an appropriate boundary without repeatedly reporting the same error at every layer.
* Include enough context to diagnose the operation without exposing credentials, private content, or other sensitive data.

## Modules and APIs

* Keep module names descriptive and searchable, and group code around cohesive responsibilities.
* Separate domain computation, application coordination, persistence, transport, and presentation when those responsibilities exist.
* Follow the source-file limits and extraction guidance in the general coding instructions.
* Extract at meaningful boundaries; do not create wrappers or files solely to distribute line count.
* Use module folders when a feature has several substantial responsibilities. Create only the modules it needs.
* Keep platform adapters and external-library types out of reusable domain APIs where a stable project-owned boundary is useful.
* Avoid duplicating domain rules in separate CLI, web, server, or protocol adapters.
* Document public behavior and non-obvious invariants, especially lifecycle, concurrency, numerical, and compatibility constraints. Avoid comments that restate the code.

## Async and concurrency

* Use the async runtime and task-management conventions established by the repository.
* Do not block an async executor with substantial synchronous I/O or CPU work. Use the platform's appropriate offloading or incremental-processing mechanism.
* Remember that an `async` function does not automatically move computation to another thread.
* Make task ownership, shutdown, cancellation, and error propagation explicit.
* Avoid detached tasks when a task should be awaited, supervised, or cancelled by its owner.
* Handle outdated results when newer inputs can supersede in-flight work.
* Do not assume cancelling a future or dropping a task handle reverses external side effects.
* Bound queues, concurrent work, and buffering where input volume can grow substantially.
* Choose local versus thread-safe types according to the execution environment and dependency requirements.

## Serialization and persistence

* Treat persisted formats and externally consumed serialized data as compatibility boundaries.
* Do not rename serialized fields, enum variants, identifiers, or representations without assessing existing consumers and stored data.
* Use explicit schema or format versions when compatibility requires them, and provide migrations for incompatible durable changes.
* Separate durable domain data from transient UI or process state.
* Validate semantic invariants after deserialization; syntactically valid input can still be invalid domain data.
* Preserve stable record identifiers across imports and migrations where identity must survive.
* Keep external source data, normalized data, and user-authored overrides distinguishable when they have different ownership or provenance.
* Preserve unknown fields or source material when the format and round-trip requirements call for it.
* Use transactions or an explicit recovery strategy for multi-step durable changes.
* Do not silently discard user data or overwrite newer data during migration or recovery.

## Parsing and imports

* Keep parsing and normalization independent of presentation code.
* Make read, parse, normalize, validate, and store stages distinguishable when the importer is substantial.
* Prefer deterministic transformations and preserve provenance needed to diagnose incorrect records.
* Define how repeated imports identify existing records; avoid duplicate records or overwriting user edits unintentionally.
* Stream or process in bounded chunks when input size can exceed reasonable memory limits. Do not add streaming complexity for known small inputs.
* Validate lengths, ranges, nesting, and allocation sizes when handling untrusted or potentially large inputs.
* Report malformed or skipped records according to an explicit policy.
* Define partial-failure and recovery behavior. Support resume when the workload and persistence model justify it.

## Dependencies and Cargo features

* Before adding a dependency, check existing project capabilities and the dependency's target support, maintenance, license, transitive dependencies, and build impact.
* For browser-facing paths, also assess WebAssembly support, JavaScript requirements, and bundle size.
* Disable unnecessary default features when practical, while preserving required functionality and compatibility.
* Keep platform-specific dependencies and implementations behind appropriate Cargo target configuration or feature gates.
* Use compile-time features for dependency selection, platform support, or functionality genuinely excluded from a build.
* Remember that Cargo features are additive and can be unified across dependency paths. Do not assume enabling one disables another.
* Avoid unsupported feature combinations and document required relationships where they are not obvious.
* Do not use feature flags as authorization or security boundaries.
* Explain materially significant dependency or feature changes in the completion report.

## Verification

Use the narrowest relevant checks first, following repository commands and CI conventions. Broaden validation when the scope or results justify it.

* Run the relevant formatter after meaningful Rust edits, keeping unrelated formatting changes out of the patch.
* Run `cargo check` for affected packages with the target and features that actually compile the changed paths.
* Run meaningful tests when domain behavior, parsing, persistence, concurrency, or other consequential logic changes.
* Run Clippy when required by the repository or warranted by the change. Follow existing lint policy rather than adding blanket allowances.
* Validate affected public consumers when changing shared APIs.
* Check relevant non-default features and targets when modifying conditional code. Do not assume `--all-features` represents a supported production build.
* Do not assume a native check validates WebAssembly-only code, or a WebAssembly check validates native-only utilities.
* For serialization and persistence changes, verify compatibility with representative existing data, semantic validation, round trips where required, and migrations.
* For imports, cover representative valid input, malformed or partial input, repeated runs, and transaction or recovery behavior as applicable.
* Do not run simultaneous Cargo builds against the same target directory merely to parallelize checks; avoid unnecessary lock contention.
* Report what actually ran, what passed, and what could not be verified. Distinguish pre-existing failures from failures introduced by the change.
