# Checklist: routing, dispatch and the hot path

- [ ] Works for HTTP, gRPC and ZMQ (`SelectWorkerInfo`; `ConnectionMode` in `crates/worker/src/worker.rs`; `BackendClient` in `routers/grpc/backend_client.rs`).
- [ ] State is `Send + Sync` (DashMap, atomics; no bare `Mutex` on the hot path); no `.unwrap()` on worker slices.
- [ ] Eligibility via `get_healthy_worker_indices` / `w.is_available()` (health + circuit breaker + overload veto); ring policies use `is_healthy_and_eligible()`.
- [ ] Load-aware policy: `set_load_receiver`, `needs_backend_loads() == true`, `remove_worker`, `reconcile_in_flight`.
- [ ] New dispatch path sheds (`overload::shed_if_all_overloaded`, `shed_if_worker_overloaded`) and marks terminal responses `retry::mark_non_retryable`.
- [ ] Dispatch memory: bodies by value; nothing outlives `RequestLease::release_dispatch()`; sized bodies (`attach_sized_body`, `serialize_json_sized`, `read_worker_body_capped`); no per-token `clone()` in `routers/grpc/regular/streaming.rs`.
- [ ] A tunable on a fielded `PolicyConfig` variant updates every full literal (`routers/factory.rs`, `app_context.rs`, `mesh/wiring.rs`, the test files).
- [ ] Worker data (load, KV events, health, status, metadata) is kept in `crates/worker` and read from it. In gRPC mode workers push KV events and load data on `SubscribeKvEvents`; other data are pulled, such as health checks and metadata (`crates/worker/src/health/manager.rs`, `crates/worker/src/workflow/discover_metadata.rs`). In HTTP mode, everything is pulled, the load by `crates/worker/src/load/monitor.rs`. The change adds no second store of it in the gateway or in Grand Central (map invariant 9).
- [ ] Every read of worker data is O(1), zero tolerance: the reader clones the worker crate's snapshot handle and looks up by key. No read on a request's path scans the worker list or any candidate set (the slice `get_by_model` returns included), repeats a keyed lookup across a candidate set, or copies or rebuilds a table per request; a fact about a set of workers is computed in `crates/worker` when the data change. Code that does so today (`get_healthy_worker_indices` in `model_gateway/src/policies/mod.rs`, the gather of `cache_aware.rs`, Grand Central's conversion of every report into rows in `crates/grand_central/src/engine/records/mod.rs`) does not follow the rule yet: a change neither extends nor copies it.
- [ ] Nothing waits for, gates on, or branches on a missing or late load report: no readiness wait for a first report, no age rule tied to a poll interval, no "no report means overloaded".
- [ ] KV index: chain-index changes stay exact against `ReferenceIndexer` (`crates/kv_index/tests/exactness_chain.rs`); tree changes keep `matched_tenants` populated and a purge path in `remove_tenant_all`.
- [ ] Multimodal: a spec ships its golden test under `crates/multimodal/tests/preprocess/` and its row in the capability matrix (`routers/grpc/multimodal/capability.rs`).

| Anti-pattern | Consequence | Look for |
|---|---|---|
| Tests with only HTTP workers | gRPC/ZMQ regress | all `ConnectionMode::Http` in router tests |
| `RwLock` or `Mutex` on the hot path | contention | locks in policy structs |
| Eligibility re-derived | routes to overload-vetoed workers | `is_healthy() && circuit_breaker_can_execute()` |
| Overload computed per request | extra fleet walk per request | anything but reading `Worker::is_overloaded()` (latched in `crates/worker/src/health/overload.rs`) |
| Request memory held past the lease | memory doubles under load | clones out of `RequestLease` into streaming tasks |
| `create_from_config` arm without `create_by_name` | a worker `policy_hint` silently falls back | `policies/factory.rs` |
| Load-aware policy without `remove_worker` / `reconcile_in_flight` | tallies grow under churn | overrides missing in the policy file |
| A second table of worker loads, health or cache state outside `crates/worker` | two truths that drift; the worker crate's snapshot is bypassed | a new map keyed by worker URL or id holding load or status in `model_gateway/` or `crates/grand_central/` |
| A wait or branch on a missing load report | requests held or workers excluded for a report a gRPC worker already pushes | `first report`, `no report`, report-age checks, readiness gated on a load |
| A scan or an O(n) read of worker data on a request's path | every request pays for the fleet's size; the worker crate's snapshot is bypassed | `get_all()`, `get_workers_filtered`, `get_healthy_worker_indices`, an `iter()` / `filter` / `find` over workers or over the slice `get_by_model` returns, a keyed lookup repeated per candidate, a table or list built per request; a fact about one worker is a key into the worker crate (`get_by_url`, `LoadSnapshot::report`), a fact about a set belongs in its snapshot |
