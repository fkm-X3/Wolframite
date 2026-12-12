# Self-hosting port notes

Living document for the Wolframite self-hosting port: the Zig toolchain
(frontend `compiler/`, Tungsten backend + Ferro linker `libs/backend/src/`,
wfr_std runtime `libs/std/src/`, and the compile-driving half of ore
`src/ore/`) is being re-implemented in Wolframite itself. This file records
the module map, the cleanup ledger, the parity policy, and the corpus manifest
that every parity gate compares against.

Normative references: `docs/syntax.md` and `docs/semantics.md` (frozen by
ADR-0001, `docs/adr/0001-syntax-freeze.md`), `docs/runtime.md`,
`docs/wfr_abi.md`, and the construct audit `docs/selfhost-checklist.md`. No
syntax changes are permitted; a port-discovered expressiveness blocker
requires an ADR, and a missing library routine gets a module under
`compiler/wfr/lib/`.

The port is a **mirror with cleanup**: the same pipeline and the same
observable behavior as the Zig seed, with deliberately restructured internals.
The Wolframite implementation lives in the tree it replaces — there is no
parallel port tree.

## 1. Port roots and layout

- `compiler/wfr/` — the **wfc program** (the self-hosted compiler binary is
  named `wfc`). One program is one import tree rooted at the entry directory:
  imports resolve to sibling files and subdirectories of the importing file
  (`docs/syntax.md` §4.5 — no parent traversal), so the wfc program is a flat
  module graph rooted at `compiler/wfr/main.wfr`, following the
  `examples/bootstrap/` pattern rather than scattering `.wfr` files across
  `compiler/`'s Zig pass folders. Layout:
  - `main.wfr` — the driver entry (reads the entry source, follows imports,
    runs the passes, drives the backend boundary and linking).
  - pass modules as sibling files: `token.wfr`/`lexer.wfr`, `ast.wfr` plus
    the parser split (`parser.wfr` driver, `parser_decls.wfr`,
    `parser_types.wfr`, `parser_stmts.wfr`, `parser_exprs.wfr`),
    `module_graph.wfr`, `types.wfr`, `resolve.wfr`, `scope.wfr`,
    `check_*.wfr`, `generics.wfr`, `definite_init.wfr`, `move_check.wfr`,
    `comptime_eval.wfr`, `lower*.wfr`, `emit_ir.wfr`, and the backend/linker
    modules `be_*.wfr`.
  - `lib/` — the shared core: containers, text utilities, filesystem wrappers,
    and the one diagnostic model.
- `libs/std/wfr/` — the **wfr_std port**: `std.wfr` (entry), `abi.wfr`,
  `fmt.wfr`, `os.wfr`. Self-contained, because the runtime is the bottom layer
  and shares no source with the toolchain. This directory lives inside the
  `libs/std` submodule (Iron-Based/wfr_std): the files land upstream there and
  the parent repo bumps the pin — the same policy as Tungsten-side work.
- `src/ore/` — ore stays the Zig package manager and delegates compilation to
  the `wfc` binary; the stock `src/main.zig` / `src/root.zig` scaffold is
  deleted at retirement.
- The **Zig seed** keeps its current shape and role (it builds the first
  generation of wfc from source). The restructures below land in the seed as
  folders in the area that owns each monolith: `compiler/parser/` gains the
  grammar-level submodules, `compiler/semantic/check/`, `compiler/codegen/lower/`,
  and `libs/backend/src/` layers into `ir/`, `sim/`, `x86/`, `obj/`, `ferro/`.
  The Tungsten repo remains the reference implementation and the home of the
  `wfr_abi` host shim.

**Boundary rule:** Tungsten talks to the Wolframite frontend through the
`wfr_abi` text contract — never through a Zig package import, never through
the in-process `api.zig` context. The frontend emits deterministic, versioned
`wfr_abi` IR text; the backend consumes it. During the transition the backend
is a Zig static archive reached through the `wfr_abi` host entry points; after
the backend port the same serialized contract is the in-process boundary
between the two Wolframite components.

## 2. Module map (Zig seed → wfc)

The seed-side folders and the wfc-side modules correspond 1:1 through this
map. Rows marked *seed-only* stay in Zig by decision.

### 2.1 Frontend (`compiler/`)

