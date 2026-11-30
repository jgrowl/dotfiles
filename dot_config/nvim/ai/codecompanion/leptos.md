# Leptos Rules

These rules supplement the active global, general coding, and Rust instructions. Apply them to Leptos UI and associated browser code. Apply storage, SVG, SSR, hydration, and worker guidance only where relevant. More specific repository instructions govern local implementation choices.

## Framework and project compatibility

* Use the repository's resolved Leptos version, enabled features, conventions, and build tools. For Leptos 0.8 projects, use APIs supported by the actual 0.8 release in use.
* Check existing code and version-matched official documentation or dependency source before introducing unfamiliar framework patterns.
* Identify whether the application uses client-side rendering, server-side rendering, hydration, or islands before changing initialization, resources, or browser access.
* Preserve the established rendering mode. Do not assume server functions or server APIs are available in a browser-only application.
* Keep reusable domain logic independent of Leptos signals, component types, and browser APIs where practical.
* Prefer Rust implementations and the project's browser bindings. Keep necessary JavaScript interoperability small and explicit.

## Components and state ownership

* Give components focused responsibilities and props that describe what they render or control.
* Use typed props and domain enums when multiple booleans could express contradictory states.
* Keep temporary interaction state local to its actual owner. Lift state when multiple consumers require coordinated access or a longer lifetime.
* Do not introduce global state solely to avoid reasonable prop passing.
* Group related state when it forms a cohesive concept, while preserving useful reactive granularity.
* Avoid passing large undifferentiated bundles of signals and callbacks through many component layers.
* Use context for dependencies shared by a subtree when it creates clearer ownership. Avoid using context as an unstructured service locator.
* Extract child components for meaningful markup, interaction, ownership, styling, or reuse boundaries.
* Avoid thin wrappers with no semantic or behavioral value, and do not split components solely to reduce line count.
* Keep substantial domain transformations and geometry outside `view!`. Keep reactive bindings near the markup they affect.
* Avoid components that combine substantial loading, state coordination, persistence, and rendering when those responsibilities have stable boundaries.

## Reactive rendering and identity

* Treat component bodies as setup functions, not render functions that rerun whenever state changes. A component can be constructed again if its surrounding view is recreated.
* Keep values that must update inside reactive closures or other supported reactive bindings. Do not accidentally pass an initial snapshot where ongoing reactivity is required.
* Keep conditional rendering reactive when its condition can change.
* Prefer keyed `<For>` rendering with stable, unique domain identifiers when list items can be inserted, removed, or reordered.
* Do not use positional indices as keys when item identity must survive insertion, deletion, or reordering. Do not generate fresh keys on each reevaluation.
* Keep changing fields inside keyed rows reactive; do not assume an unchanged key reruns the row's construction function with replacement data.
* Use ordinary iterators or collected views when list structure is static and keyed reconciliation provides no benefit.
* Preserve focus, selection, expansion, and in-progress edits when updating lists or conditional views.
* Avoid recreating large view subtrees just to update a small reactive attribute or label.

## Signals and derived state

* Maintain one authoritative source for each domain value.
* Prefer a derived closure for inexpensive calculations. Use a memo when caching or change filtering provides a concrete benefit.
* Do not mirror derivable values into writable signals through effects unless synchronization with an external system requires it.
* Model user interactions as explicit state transitions rather than chains of incidental effects.
* Understand which reads establish dependencies and keep subscriptions limited to values the computation actually needs.
* Use untracked reads only to intentionally exclude a dependency, not merely to silence warnings or conceal a reactive cycle.
* Use `.get()` when an owned value is needed. Prefer `.with()` or short-lived read guards when borrowing avoids meaningful cloning.
* Use `.update()` for straightforward in-place changes rather than cloning and replacing an entire collection.
* Release read guards before writing to the same signal. Do not retain reactive guards or borrowed state across `await`.
* Avoid storing multiple synchronized representations of one value. Convert units, formats, and display strings at appropriate boundaries.
* Do not create signals, effects, subscriptions, or resources inside repeatedly evaluated closures unless their ownership, disposal, and recreation are intentional.
* Use signals, stored values, memos, resources, and context according to their reactivity and lifetime requirements.
* Use local reactive storage when browser types require it; do not force browser objects into thread-safe types with unsafe implementations.
* Avoid broad subscriptions to entire collections or application state when a focused dependency is sufficient.

## Reactive lifetime and cleanup

* Distinguish Rust variable lifetime, reactive-owner lifetime, and DOM lifetime; do not assume component boundaries describe every cleanup boundary.
* Arena-allocated signal handles can be `Copy` while their values are disposed with their reactive owner. Copying a handle does not extend its lifetime.
* Place shared state under an owner that lives long enough for all consumers.
* Use reference-counted reactive primitives when their lifetime semantics are needed, not merely to conceal incorrect ownership or missing task cancellation.
* Retain browser listener, timer, observer, subscription, worker, and closure handles for the duration in which they are required.
* Register cleanup at the relevant reactive-owner boundary and release resources when they are replaced or no longer needed.
* Remember that reactive reruns may require cleanup before final view removal.
* Avoid leaking browser closures or resources as a substitute for managing their lifetime.
* Make long-lived callbacks and asynchronous tasks safe when their originating view disappears.

