# ADR-0001: Freeze the Wolframite syntax for self-hosting

- **Status:** Accepted
- **Date:** 2026-12-11
- **Applies to:** the Wolframite source language, compiler-implicit prelude, and the frontend's
  contract with `wfr_std` and `wfr_abi`

## Context

The language now has the declarations, control flow, aggregate ABI, memory-safety checks,
comptime evaluation, module graph, runtime boundary, and frontend-independent IR path needed by
a bootstrap compiler. Earlier design prose still described several alternatives that the
implementation did not select, including stack-allocated closure records, ordinary generic
prelude functions, mutable parameters, and source-level `f16`.

A self-hosting port needs one authoritative contract rather than a growing list of candidate
features. `docs/syntax.md` and `docs/semantics.md` therefore describe the implemented language,
and `compiler/doc_conformance.zig` compiles every marked Wolframite example in those documents
through IR verification and relocatable-object emission. Grammar, IR, pseudocode, and removed
historical syntax use non-Wolframite fences so they cannot be mistaken for accepted source.

## Decision

### 1. Composition prelude

The complete composition roster is `id`, `pipe`, `compose`, `curry`, and `uncurry`. These are
reserved, call-only compiler builtins with operand-driven typing and source-expansion semantics.
They are not first-class fn values, ordinary source generic declarations, or entries in the
ordinary generic instance cache. `curry` and `uncurry` are exactly binary. Their expansions use
ordinary closure records and the hidden-env ABI, with direct calls for statically known targets
and fn-value calls otherwise.

### 2. Runtime prelude and standard-library boundary

The frozen runtime-prelude roster is:

- `print(String)` and `panic(String)`;
- `assert(bool)`, including source-test failure reporting;
- `string_len`, `string_concat`, `string_compare`, and `string_eq`;
- `itoa` and `utoa`.

`Option[T]` and `Result[T, E]` are compiler-implicit generic enums. Their constructors and the
postfix `?` operator use ordinary enum and propagation rules.

The low-level `wfr_std` allocation, memory, region, descriptor-I/O, exit, assertion, panic, and
integer/string symbols documented in `docs/runtime.md` remain available through explicit extern
declarations. They do not imply a general standard library.

Containers, general formatting, filesystem and buffered-I/O abstractions, subprocess control,
networking, archive/JSON support, and similar host facilities are **follow-on library work**.
They are not hidden prerequisites for the frozen grammar. A bootstrap frontend can begin with
fixed arrays, slices, explicit raw-buffer helpers, specialized typed writers, and the runtime
contract; a complete self-hosted `ore` will additionally need the deferred host libraries.

### 3. Comptime builtins and source types

The complete comptime builtin roster is `@typeOf`, `@sizeOf`, `@alignOf`, `@hasField`, `@field`,
and `@assert`. No offset, bit-size, enum-reflection, or additional introspection builtin is
implicitly reserved.

The frozen built-in source types are `void`, `bool`, the fixed-width signed and unsigned
8/16/32/64-bit integers, `usize`, `isize`, `f32`, `f64`, `char`, and `String`, together with the
named, function, reference, array, and slice type constructors. `char` is `u8`; `String` is
`[]u8`. Backend `f16` support does not add a source-level `f16` type.

Comptime execution includes constant blocks, direct ordinary/generic function evaluation,
aggregate construction, static initializers, computed array lengths and match values, and
`comptime if` branch elimination. Runtime-prelude and extern calls, indirect fn-value calls,
runtime-local reads, and closure construction are not comptime values.

### 4. Reserved names and surface stability

Prelude function names, `Option`, and `Result` cannot be redefined or shadowed. Prelude functions
are valid only as calls. User enum declarations retain their own variant meanings before the
implicit `Some`/`None`/`Ok`/`Err` fallback constructors are considered.

The frozen surface includes:

- functions, extern declarations, pure-data structs, tagged enums, tests, globals, and recursive
  module imports with aliases and qualified function/type access;
- `let`/`mut`, definite initialization, explicit `move`, immutable parameters, assignment and
  compound assignment, defer, and expression blocks;
- `if`, `while`, numeric and slice iteration, labeled `break`/`continue`, `match`, `unreachable`,
  `return`, and source tests;
- function values and by-value closures, pipelines, composition builtins, and the hidden-env and
  aggregate calling conventions;
- fixed arrays, slices and `String`, checked indexing/ranges, non-null references, address-of,
  postfix dereference, scoped borrows, typed pointer arithmetic, and storage/region escape checks;
- explicit numeric/enum casts, pointer-width aliases, and unsafe-only pointer interop/bitcasts;
- `unsafe` as the only safety opt-out, region-scoped runtime allocation, and outer placement for
  escaping closure records;
- prelude `Option`/`Result`, `?` propagation in supported function/closure contexts, `panic`, and
  source-located non-exhaustive-match failure.

Notable exclusions are classes/interfaces/method dispatch, lifetime annotations, mutable
parameter syntax, variadic generics and extern varargs, arbitrary-width source integers,
source-level `f16`, integer-to-enum casts, packed/anonymous aggregate syntax, custom region
allocator annotations, module-level closure initializers, and qualified reads/writes of module
globals. Struct initializers write at least one named field and zero-initialize omitted fields;
bare `Type{}` is not an empty initializer.

Changes to these decisions require a new ADR and a deliberate language revision. Implementation
bug fixes and diagnostics improvements that preserve the contract do not.

### 5. Conformance contract

`docs/syntax.md` defines accepted source notation; `docs/semantics.md` defines its meaning and
ABI. `docs/runtime.md` defines runtime symbols, and `docs/wfr_abi.md` defines the serialized IR
and object/symbol boundary.

Every `wfr`, `wfr-body`, and `wfr-imports` example in the syntax and semantics documents is a
compiled conformance input. A documentation change that adds or modifies such an example must
keep that test green. Non-source notation must use a `text` fence, and examples of invalid
removed syntax must not be labeled as accepted Wolframite.

### 6. Self-hosting readiness

The syntax is frozen and the bootstrap compiler port may begin. The recommended order remains a
pure source-to-`wfr_abi` frontend first—lexer, parser, semantic passes, then lowering—while the
existing Tungsten reader, verifier, object emitters, and Ferro linker consume the resulting IR.
No further grammar additions are assumed by that work.

Library and host-integration work may proceed independently. Discovering a missing container,
formatting routine, filesystem call, or other library facility is not by itself a reason to
change the frozen syntax. A genuine expressiveness blocker requires an ADR rather than an ad hoc
language extension.

## Consequences

- The syntax and semantics documents are normative descriptions of current behavior, not a
  target wish list.
- Documentation examples serve as executable compatibility fixtures in addition to the compiler
  unit tests and example programs.
- Closure allocation, prelude behavior, source-type support, and module visibility have one
  consistent description across the specification and self-hosting audit.
- The initial port can proceed without waiting for a general standard library, while the
  follow-on library/host work required for a complete self-hosted toolchain remains explicit.