| Zig module | wfc module | Notes |
|---|---|---|
| `lexer/token.zig` | `token.wfr` | packed span `{start, len, line, col}`; payload as a tagged enum; one keyword-lookup function (ordered `string_eq`, no map) |
| `lexer/lexer.zig` | `lexer.wfr` | byte-oriented scanning; one `Diagnostic` model from the first pass |
| `parser/ast.zig` | `ast.wfr` | tagged enums with spans on every node; u32-index handles for cross-references (ledger row 5) |
| `parser/parser.zig` | `parser.wfr` + `parser_decls.wfr`, `parser_types.wfr`, `parser_stmts.wfr`, `parser_exprs.wfr` | one recursive-descent driver; precedence table in exactly one place; one recovery policy (sync-token sets) |
| `semantic/module_graph.zig` | `module_graph.wfr` | import graph, load order, one-load-per-normalized-path |
| `semantic/resolve.zig`, `semantic/scope.zig` | `resolve.wfr`, `scope.wfr` | decl resolution, shadowing, compiler-implicit `Option`/`Result` |
| `semantic/types.zig` | `types.wfr` | type representation; u32-index newtype handles |
| `semantic/typecheck.zig` | `check_expr.wfr`, `check_calls.wfr`, `check_match.wfr`, `check_casts.wfr` | four independent passes over a shared checker context |
| `semantic/generics.zig` | `generics.wfr` | constraints, instance cache |
| `semantic/definite_init.zig` | `definite_init.wfr` | flow analysis |
| `semantic/move_check.zig` | `move_check.wfr` | borrow/mutation, move/use-after-move, escape/region rules |
| comptime evaluation (within the semantic passes) | `comptime_eval.wfr` | constant blocks, function evaluation, builtin roster |
| `codegen/lower.zig` | `lower.wfr`, `lower_fns.wfr`, `lower_flow.wfr`, `lower_calls.wfr`, `lower_aggregates.wfr`, `lower_closures.wfr` | split by feature family |
| `codegen/string.zig` | `emit_ir.wfr` | frontend-side writer producing canonical `wfr_abi` text; shares the one spellings/canonicalization table with printer and reader (ledger row 10) |
| `diagnostics.zig` | `lib/diagnostics.wfr` | the one `Diagnostic` model (code, span, message, notes) shared frontend-wide (ledger row 12) |
| `prelude.zig` | `prelude.wfr` | prelude roster per ADR-0001 |
| `formatter.zig`, `fmt.zig` | — (deferred) | the source formatter port (`wfc fmt`) is dev tooling, deliberately out of scope; the `fmt.zig` alias shim is removed at retirement (ledger row 7) |
| `coverage.zig` | — (seed-only) | coverage instrumentation is diagnostic tooling; stays in the Zig seed |
| `smeltfile.zig`, `link_description.zig` | — (seed-only) | build/link descriptions are ore-side inputs; stay Zig with ore |
| `root.zig` | the import graph rooted at `main.wfr` | Zig package imports as module glue are replaced by the relative-file module graph (ledger row 13); dual exports removed at retirement |

### 2.2 Backend and linker (`libs/backend/src/`)

Seed-side target folders: `ir/` (ir, reader, verify_ir), `sim/`, `x86/`
(codegen, disasm, check_codegen), `obj/` (obj_elf, obj_pe), `ferro/` (ferro*);
`api.zig`/`root.zig` stay at `src/` root.