## Effects and browser integration

* Use effects to synchronize reactive state with external systems, not as the default mechanism for pure derivation.
* Keep effect dependencies deliberate, including reads performed by helper functions called inside the effect.
* Avoid effects that register duplicate listeners, observers, or timers on each run.
* Separate DOM measurements from writes when repeated layout work would otherwise cause unnecessary reflow.
* Access DOM nodes only when they are available, using the repository's node-reference and lifecycle conventions.
* Prefer established browser integration helpers when they provide correct ownership and cleanup without duplicating behavior.
* Throttle, debounce, or schedule high-frequency work when the interaction requires it. Preserve timely final updates and flush important pending work where appropriate.
* Avoid persisting large state or recomputing expensive geometry on every pointer event or keystroke without considering workload.

## Async reads and mutations

* Use resources for reactive asynchronous reads and actions or explicit handlers for user-initiated mutations, according to repository conventions.
* Choose `Resource` versus `LocalResource` according to rendering mode, server-to-client serialization, and browser-only or non-Send requirements.
* Make request dependencies explicit. Do not assume reads in every part of an async fetcher establish reactive dependencies.
* Keep mutations out of automatically rerun read paths unless repeated execution is explicitly intended and safe.
* Use the project's suspense, transition, pending, and error-handling patterns where appropriate.
* Distinguish initial loading, empty results, success, refresh with stale data, cancellation, and failure when these states affect the interaction.
* Handle errors explicitly; an empty result must not conceal a failed request or failed storage operation.
* Cancel or supersede outdated work, or reject stale results before committing them. Do not assume every task primitive automatically provides the required policy.
* Prevent late completion from accessing disposed state or overwriting newer user edits.
* Avoid starting duplicate work from multiple reactive paths, and prevent duplicate mutations when the action requires it.
* Provide progress and cancellation for long operations when useful and supported. Make the consequences of partial completion clear.

## Browser and WebAssembly boundaries

* Keep browser-specific types out of reusable domain APIs. Introduce adapters where they create a meaningful boundary, without wrapping every ordinary browser call.
* Convert JavaScript or browser values into validated project-owned values near domain boundaries.
* Do not assume filesystem access, native threads, or server-oriented APIs exist in browser builds.
* Do not block the main thread with substantial parsing, compression, database work, or geometry computation. Async syntax alone does not offload CPU work.
* Use workers, chunked processing, yielding, or asynchronous browser APIs according to workload and implementation cost.
* Treat worker communication as a versioned or typed boundary when message complexity warrants it. Handle startup failure, task failure, and shutdown.
* Detect optional capabilities and handle unsupported browsers, permissions, origin restrictions, and isolation requirements explicitly.
* Account for multiple tabs, storage locks, and exclusive-access constraints when using shared browser resources.
* Do not assume WebAssembly implies a browser; use the project's actual target and capability boundaries.

## SSR and hydration, when used

* Keep server-only and browser-only operations behind the repository's appropriate configuration and lifecycle boundaries.
* Ensure server output and initial client rendering produce compatible DOM structure and initial content.
* Avoid hydration-dependent differences from current time, randomness, browser measurements, locale, or local storage unless initial values or client-only boundaries are deliberately managed.
* Keep generated identifiers stable where hydration requires it and unique within the document.
* Follow framework serialization and resource-loading conventions rather than independently fetching the same initial data on both sides.
* Do not rely on client effects for behavior required during server rendering.
* Keep user-specific reactive state and caches scoped appropriately to the request or authenticated context; do not accidentally share them through process-global state.
* Validate server-function inputs and authorization on the server. Hidden UI and client-side route checks are not authorization boundaries.

## UI primitives and styling

* Reuse suitable project components before creating new general-purpose controls.
* When Rust/UI is adopted by the project, prefer its suitable primitives and existing integration conventions for ordinary application controls.
* Inspect the component implementation available in the repository before assuming a library example or API applies.
* Compose or extend existing primitives when practical. Create custom implementations for requirements that existing primitives cannot reasonably satisfy.
* Do not introduce a second general-purpose UI component system without a concrete need.
* Keep specialized SVG or graphics rendering independent of ordinary control-library internals.
* Reuse established theme tokens, semantic CSS variables, spacing, and interaction patterns.
* Preserve supported dark and light themes. Do not rely on color alone to communicate meaning.
* Prioritize hierarchy, readable labels, spacing, and clear primary actions over decorative containers.
* Keep navigation and state-changing actions distinguishable.

## Layout and forms

* Design narrow layouts intentionally rather than merely compressing desktop panels.
* Prefer flexible dimensions with appropriate constraints. Use fixed dimensions when the interaction or visualization requires them.
* Inspect flex and grid minimum-sizing behavior when content refuses to shrink; do not conceal the problem with indiscriminate clipping.
* Distinguish intended local scrolling from accidental document-level overflow.
* Keep menus, toolbars, dialogs, and important controls usable within their containers.
* Preserve user input through validation and recoverable failures. Avoid resetting fields during unrelated reactive updates.
* Distinguish editable input text from a validated domain value when intermediate states, such as an empty numeric field, must remain editable.
* Use property bindings where appropriate for live form values; do not assume an HTML attribute represents a control's current edited state.
* Associate visible labels, help text, and validation errors with the relevant controls.
* Provide understandable loading, pending, empty, disabled, and error states as applicable.

