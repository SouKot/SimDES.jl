# Changelog

All notable changes to `SimDES.jl` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- External-event arena slot reclamation via `SimCore.release_packed_event!` across `sim_loop!`, `step_sim!`, `SerialDESEngine`, `ConservativePDESEngine`, lazy cancellations (`safe_dequeue!`, `safe_dequeue_node!`, `peek_time`, `peek_key`), and `empty!(fel)`.
- Support for `SimCore` `0.3` alongside `0.2` in `[compat]`.

## [v0.2.0]

### Added
- Contiguous `FlatBinaryMinHeap` Future Event List with zero-boxing `schedule_packed!` and total-order `EventKey` scheduling.
- Swappable execution engines (`AbstractDESEngine`, `SerialDESEngine`, multi-threaded `ConservativePDESEngine` with `SubModelPartition`, `SubModelDependencyGraph`, `LockFreeMPSCQueue`, and optional `SimDES.ERS` backend `ErsDESEngine`).
- State-dependent `DynamicPolicyRoute`, multi-port intake modes (`:slot_order`, `:round_robin`, `:longest_queue`, `:highest_fill`), and `apply_hook_commands!`.
- Updated `README.md` Quickstart and `test/test_readme_snippets.jl` CI check.

## [v0.1.0]

### Added
- Initial discrete-event simulation engine with closed-form queueing theory verification ($M/M/1$, $M/M/c$, $M/M/1/K$, $M/D/1$, $M/G/1$, Jackson networks, NHPP, HOL priority, failures, fork-join), Zero-Pressure Accumulation conveyor kinematics, and `SimDESMakieExt`.