| Zig module | wfc module | Notes |
|---|---|---|
| `ir.zig` | `be_ir.wfr` | IR model |
| `reader.zig` | `be_reader.wfr` | `wfr_abi` text → IR, line:col diagnostics |
| `verify_ir.zig` | `be_verify.wfr` | verifier |
| `sim.zig` | `be_sim.wfr` | instruction semantics, memory model, trap |
| `codegen.zig` | `be_x86.wfr` | x86-64 instruction encoder |
| `disasm.zig` | `be_disasm.wfr` | disassembler for `wfc disasm` byte-parity |
| `obj_elf.zig`, `obj_pe.zig` | `be_obj_elf.wfr`, `be_obj_pe.wfr` | relocatable object emission |
| `ferro_reader.zig`, `ferro_types.zig` | `be_ferro_reader.wfr`, `be_ferro_types.wfr` | relocatable ELF/COFF reading |
| `ferro.zig`, `ferro_resolver.zig`, `ferro_reloc.zig` | `be_ferro_link.wfr`, `be_ferro_resolver.wfr` | symbol resolution, section merging/layout, `wfr_std_*` runtime symbol resolution |
| `ferro_elf.zig`, `ferro_pe.zig` | `be_ferro_elf.wfr`, `be_ferro_pe.wfr` | ELF/PE executable emission |
| `api.zig`, `root.zig`, `main.zig` | — (seed-only / host shim) | the in-process Zig API is replaced by the `wfr_abi` text boundary (ledger row 9); the host entry-point shim lives upstream in Tungsten |
| `check_codegen.zig`, `closure_tests.zig`, `coverage.zig` | — (seed-only) | checker/test scaffolding; stay in the Zig seed |

### 2.3 Runtime (`libs/std/src/`)

| Zig module | wfc module | Notes |
|---|---|---|
| `std.zig` | `libs/std/wfr/std.wfr` | runtime entry |
| `abi.zig` | `libs/std/wfr/abi.wfr` | `wfr_std_*` extern contract — same symbol names, so `docs/runtime.md` is unchanged |
| `fmt.zig` | `libs/std/wfr/fmt.wfr` | itoa/utoa and text helpers |
| `os.zig` | `libs/std/wfr/os.wfr` | alloc/free, memcpy/memset, regions, descriptor I/O, exit, assert/panic |

### 2.4 ore (`src/ore/`)

Stays Zig. ore keeps packages/manifest/update and delegates compilation to the
`wfc` binary; from the driver-commands step on, `wfc` owns
`build/run/test/disasm/trace` directly. The stock `src/main.zig`/`src/root.zig`
scaffold is deleted at retirement (ledger row 8).

## 3. Cleanup ledger

Each row names the restructure that closes it — the folder layout on the Zig
side, the module split on the wfc side. Rows must be closed (implemented or
re-decided with recorded rationale) before the Zig tree is retired to the
bootstrap seed. Status is **open** for every row at the start of the port.

| # | Zig wart today | Cleanup decision | Seed-side target | Status |
|---|---|---|---|---|
| 1 | `semantic/typecheck.zig` monolith (8,737 lines) | Four independent passes over a shared checker context: expression typing; call + ABI checking; match/pattern + exhaustiveness; cast matrix. wfc mirrors them as sibling `check_*.wfr` modules | `compiler/semantic/check/` | open |
| 2 | `codegen/lower.zig` monolith (6,591 lines) | Split by feature family: fn/module scaffolding, control flow, calls + ABI, aggregates, closures, `?`/defer/regions | `compiler/codegen/lower/` | open |
| 3 | `parser/parser.zig` single file (2,834 lines) | Parser split by grammar level — `decls`, `types`, `stmts`, `exprs` beside the one recursive-descent driver; precedence table in exactly one place; one recovery policy | `compiler/parser/` submodules | open |
| 4 | `libs/backend/src/` flat 20-file directory | Layered folders: `ir/`, `sim/`, `x86/`, `obj/`, `ferro/`; `api.zig`/`root.zig` stay at `src/` root | `libs/backend/src/` layers | open |
| 5 | Enum-backed handle pools (`@backingInt`/`@fromBackingInt` idioms) | Plain u32-index newtype structs with checked constructors | `types`/symbols on both sides | open |
| 6 | Anonymous struct namespaces for helper fns | Module-level free functions or closures | throughout | open |
| 7 | Alias shims: `fmt.zig`, `smelt` alias, dual exports in `root.zig` | One formatter module, explicit names, no re-export chains | at retirement | open |
| 8 | Stock scaffold `src/main.zig` / `src/root.zig` | Deleted at retirement | `src/` | open |
| 9 | Frontend ↔ Tungsten coupled by the in-process Zig `api.zig` | Only `wfr_abi` text crosses the boundary, in both the host-shim and post-port configurations | host shim + backend swap | open |
| 10 | IR builder (`api.zig`) and printer as separate canonicalization paths | One spellings/canonicalization table shared by emitter, printer, and reader; round-trip tests keep them honest | emitter + `be_reader.wfr` | open |
| 11 | Ferro's seven files layered by accident of growth | Explicit layering inside `ferro/`: object reader → resolution → layout → executable emission | `libs/backend/src/ferro/` | open |
| 12 | Diagnostics constructed ad hoc per pass | One `Diagnostic` model (code, span, message, notes) shared frontend-wide from the first ported pass | `lib/diagnostics.wfr` | open |
| 13 | Zig package imports (`@import("Tungsten")`, `"compiler"`) as module glue | The wfc program rooted at `compiler/wfr/` as a relative-file module graph; ore builds the entry | `compiler/wfr/main.wfr` | **closed by this document** (layout established; build wiring lands with the driver) |
| 14 | Per-pass arena discipline implicit | Every pipeline stage owns a region; the driver resets per compilation unit — no global state; audited in the hardening sweep | wfc driver | open |