## Accessibility and interaction

* Use semantic HTML: buttons for actions, links for navigation, and native form controls where suitable.
* Give icon-only controls accessible names and preserve visible focus indicators and logical tab order.
* Preserve keyboard behavior for menus, dialogs, tabs, popovers, and interactive visualizations.
* Manage focus according to the overlay's interaction model; modal dialogs require appropriate focus containment and restoration.
* Support expected dismissal behavior, including Escape where appropriate, without disrupting nested interactions.
* Keep touch targets usable and required functionality available without hover.
* Make disabled controls behaviorally disabled as well as visually distinct.
* Respect reduced-motion preferences for nonessential animation.
* Use ARIA when native semantics are insufficient, and avoid roles that conflict with native behavior.
* Provide accessible descriptions or alternative data representations for visualizations when their meaning is otherwise unavailable.

## SVG, geometry, and interaction

* Separate domain computation, geometry, SVG construction, application controls, and complex interaction handling at meaningful boundaries.
* Keep geometry testable without a browser where practical.
* Distinguish domain coordinates, SVG user coordinates, CSS pixels, and device pixels.
* Make coordinate transforms, angle conventions, orientation, units, and numerical tolerances explicit.
* Convert pointer positions through the relevant SVG transformation; do not assume client coordinates match the `viewBox`.
* Keep drawing and hit testing consistent under zoom, pan, resizing, and nested transforms.
* Handle pointer cancellation and lost pointer capture in drag interactions. Do not leave dragging state stuck after interruption.
* Use meaningful named dimensions and thresholds rather than unexplained geometry constants.
* Handle non-finite values and degenerate geometry before emitting invalid SVG attributes.
* Keep SVG definition IDs, including clipping paths, masks, and gradients, unique across multiple instances and compatible with hydration when applicable.
* Preserve domain meaning when adjusting drawing, labels, clipping, scaling, or collision avoidance.
* Keep interactive hit regions practical without changing the depicted data's meaning.
* Preserve vector output where expected and keep browser controls out of exports unless requested.
* Derive export dimensions deliberately rather than accidentally inheriting the current viewport.

## Browser persistence and imports

* Keep durable domain data separate from transient interaction state and apply the Rust rules for compatibility, validation, migrations, and transactions.
* Use `localStorage` for small preferences or identifiers when synchronous access is acceptable, not as the default store for large structured data.
* Use IndexedDB, SQLite in WebAssembly, OPFS, or the established persistence layer according to actual workload and browser support.
* Surface quota, permission, locking, compatibility, and write failures without silently discarding changes.
* Make save status meaningful; do not report a successful durable save before persistence has confirmed it.
* Account for conflicting edits from other tabs where relevant. Do not overwrite newer data without a defined policy.
* Avoid overlapping autosaves that can commit older snapshots after newer ones.
* Provide export or backup paths when important user-owned data resides in browser storage.
* Keep importer stages and domain validation outside UI code; expose progress, diagnostics, and recovery through the UI.
* Preserve user overrides and provenance during repeated imports according to the domain's import policy.

## Optional features and routing

* Use the project's established capability or feature-visibility model for optional UI.
* Keep related visibility rules centralized rather than scattering checks across unrelated components.
* Ensure direct routes and deep links follow the intended availability policy as well as navigation links.
* Keep authorization separate from presentation and availability checks.
* Preserve route, query, and history behavior when changing navigation or URL-backed state.

## Verification

Apply these checks to affected views and supported configurations, using repository commands. Scale validation to the behavior changed.

* Run the relevant Rust checks and build the application with its actual browser target, features, and build tool.
* Do not assume a native `cargo check` validates browser-only code, or that a successful compile proves UI behavior.
* Verify reactive updates after interaction, not just the initial render.
* For dynamic lists, check insertion, deletion, reordering, and updates to existing items while preserving identity and edits.
* For lifecycle changes, check repeated mount/unmount or conditional view changes for duplicate work, disposed-state access, and leaked resources.
* For asynchronous changes, check pending, success, empty, failure, and relevant stale-response or cancellation behavior.
* For affected layout, check representative wide and narrow widths, supported themes, keyboard interaction, and unintended overflow.
* For forms, check editing, validation, submission, and recovery without losing input.
* For SVG changes, check multiple sizes, labels, clipping, transforms, hit testing, and affected exports.
* For storage and imports, verify representative existing data, failed writes, invalid input, repeated operations, and recovery behavior as relevant.
* For SSR or hydration changes, check the initial server render and browser hydration, including console errors and initial state consistency.
* Use meaningful automated tests for consequential behavior where appropriate; do not add tests that merely mirror implementation details.
* State clearly when browser interaction or visual inspection could not be performed. Report actual checks rather than inferred success.