## 4. Parity policy and harness levels

Differential parity against the Zig seed is the safety net. The seed's outputs
are deterministic (byte-identical IR text and object bytes), so every ported
pass is gated by comparing Wolframite vs Zig over the corpus manifest in §5.

Harness levels (each a snapshot compared byte-for-byte):

- **H1** — token-stream dump
- **H2** — canonical AST dump (deterministic traversal, stable spelling)
- **H3** — accept/reject decisions + diagnostics counts (statement-level)
- **H4** — symbol + mangle-set dump
- **H5** — `.wfir` bytes
- **H6** — object bytes (ELF64/PE/COFF per target)
- **H7** — linked-binary run output

Rules:

1. **Byte parity is the default gate** at every level reached. Nothing is
   "ported" until it is indistinguishable, or the divergence is explicit and
   documented in this file.
2. A deliberate divergence (cleanup may reorder output) must state the
   divergence here; its gate then falls back to documented equivalence
   (behavioral parity of run outputs, reviewed disassembly diff) — never a
   silent diff.
3. **Diagnostics may improve; decisions may not.** Message text and wording are
   free; accept/reject outcomes and error counts/locations at the statement
   level must match the seed unless a behavior is explicitly re-ratified, which
   requires a `docs/semantics.md` update in the same change.
4. **Determinism lock:** double-compiling every corpus input must produce
   byte-identical `.wfir` and objects.
5. The harness accepts a "compiler under test" switch so it points at wfc
   instead of the seed with zero harness rework.
6. `wfr_abi` is a versioned contract: any boundary change — including host
   entry points — updates `docs/wfr_abi.md` and round-trip tests in the same
   change. Target state: the contract ends the port unchanged at v1.
7. Wolframite-side unit tests are source `test` decls run through the test
   command of the toolchain under test.

## 5. Corpus manifest

Every harness input, tagged with the harness levels that apply (§4). The
harness compiles each `.wfr` entry together with its whole import graph.

### 5.1 `examples/*.wfr` — frontend + full pipeline (H1–H7)

All single-file examples are positive programs: they lex, parse, check, lower,
emit IR, verify, emit an object, link, and run — so all carry H1–H7 unless
noted. Multi-file programs list their entry and imported modules.

| Input | Import graph | Levels | Notes |
|---|---|---|---|
| `aggregate_args.wfr` | — | H1–H7 | |
| `aggregate_copies.wfr` | — | H1–H7 | |
| `aggregate_returns.wfr` | — | H1–H7 | |
| `array_bounds.wfr` | — | H1–H7 | traps at runtime; H7 output is the trap message |
| `arrays.wfr` | — | H1–H7 | |
| `casts.wfr` | — | H1–H7 | see also backend fixture `casts.ir` |
| `closures.wfr` | — | H1–H7 | |
| `composition.wfr` | — | H1–H7 | |
| `comptime_branches.wfr` | — | H1–H7 | |
| `comptime_eval.wfr` | — | H1–H7 | |
| `control_flow.wfr` | — | H1–H7 | see also `control_flow.ir` |
| `definite_initialization.wfr` | — | H1–H7 | |
| `enums.wfr` | — | H1–H7 | |
| `error_propagation.wfr` | — | H1–H7 | |
| `externs.wfr` | — | H1–H7 | links `wfr_std_*` externs |
| `functions.wfr` | — | H1–H7 | |
| `generics.wfr` | — | H1–H7 | |
| `globals.wfr` | — | H1–H7 | |
| `hello.wfr` | — | H1–H7 | minimal smoke input |
| `imports.wfr` | `import_math.wfr` → `import_ops.wfr` | H1–H7 | multi-module import chain |
| `interfaces.wfr` | — | H1–H7 | |
| `link_description.wfr` | — | H1–H7 | link-description feature |
| `match.wfr` | — | H1–H7 | |
| `match_panic.wfr` | — | H1–H7 | non-exhaustive match traps at runtime |
| `module_generics.wfr` | `module_generic_ops.wfr`, `module_generic_left.wfr`, `module_generic_right.wfr` | H1–H7 | cross-module generics |
| `moves.wfr` | — | H1–H7 | move/borrow checking |
| `namespaces.wfr` | `namespaces/math.wfr` (→ `namespaces/ops.wfr`), `namespaces/text.wfr` | H1–H7 | subdirectory imports |
| `panic.wfr` | — | H1–H7 | traps at runtime |
| `pipeline.wfr` | — | H1–H7 | composition builtins |
| `pointers.wfr` | — | H1–H7 | |
| `regions.wfr` | — | H1–H7 | see also `regions.ir` |
| `result_errors.wfr` | — | H1–H7 | |
| `runtime.wfr` | — | H1–H7 | runtime contract |
| `separate_objects.wfr` | `separate_left.wfr`, `separate_right.wfr`, `separate_core.wfr`, `separate_util.wfr` | H1–H7 | separate-objects pipeline |
| `slice_bounds.wfr` | — | H1–H7 | traps at runtime |
| `slice_range_bounds.wfr` | — | H1–H7 | traps at runtime |
| `slices.wfr` | — | H1–H7 | see also `slices.ir` |
| `strings.wfr` | — | H1–H7 | |
| `structs.wfr` | — | H1–H7 | |
| `table_switch.wfr` | — | H1–H7 | |
| `unreachable.wfr` | — | H1–H7 | `unreachable` lowers to a trap |
| `unsafe.wfr` | — | H1–H7 | `unsafe` escape hatch |
| `variables.wfr` | — | H1–H7 | |

### 5.2 `examples/bootstrap/` — exercise program

| Input | Levels | Notes |
|---|---|---|
| `examples/bootstrap/main.wfr` | H1–H7 | entry; import graph: `lexer.wfr`, `parser.wfr`, `ast.wfr`, `evaluator.wfr`, `console.wfr`, `errors.wfr` |
| `examples/bootstrap/golden.in` / `golden.out` | H7 | deterministic input and expected run output; H7 compares against `golden.out` byte-for-byte |

### 5.3 Backend and IR fixtures (no frontend levels)

| Input | Levels | Notes |
|---|---|---|
| `examples/casts.ir`, `control_flow.ir`, `regions.ir`, `slices.ir` | H6, H7 | wfr_abi IR text as fixed input: object bytes + linked run output |
| `examples/wfr_abi_hello_linux.wfir` | H6, H7 (target `linux_x86_64`) | frontend-independent ore `.wfir` pipeline |
| `examples/wfr_abi_hello_windows.wfir` | H6, H7 (target `windows_x86_64`) | cross-target object + behavior |

### 5.4 ore-level and doc-conformance inputs

| Input | Levels | Notes |
|---|---|---|
| `examples/smeltfile` | ore-level (outside the compiler harness) | `ore smelt` manifest fixture; covered by ore tests |
| `docs/syntax.md` marked examples (26 `wfr`/`wfr-body`/`wfr-imports` fences) | H1–H7 | extracted by `compiler/doc_conformance.zig` into synthetic corpus files; currently enforced through IR verification + object emission |
| `docs/semantics.md` marked examples (1 `wfr` fence) | H1–H7 | same extraction path |
| `docs/runtime.md` `wfr` fences (5) | not currently wired | present in the doc but not scanned by `compiler/doc_conformance.zig`; decide at harness bring-up whether they join the conformance corpus |

The negative corpus (unterminated strings, bad escapes, invalid bytes,
truncated input, exhaustiveness failures) currently lives in the seed's
compiler test suite; the harness bring-up enumerates those cases into corpus
files tagged H1–H3 (accept/reject parity) so error paths are diffed, not just
success paths.
