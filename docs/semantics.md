# Wolframite Semantics Specification

The **runtime and type semantics** for the functional-imperative rewrite. This document
is the law for the semantic passes (name resolution, type checking, monomorphization)
and for how the frontend lowers fn values, closures, and generic instances to the
Tungsten IR. It is grounded in `design.md` (philosophy, memory model, anti-goals) and
`docs/syntax.md` (surface grammar). Grammar lives in `docs/syntax.md`; this document
answers *what programs mean* and *how they compile*.

Numbered rules (`R1`, `R2`, …) are normative: an implementation passes if it satisfies
every rule. Each section maps to the compiler layer that owns it.

---

## 1. Terms and target

| Term | Meaning |
|---|---|
| **value** | A runtime value of a first-class type, carried in a stack slot (`alloca`), register, or aggregate field. |
| **fn value** | A first-class function: a pair `(fn_ptr, env_ptr)` (§4). |
| **env / env record** | The captured-by-value storage of a closure (§5). |
| **instance** | The concrete, monomorphized copy of a generic definition for one type-argument list (§7). |
| **slot** | The backend's 8-byte stack cell used by the codegen for a value. |

Implementation targets, per layer:

| Layer | Owns |
|---|---|
| `compiler/semantic/types.zig` | `SemType` union incl. the `function` member and generic `app` representation, `TypePool` |
| `compiler/semantic/scope.zig` | `SymbolKind` (no `class_type`/`interface_type`), fn-name-as-value symbols |
| `compiler/semantic/resolve.zig` | capture-env inference, generic instance registration, fn-value resolution |
| `compiler/semantic/definite_init.zig` | flow-sensitive delayed-binding checks and closure-capture initialization (R46) |
| `compiler/semantic/move_check.zig` | explicit-move availability, partial aggregate moves, and control-flow joins (R64–R64d) |
| `compiler/semantic/typecheck.zig` | typing rules R4–R53, `?` rules R26–R29, constraint eval ordering |
| `libs/backend/src/ir.zig` + `api.zig` | `function_value` IR type, env-placed direct calls, call-through-ptr with env |
| `compiler/codegen/lower.zig` | closure lifting + env record construction, hidden-env-param ABI, `?` branch-to-return, monomorphized function emission |

## 2. Execution & memory model (unchanged)

The memory model of the rewrite is the memory model of today, restated for clarity:

- **M1. No garbage collector, no tracing, no finalizers.** All deallocation is
  deterministic and static.
- **M2. Scoped cleanup is explicit and deterministic.** `defer` expressions run
  last-in-first-out when their scope exits, including during returns and loop control.
  Aggregates have value-copy semantics but no user-defined destructors. Runtime-allocated
  closure, string, and fn-value records are reclaimed by their owning region or retained by
  the runtime; the compiler emits no hidden scope-exit destructor for them.
- **M3. Region-based allocation.** `region name { ... }` (§4.15 of `docs/syntax.md`)
  creates an arena freed at block exit. Allocations go through the region's allocator.
  Regions may nest; an inner region is freed before its enclosing region.
- **M4. Value semantics.** Local bindings are immutable with `let` and mutable with `mut`;
  parameters are always immutable. Passing a value to a fn, `let dst = move src`, and closure
  capture copy or move the value; there is no hidden aliasing or hidden `this`.
- **M5. No vtables, no class layout, no hidden pointer.** There is no
  `[vtable_ptr][ref_count][...]` class preamble anywhere. Structs are plain aggregates
  (§3).
- **M6. Explicit allocation control.** Any heap/arena allocation is visible in source
  (`region` or an explicit extern allocation call) or is a documented compiler rule (closure
  envs and fn-value records, §5.4). Custom region allocator annotations are reserved and
  currently rejected.

`design.md` §1–§3 are the philosophical backing for M1–M6 and are not changed by this
rewrite.

## 3. Data layout semantics

### 3.1 Structs are plain aggregates — R1

A `struct` is a bundle of fields, packed in **declaration order**, each field aligned to
its natural alignment; the struct's alignment is the maximum of its field alignments and
its size is the smallest multiple of that alignment that fits all fields (x86-64 layout
rules). No vtable pointer, no reference count, no hidden fields. Consequence for the
lowerer: struct field access is a static byte offset exactly as the current
`structFieldOffset` already computes — only the `class_*` preamble variants are removed.

### 3.2 Enums are tagged unions — R2

`enum E { V0(T0…) V1 … }` lowers to an **inline tag + inline payload** record
(no indirection):

```text
offset 0                    tag (u8, or u16/u32 if > 256 variants — see below)
offset align(payload)        payload union sized to the largest variant
```

- The tag is the variant index (`0..n-1`) in declaration order.
- The payload is the flat union of variant payload tuples, laid out with the same
  alignment rules as structs; a zero-field variant (`None`) contributes nothing.
- Tag width is `u8` when `n <= 256`, else the smallest `{u8,u16,u32}` that holds `n-1`.
- R2a. An instance of a generic enum (`Option[i32]`, `Result[String, i32]`) has the same
  layout rule with the substituted payload types.
- R2b. `@sizeOf(E)` returns the record size; `@field`/pattern access on a payload goes
  through the payload union offset. Match lowering compares the tag (§8).

This matches the current `enumPayloadOffset`/`enumSizeFor` helpers; the rewrite keeps them
unchanged.

### 3.3 The fn value record — R3

A **fn value** is a 16-byte record in the codegen slot model:

```text
offset 0    fn_ptr   (u64 — address of the lifted callee)
offset 8    env_ptr  (u64 — address of the capture record, or 0)
```

- `@sizeOf(fn(...) -> R)` is 16; alignment is 8.
- **R3a.** A fn value with no captures carries `env_ptr = 0` (null) and still obeys the
  uniform calling convention (§6.2) — the callee simply ignores its env slot.
- **R3b.** There is no third word and no method/type table. Equal fn values are equal on
  both words: `f1 == f2` iff `f1.fn_ptr == f2.fn_ptr and f1.env_ptr == f2.env_ptr`.
  Fn values are not ordered and are not matchable patterns.

The IR represents this as a dedicated type (§6.4). The key consequence: a fn value can be
stored in a struct field, an array, a region, or another closure's env — it is just a
16-byte aggregate.

### 3.4 Aggregate copies and zero initialization — R54

Aggregate initialization, assignment, argument passing, and returns have value semantics:
the destination owns storage independent of the source aggregate. Reference types remain
the explicit exception; copying a reference copies its address, not its pointee. Copying a
slice or String likewise copies its descriptor while preserving the referenced element or
byte storage.

- **R54a.** Aggregates of at most 16 bytes are copied with direct slot loads and stores.
  Larger aggregates are copied by one `wfr_std_memcpy(dst, src, size)` extern call whose
  length is the aggregate's full byte size. The source and destination do not overlap.
- **R54b.** Zero initialization follows the same boundary: at most 16 bytes uses direct
  zero stores, while larger storage uses one `wfr_std_memset(dst, 0, size)` extern call.
  This applies to omitted struct fields and compiler-required zeroed aggregate storage.
- **R54c.** A by-value aggregate parameter has storage independent of the caller's value.
  Small aggregates are reconstructed in callee-owned storage, while large aggregates are
  copied by the caller before their address is passed (R56). Neither strategy bypasses
  bounds, mutability, borrow, escape, or initialization checks.

### 3.5 Aggregate return ABI — R55

- **R55 (large aggregate returns).** An internal function returning an aggregate larger
  than 16 bytes takes a hidden return-slot pointer to caller-allocated storage of the
  aggregate's full size. Under R14, the env pointer is parameter 0 and the return slot is
  parameter 1; `main`, which has no env parameter, uses parameter 0. Every return copies
  the value into this slot and returns the slot address. Direct, generic, lifted, and
  fn-value call sites all use this layout, with the slot preceding visible arguments after
  the implicit or explicit env argument.
- **R55a (small aggregate returns).** Aggregates of at most 16 bytes do not take a hidden
  return slot. Their pointer-shaped result is copied immediately into caller-owned storage
  after the call, before another call can reuse the callee's frame. Thus every aggregate
  call result has value semantics and remains valid independently of its producing frame.
- **R55b (extern limitation).** Extern calls retain their scalar or pointer return ABI and
  do not participate in R55's hidden-slot protocol. Large aggregate returns are an internal
  Wolframite ABI feature only.

### 3.6 Aggregate argument ABI — R56

Internal calls classify each visible aggregate argument independently. The hidden env and
return-slot arguments (R14/R55) retain their positions before the expanded visible list.

- **R56 (eight-byte classes).** An aggregate of at most 16 bytes is passed as one eight-byte
  argument per eight bytes of storage: one argument for at most 8 bytes and two arguments
  for 9–16 bytes. Each argument occupies the next integer register or stack slot under the
  target convention. The callee stores those words into its own aggregate storage before
  the body reads the parameter.
- **R56a (large aggregates).** An aggregate larger than 16 bytes occupies one pointer
  argument. The caller first makes a full, independent copy and passes its address; the
  callee uses that caller-owned argument copy directly and does not make another entry
  copy. This preserves by-value mutation semantics without putting the aggregate in
  registers.
- **R56b (uniform internal calls).** Direct, generic, lifted, composed, and fn-value calls
  all use the same classification. Slice descriptors and fn-value records are exactly two
  eight-byte arguments; fixed-size arrays, Strings, structs, and enums follow their actual
  aggregate size class. Extern calls are unchanged and continue to use the runtime's C ABI,
  including pointer-shaped String and slice descriptors where that contract requires them.
- **R56c (target marshalling).** After lowering to eight-byte arguments, SysV assigns
  RDI, RSI, RDX, RCX, R8, and R9 before using stack slots. Win64 assigns RCX, RDX, R8,
  and R9, reserves its required shadow space, and then uses stack slots. Function entry
  spills and call-site setup use the same expanded parameter list on both paths.

## 4. Functions and function values

### 4.1 The semantic fn type — R4

The semantic type of a function is described by the `function` member of `SemType`
(already present):

```text
function_type := { param_types: []TypeIdx, return_type: TypeIdx }
```

`fn(A, B) -> R` in `docs/syntax.md` §4.10 compiles to exactly this shape. Two fn types are
equal iff param lists and return types are pairwise equal (structural equality, as the
current `semTypesEqual` already implements).

**R4a.** The *captured set* of a closure is **not** part of its `function_type`. Two
closures with the same visible signature are the same type even when they capture
different variables. The env schema is per-closure-instance lowering metadata (§5.2),
never part of the type identity.

**R4b.** `fn_type_literal` in **type position** (`x: fn(i32) -> i32`, `Vec[fn(i32)->i32]`,
return annotations) denotes the `function_type`. In **expression position** it denotes the
same fn type value at comptime (a type constant usable in `@typeOf`, generic argument
lists, and annotations); it is **not** a constructible runtime function. Opaque uses in
runtime expression position are a type error ("fn type literal is a type, not a value;
use a closure or a fn name").

### 4.2 Fn-name-as-value — R5

A top-level `fn` symbol used in value position coerces to a fn value of its signature
type: `apply(add, 2, 3)` passes `add` as a `fn(i32, i32) -> i32` value (§4.10 of
`docs/syntax.md`). Rules:

- **R5a.** Any non-generic `fn` may be referenced as a value; the reference has type
  `function_type` built from its declared params and return type.
- **R5b.** A *generic* fn name may only be referenced as a value **after** instantiation
  (`curry(first[i32])`); a bare generic fn name in value position is an error ("generic
  fn requires type arguments"). (Instantiation: §7.)
- **R5c.** `main` may not be referenced as a value (§6.3).

### 4.3 Name resolution consequences — R6

The resolver keeps `function` symbols in value scope (a `fn` name resolves like a
comptime-bound value whose type is its signature). This requires removing the
`class_type`/`interface_type` symbol kinds and `Self` handling from `scope.zig`
(`SymbolKind` becomes: `local`, `param`, `function`, `struct_type`, `enum_type`,
`generic_param`, `module`).

- **R6a.** There is no overloading: at most one `fn` per name per module. Generic
  specialization (different concrete bodies for different `T`) is expressed by
  comptime branching inside one generic fn (§7.5), never by duplicate names.
- **R6b.** A `fn` name and a `struct`/`enum` name share the module namespace; the
  resolver rejects redefinition as today.

## 5. Closures

### 5.1 Capture set inference — R7

For a closure literal `|p1, ..., pn| body`:

- **R7a.** The **capture set** is the set of identifiers used free in `body` (not bound by
  the closure's own params, an inner block, a nested closure's params, a `let`, a
  match-arm pattern, or loop variables).
- **R7b.** Capture order is **source order of first appearance** in `body`, with each
  captured name appearing once (dedup). This fixes the env record layout deterministically
  (R8), which keeps IR output and tests stable.
- **R7c.** Free identifiers that are module-level functions, struct/enum type names, or
  enum variants are **not** captured (they resolve to static entities).
- **R7d.** Free names resolved to `generic_param` (`T`) are captured like values — the
  capture type is the substituted concrete type after monomorphization (§7.5).

### 5.2 Env record — R8

The capture set `{c0, c1, ..., ck}` compiles to a record type private to the lowering:

```text
env_type := struct { c0: T0,   // types from the environment at the literal's site
                     c1: T1,
                     ...
                     ck: Tk }
```

- **R8a.** Layout obeys R1 (declaration order, natural alignment).
- **R8b.** A closure with empty capture set compiles with a zero-size/none env; its
  fn value carries `env_ptr = 0` (R3a).
- **R8c.** Captures are **by value at creation**: the record is materialized (copied)
  when the closure literal evaluates. Its storage lifetime follows R12 rather than a hidden
  per-capture destructor.
- **R8d.** The lifted body copies each capture from the env into a fresh local slot. A capture
  of a `mut` binding may be assigned through that local copy; assigning a capture of an
  immutable `let` binding or a parameter is rejected. In every case the write never aliases
  the outer binding: there is **no shared-reference capture** and no hidden mutable state
  leaks outward.

### 5.3 Nested closures — R9

A closure inside a closure captures, by value, whatever its own body uses free —
including params and captures of the enclosing closure, which are ordinary values:

```wfr
fn makeOuter(x: i32) -> fn(i32) -> fn(i32) -> i32 {
    let outer = |ignored: i32| {
        let inner = |y| x + y   // inner env: { x }
        return inner
    }
    return outer
}
```

- **R9a.** Because every capture is a by-value copy, an inner closure never needs a
  pointer chain into an outer env. Its env is self-contained (§6.1).
- **R9b.** Capturing a closure value (a `let f = |...|...; |x| f(x)`) captures the whole
  fn-value record (fn_ptr + env_ptr) by value (R3).

### 5.4 Env placement and the escape rule — R10

Closure envs and fn-value records are addressable runtime allocations, not stack records.
Their placement follows the dynamic region stack and the storage-escape analysis:

| Case | Placement |
|---|---|
| Ordinary closure/fn-value construction | Runtime allocation in the innermost active `region`, or non-region runtime-owned storage when no region is active |
| A closure/fn value returned or assigned into longer-lived storage while regions are active | **Outer placement** under R65b, skipping every active region whose reset could invalidate the value |

- **R10a.** *Ordinary placement.* Record construction uses the runtime allocator; the IR
  `malloc` operation routes to the same active allocation scope as explicit `wfr_std_alloc`.
  Captures are copied into the env at the literal's site, and the lifted body copies them into
  fresh local slots when called.
- **R10b.** *Escape detection.* Returning a closure/fn record or assigning it into a
  longer-lived local or aggregate marks every literal that can produce the value for outer
  placement. Captured local addresses, region-derived values, global/unknown-lifetime writes,
  and other unsafe escapes remain errors under R44/R65; outer placement never extends a
  capture's own lifetime.
- **R10c.** *Module-level closures.* Closure literals are runtime allocations and are not
  comptime values, so they cannot initialize module-level bindings. A module can instead
  export an ordinary function name or a function that returns a closure.
- **R10d.** *Cost.* Construction performs the documented runtime record allocations and
  per-capture copies. Statically known call targets can still use direct calls; eliminating
  indirect dispatch does not imply stack allocation or allocation-free closure construction.

### 5.5 Closure typing — R11

A closure `|p1: A, ..., pn: B| body` with captured set `{c0..ck}` has:

```text
function_type { param_types = [A..B], return_type = typeof(body) }
env schema       = [c0..ck]             (lowering metadata, not type identity)
```

- **R11a.** If a closure's param at a *use* site is expected as `fn(p1: A, ..., pn: B) -> R`,
  the closure must have the same param count and pairwise-unifiable param types, and its
  body type must unify with `R`. This is the closure→`fn(...)` coercion from
  `docs/syntax.md` §4.11: it is an ordinary assignment, not a cast.
- **R11b.** A closure with inferred params (`|x| x + 1`) is typed against the expected
  `function_type` when the context fixes it (let annotation, param type, return type).
  Without an expected type, the param types are inferred from the body ("unification
  only", §7.6). Without an expected type and with an ununifiable body, the closure is an
  error ("cannot infer parameter type of closure"); it never defaults.
- **R11c.** Closure bodies are typed exactly like fn bodies: the same `?` rules (§8)
  and immutable parameters apply. There is no `mut` parameter syntax; mutation uses a local
  `mut` binding or an `&mut` pointee.

### 5.6 Env lifecycle — R12

- **R12a.** Ordinary env/fn records live until their active region resets. Outside every
  region they remain runtime-owned; no hidden scope-exit free or per-capture destructor is
  emitted.
- **R12b.** Region-owned records are released together by the region's block exit (M3), and
  every use that could outlive that reset follows the R65 escape rules.
- **R12c.** R65b outer-placed records live in the nearest destination region outside the
  skipped active levels, or in non-region runtime-owned storage when no such region exists.
  A returned closure therefore cannot point into an arena that was reset on return.
- **R12d.** Pending `defer` expressions run before each region reset (R63a/R65a). They are
  the source-visible cleanup mechanism; there is no additional hidden env drop to order.

## 6. Calling convention and IR lowering

### 6.1 Lifting — R13

Every closure literal lowers to:

1. a private **lifted fn** — a module-level function whose body is the closure body with
   every free captured name replaced by `env.field` accesses;
2. an **env construction** at the literal's site — the by-value record built and placed
   per R10;
3. a **fn value** — the pair `(lifted_fn, env_ptr)` stored in the result slot.

Name of the lifted fn: `__closure_{fn}_{n}` inside the lowering namespace (`fn` = the
enclosing function's name, `n` = monotonic per-module counter). Names are internal and
never user-resolvable (R6 namespace rules still allow any identifier with `__`
prefix — the mangling rules in §7.4 reserve `__` for the compiler).

### 6.2 Uniform hidden-env-parameter ABI — R14

Every function lowered by the Wolframite frontend — declared `fn`, lifted closure, and
compiler-generated prelude/instance functions — has a **leading hidden env parameter**:

```text
fn f(env: &Env_f, p0: T0, ..., pn: Tn) -> R
```

- **R14a.** At a **direct named call** `f(a0, ..., an)`, the env argument is `null`
  (`buildCall` with a null env constant as the first operand). Non-capturing functions
  never read it. Captured access in a lifted closure reads `env` (its first param)
  through static offsets.
- **R14b.** At an **fn-value call** `fval(args)`, the env argument is `fval.env_ptr`
  (§3.3, §6.4). Because *all* callees have the env-first hole, the callee's own code knows its
  env layout; the caller never needs it. This is what makes `fn(T)->U` safe as a
  first-class type without type erasure or a vtable: the env pointer is opaque at call
  sites (it is just argument 0) and meaningful only inside the lifted callee.
- **R14c.** Call sites and callees are in the same compilation graph and toolchain, so
  this is an internal ABI; nothing else observes it. Direct calls may cross module
  boundaries without changing the hidden-env convention.

**Consequence (no thunks).** A plain `fn` referenced as a value uses its own address as
`fn_ptr`; there is no wrapper function and no thunk. A non-capturing closure's lifted fn
takes an env it never reads. Method A — uniform env-first — is selected over
per-value wrappers because it removes thunk machinery entirely and makes direct calls cost
a single null-env operand.

### 6.3 `main` — R15

`fn main()` is exempt from R14: it is emitted with no hidden env param and standard
`main(argc, argv)` entry semantics. Direct calls to `main` from within the program pass
a null env (the callee ignores it); referencing `main` as a value is an error (R5c).

### 6.4 IR types and ops — R16

The backend gains the value model needed by §3.3/§6.2:

- **R16a.** New IR type `function_value` in the `IrType` union (alongside the existing
  `int/float/pointer/function`): a 16-byte `{ fn_ptr: ptr, env_ptr: ptr }` record with
  natural alignment 8.
- **R16b.** New builder `buildFnValue(ret_type, fn_ptr: Value, env_ptr: Value) -> Value`
  that materializes the record into a slot (allocate 16 bytes, `store` both words).
- **R16c.** `call_ptr` (already present in `ir.zig`/`codegen.zig`) is re-specified: its
  callee operand is a value of type `function_value`; codegen loads `fn_ptr` from slot+0,
  loads `env_ptr` from slot+8, **passes env_ptr as argument 0**, then `call rn` with the
  visible args shifted by one slot. (Today `call_ptr` treats `ops[0]` as a bare address;
  the rewrite changes it to the pair.)
- **R16d.** Loads/stores/blocks handle `function_value` as a 16-byte aggregate; a fn
  value inside a struct field or env record is just bytes at a static offset.
- **R16e.** The fn-value **fast path**: when a call goes through a fn value whose
  `fn_ptr` is statically known (a composition-prelude expansion, `compose` of known fns, or a
  closure lift), the lowerer emits a direct `buildCall` to that target with the known env —
  no `call_ptr` at all (§7.5, §9). This is the "direct function calls" zero-cost target
  of `design.md` §2.

### 6.5 Direct-call cleanup — R17

With R14, the lowerer's call emission is uniform:

- named fn → `buildCall(f, [null_env, args...])`
- fn value → `call_ptr` with env as hidden arg 0 (or the R16e fast path)
- lifted closure (direct, monomorphization-known) → `buildCall(lifted, [env, args...])`
- `extern`/C functions → `buildExternCall` unchanged (no env slot; C ABI)
- vtable/`fn_array` globals and `lowerIfaceMethodCall` are deleted; `GlobalKind.fn_array`
  is removed from the backend global model (R18).

**R18.** No `fn_array` globals, no vtable globals, no `GlobalKind.fn_array`, and no class
preamble exist. Global data consists of string literals, user-written R51 module globals, and
compiler-generated static records; runtime closure/fn records follow R10 rather than becoming
implicit module-global closure values.

## 7. Comptime generics and monomorphization

### 7.1 The generic model — R19

- **R19a.** Generics are **comptime-only**. All polymorphism is resolved by the compiler;
  no runtime type information exists. Generic defs (fn, struct, enum) are templates.
- **R19b.** A generic param `T` has **no bounds** declared in type position (no
  `T: Bound` syntax; `docs/syntax.md` §5 maps `interface` to comptime predicates).
  Constraints are *checked by comptime code inside the body* (§7.5).
- **R19c.** A generic application is `Name[Arg0, ..., Argk]` in type position
  (`Option[i32]`, `Pair[i32, f64]`, `Vec[fn(i32) -> i32]`) with **all** args supplied;
  there are no default type args and no partial application at comptime (composing
  `curry`/`compose` on *values* gives function-level partial application; type-level
  partial application is out of scope).
- **R19d.** Generic params have the existing `generic_param` semantic type; every use of
  `T` in a generic fn or struct is a `generic_param` TypeIdx that substitution rewrites
  per instance.

### 7.2 Instance identity — R20

For a generic declaration `D[P0..Pk]` and concrete args `A0..Ak`:

- An **instance** is `(decl_node, [A0..Ak])`.
- **R20a.** Instance identity is by **def-eq** of the arg types (structural equality as in
  §4.1): two syntactically different sites naming the same `struct`/`enum` instance are
  one type.
- **R20b.** The type layer adds a memoized **application cache**: `map<(decl_node, arg
  hash) -> TypeIdx>` so `Option[i32]` used a hundred times creates one `enum_type`
  TypeIdx. The cache is the only place instance types are created.
- **R20c.** Generic structs/enums instantiate to the same plain aggregate/tagged-union
  layouts as §3 with substituted field/variant types.

### 7.3 Instantiation rules — R21

The compiler maintains one **generic table** and **instantiation cache** per module
graph, keyed by `(decl_node, concrete args)` and holding the monomorphized instance
symbol. Declaration nodes are unique in the graph's shared AST arena, and every generic
body is checked in its defining module's source and root scope. Instantiation is **lazy
and driven by use**:

1. A use site that resolves to a generic fn/struct/enum registers a **pending
   instantiation** on first encounter and checks the cache first.
2. **Substitution.** The compiler builds `{P_i → A_i}`, *clones* the decl body, and
   rewrites every `generic_param` occurrence (in type positions, expressions, and nested
   `Name[T]` applications) to the concrete `A_i`. Name resolution and type checking then
   run **on the clone** in a fresh scope, exactly like ordinary code.
3. **Constraint evaluation and specialization** run during step 2's type checking
   (§7.5).
4. The finished instance is added to the cache and lowered (fn instances emit a
   mangled function; struct/enum instances emit a TypeIdx only).
- **R21a.** *Recursion is safe.* If the body of `D[A0..Ak]` uses `D[B0..Bk]`, that use
  looks up the cache; a cycle resolves to the instance already being built (self-recursion
  through the cache, not infinite cloning). Structural recursion (`List[int64]` whose
  body contains `List[int64]`) terminates because the cache key is a finite type tuple.
- **R21b.** *Blow-up guard.* Identical `(decl_node, args)` keys always map to the one
  cached instance (R20b/R21 step 4). There is no exponential re-instantiation.

### 7.4 Name mangling for instances — R22

Instance function names are compiler-internal and deterministic:

```text
<base>__<mangled args...>
```

| Arg type | Mangle |
|---|---|
| `i8..i64`, `u8..u64`, `f32`, `f64` | the spelled name, e.g. `i32`, `f64` |
| `bool` | `b` |
| `String` / `[]u8` | `sl_u8` |
| `&T` / `&mut T` | `pt_<T>` / `pm_<T>` |
| fn type | `fn_<ret>__<arg1>_<arg2>...` |
| struct/enum instance | `m<source-module>_<name>_<mangled args>` |
| closure type (only inside instances) | `cl_<n>` |

Examples: `first[i32]` → `first__i32`; `Pair[i32, f64]` in source module 0 uses
`m0_Pair_i32_f64` as a type-argument fragment; `map[fn(i32) -> i32]` →
`map__fn_i32__i32`. The source-module fragment distinguishes same-named nominal types
from different files. An emitted instance function also carries its defining module's
R62b symbol prefix, so same-named generic declarations cannot collide. Instance
*identity* never depends on the label — the type-arg-keyed cache (§7.2) is authoritative.
All instances live in the compiler's internal namespace; users never write them.

### 7.5 Constraints and specialization — R23

A generic param is constrained **by the comptime code that mentions it**.

- **R23a.** The comptime builtin roster is final (ADR-0001 §3) — exactly six builtins,
  and each evaluates to a comptime value once its args are concrete:
  - `@typeOf(x)` — the type of `x`;
  - `@sizeOf(T)` — `u64` byte size of `T` per §3;
  - `@alignOf(T)` — `u64` natural alignment of `T` per §3;
  - `@hasField(T, "name")` — `bool`: true iff `T` is a non-generic-or-instantiated
    struct with that field;
  - `@field(x, "name")` — dynamic-access field value (comptime when `x` is comptime);
  - `@assert(cond [, "msg"])` — comptime-only; a false condition is a compile error
    (the comptime failure primitive). Nothing beyond these six exists; `@offsetOf`,
    `@bitSizeOf`, and enum introspection are deliberately deferred (ADR-0001 §3).
- **R23b.** During instantiation, a `comptime` expression containing substituted `T`
  is evaluated; a **false** expected condition (e.g. a `comptime if` guard that must
  hold, an explicit `@assert(false, "…")`) produces a compile error naming the
  constraint: "generic constraint not satisfied: T = i32 does not satisfy
  @hasField(T, \"name\")". Type checking of the instantiated clone then stops at that
  use.
- **R23c.** **Specialization** is `comptime if` over substituted types inside the generic
  body: `comptime if @hasField(T, "len") { ... } else { ... }` picks one branch per `T`.
  The condition must evaluate to a known `bool`. Both branches are parsed, but only the
  selected branch is type-checked, analyzed for initialization and moves, and lowered.
  The dead branch emits no runtime code and need not be valid for the substituted type.
  Outside generics, the same rule selects one branch for the current compilation.
- **R23d.** The `interface Speakable → comptime-generic constraint` mapping of
  `docs/syntax.md` §5 is realized *only* through R23 (there is no `satisfiesInterface`
  machinery left): a generic `fn greet[T](p: T) -> String` constrains `T` by
  `comptime @hasField(T, ...)` tests or by calling free `speak(...)` whose resolution is
  attempted after substitution. Because overloading is absent (R6a), per-`T`
  dispatch is written as comptime branching, not as multiple `speak` definitions.
- **R66 (comptime constant evaluation).** A `comptime` block is interpreted over the AST
  in fresh lexical value scopes. Its value is its trailing expression, or unit when no
  such expression exists. The evaluator supports boolean, integer, float, character, and
  string literals; unary and binary arithmetic, bitwise operations, and comparisons;
  short-circuit logic and numeric casts; `let`/`mut`, assignment and compound assignment;
  `if` and `while` (including unlabeled `break`/`continue`); array and struct construction;
  and field and checked index access. Arrays and structs are values: binding or reading one
  does not alias the binding's storage. Omitted struct fields use the same zero-value
  initialization as runtime struct literals when that value is representable at comptime.
- **R66a (evaluation boundary and uses).** A comptime block reads only its own bindings and
  comptime globals, never runtime locals. Address-of and other runtime-only operations have no
  comptime value. Direct calls to ordinary functions follow R66b; extern functions, runtime
  prelude functions, and indirect fn-value calls are not comptime-evaluable. Scalar and
  aggregate results may initialize module globals and may be materialized as local constants;
  integer results may be array lengths and integer match-arm values. A comptime-only statement
  emits no runtime code. Non-constant results, invalid conditions, out-of-bounds accesses,
  division by zero, global dependency cycles, and evaluation beyond 100,000 interpreter steps
  are compile errors with source locations. `@assert` uses the same evaluator, so a false
  condition rejects the compilation and its optional message is preserved.
- **R66b (comptime function evaluation).** A direct call to an ordinary, non-extern function is
  interpreted by the same evaluator. Arguments evaluate once, left to right, in the caller. The
  callee then executes in a fresh lexical frame containing only its parameters, local bindings,
  and visible comptime globals; caller locals are never captured. `return` exits that frame and
  propagates through nested blocks, branches, and loops. A non-void comptime call whose body
  completes without returning is a compile error. Generic calls execute the cached,
  monomorphized clone after type-argument substitution and constraint checking, so recursive
  instances and results used by enclosing generic computations follow R19–R25. Function
  recursion is limited to 256 nested calls in addition to the shared 100,000-step budget;
  exceeding either limit is a source diagnostic. Cross-module calls execute with the callee's
  defining module scope and source locations.

### 7.6 Type-argument inference — R24

At a generic **call** `f(args)` with generic fn `f[P0..Pk](...)`:

- **R24a.** Each `P_i` that occurs in a parameter type is unified **from the
  corresponding argument type** (one-directional: argument → parameter). Equal
  occurrences unify to one type; conflicts are an error.
- **R24b.** A `P_i` that occurs *only* in the return type is **not** inferable and must be
  spelled: `empty[i32]()`. Inference never looks at the expected result type (no
  bidirectional inference).
- **R24c.** Inference produces concrete types only; it never leaves a pending `P_i` open.

### 7.7 Generic structs and enums — R25

`struct Pair[A, B] { first: A, second: B }` and `enum Option[T] { Some(T) None }`
instantiate per R20–R21: a use site `Pair[i32, f64]{ .first = 1, .second = 2.0 }`
(§4.9 of `docs/syntax.md`) applies the instance and types fields after substitution.
Struct init may omit `[args]` when they are recoverable from the provided field values and
the field types mention exactly the generic params (one-way unification, R24). Field order is
free and unknown fields are errors. Omitted fields receive R54b zero initialization, provided
the generic arguments remain inferable; comptime construction additionally requires each
omitted field's zero value to be representable at comptime. The current surface initializer
writes at least one field rather than accepting bare `Type{}`.

## 8. Error propagation `?`

### 8.1 What `?` applies to — R26

`x?` (`docs/syntax.md` §4.13) is legal when the type of `x` is an instantiated enum with
**exactly two variants** where one variant has exactly one payload field:

- the single-payload variant is the **success** variant; its payload type `T` is the type
  of `x?`;
- the other variant is the **error** variant; its payload is 0 or 1 fields, and when 1
  field, that payload type `E` is the *error type*.

`Result[T, E]` (`Ok(T)`/`Err(E)`) and `Option[T]` (`Some(T)`/`None`) satisfy this by
shape; any other two-variant enum with the same shape also supports `?` (there is no
hard-coded `Result`/`Option` — shape decides). A three-or-more variant enum or a
two-variant enum with payloads on both variants is rejected with
"`?` needs a one-payload success variant and an error variant".

### 8.2 Type rules — R27

`x?` in a function (or closure) body with enclosing return type `R`:

- **R27a.** Let `D` be the enum declaration of `x`'s type, `T` its success payload, `E`
  its error payload. The enclosing return type `R` must either be `void` or an instance of
  the **same enum declaration `D`** (`R = D[...]`). A non-`D`, non-`void` return is an
  error ("`?` requires the enclosing function to return the same Result/Option type or
  void"). There is **no cross-enum and no `From`-style coercion** in the base rule;
  mismatched error payloads are user-checked at the point where the propagated value is
  used. Propagation outside a function or closure is an error.
- **R27b.** When `R = D[T', E']`:
  - `x?` evaluates to the success payload of type `T`.
  - on the error variant it evaluates to `return` of `D[T', E']` constructed from the
    *error* payload; the error payload type of the operand and of `R` must be equal
    (`E == E'`) for the return expression to type-check — otherwise the construction
    errors at this point (the `Ok`/`Some` payloads `T`/`T'` are not involved).
- **R27c.** For `Option` (zero-field error variant), `x?` propagates the `None` variant
  of `R`; no payload equality is required.
- **R27d.** `?` has postfix / tightest binding (§4.8 of `docs/syntax.md`): `f()?.g()?`
  parses left-to-right; each `?` applies to its own primary.
- **R27e.** When `R = void`, `x?` still evaluates to `T` on success. On the error variant
  it discards the error value and performs an early `return` with no value. This is an
  early unit return, not an implicit conversion of `Err`/`None` into a return value.

### 8.3 Lowering — R28

`x?` lowers to a **branch-to-return** (no helper, no exception runtime):

```text
t = load tag of x
cond_br t == err_tag, bb_propagate, bb_ok

bb_propagate:                          // early return path
    if R is void:
        ret_void                        // discard the error value (R27e)
    else:
        if error variant has payload: p = load error payload of x
        e = construct R.err(p)         // enum constructor with R's substituted types
        ret e                          // (or ret R.none for Option)
bb_ok:
    v = load success payload of x      // value of the `?` expression, joined by phi
```

- **R28a.** The success value flows onward without a call; the propagate path is a
  single conditional branch plus a `ret` (or `ret_void` under R27e). This is the
  "compiles to a branch-to-return" requirement.
- **R28b.** Match exhaustiveness is unchanged: `?` is desugared into the implicit
  two-arm match above, so it cannot make a `match` non-exhaustive and a direct
  `match x { Ok(v) => ..., Err(e) => return ... }` keeps its today's exhaustiveness
  checking. No exhaustiveness logic changes; `?` just gets the same treatment as a
  two-arm match.

### 8.4 Contexts — R29

- **R29a.** `?` is legal in fn bodies and closure bodies. Inside a closure, the
  "enclosing function" of R27 is the closure itself and its *inferred* return type must
  satisfy the rule: a non-void closure returns the two-variant enum, while a contextually
  void closure follows R27e.
- **R29b.** `?` in a `void` closure/fn follows R27e: the error edge is an early unit
  return. A contextually typed `void` closure keeps that `void` return type rather than
  inferring the operand's enum type.
- **R29c.** `?` in comptime context is rejected (there is no success/error at comptime;
  use `comptime` conditionals instead).

## 9. Pipeline and the composition prelude

### 9.1 Pipeline `|>` semantics — R30

`lhs |> rhs` (`docs/syntax.md` §4.12) is a **pure desugaring**, evaluated at the AST
level before lowering:

- **R30a.** If `rhs` is a call with a **hole** — exactly one argument that is the
  identifier `_` — the piped value replaces the hole:
  `lhs |> add(_, b)` ≡ `add(lhs, b)`.
- **R30b.** Otherwise, if `rhs` is a call, the piped value is prepended as argument 0:
  `lhs |> add(b, c)` ≡ `add(lhs, b, c)`.
- **R30c.** If `rhs` is a bare fn name (or any closure-free primary destructuring to a
  function value), `lhs |> speak` ≡ `speak(lhs)` (function application).
- **R30d.** More than one `_` in a piped call is an error. A `_` in a call that is *not*
  part of a pipeline is an error ("`_` hole outside a pipeline").
- **R30e.** Pipelines are left-associative at the loosest precedence; chained pipes
  desugar inside-out: `v |> f |> g` ≡ `g(f(v))`.
- **R30f.** Type rule: the piped value's type must unify with the hole position (or param
  0) of the callee; the pipeline's type is the callee's return type (R24-style
  one-way unification applies, including generic instantiation through the pipe).

### 9.2 Composition prelude — R31

The composition prelude is **final** (ADR-0001 §1): exactly `id`, `compose`, `curry`,
`uncurry`, `pipe` (`docs/syntax.md` §6.1). All five are reserved, call-only compiler builtins
predeclared in every module's root scope; they are not first-class fn values. Each has
source-expansion semantics equivalent to an explicit closure, so its result compiles through
the closure machinery of §5–§6 (runtime closure/env records, hidden-env ABI, and the R16e
direct-call fast path when operands are statically known):

| Prelude call | Equivalent (source expansion) |
|---|---|
| `id(x)` | `x` |
| `pipe(x, f)` | `f(x)` |
| `compose(f, g)` | `\|x\| f(g(x))` — a closure capturing `f`, `g` by value |
| `curry(f)` | `\|a\| \|b\| f(a, b)` (exactly binary) |
| `uncurry(h)` | `\|a, b\| h(a)(b)` (exactly binary) |

- **R31a.** `compose(f, g).type = fn(A) -> C` when `g: fn(A) -> B` and `f: fn(B) -> C`;
  the captured-env types come from the operands (§4.2/R5 value typing, R11 closure
  typing). `curry(f) : fn(A) -> fn(B) -> R` when `f: fn(A, B) -> R`;
  `uncurry(h) : fn(A, B) -> R` when `h: fn(A) -> fn(B) -> R`; `id(x) = x`;
  `pipe(x, f) = f(x)` typed `fn(T, fn(T) -> U) -> U`.
- **R31b.** When `f`/`g` are statically known fn names (or lifted closures the compiler
  can see), the expansion's inner calls lower directly (`buildCall`) — `curry(add)(1)(2)`
  emits direct calls with the ordinary runtime closure/env records and no `call_ptr`.
  Dynamic operands use fn-value `call_ptr` (§6.4).
- **R31c.** The builtin names `compose`/`curry` have no standalone runtime identity: a
  `compose` expression produces an ordinary closure (16-byte fn value plus env record), not a
  separate composition object.
- **R31d.** **Name reservation and call-only use.** Every composition/runtime-prelude name is
  predeclared in every module's root scope. Redefining or shadowing one at any scope is an
  error, and using one outside call position is an error because it has no fn-value body or
  standalone signature to instantiate. This keeps by-name checking and expansion sound.
- **R31e.** Polymorphic composition calls use their dedicated operand-driven type checking and
  expansion rules above. They do not clone §7 generic declarations, enter the ordinary generic
  instance cache, or receive R22 instance symbols. Only ordinary source functions and the
  resulting lifted closures are emitted as functions.

### 9.3 IO prelude — R39

`print(x: String)` (ADR-0001 §2; `docs/syntax.md` §6.2) is a predeclared, non-generic,
runtime-only builtin call writing `x` + newline to stdout:

- **R39a.** Lowers to a **direct extern call** to `wfr_std_print`; it participates in the
  uniform calling convention only as any extern call does (R17: `buildExternCall`, no env
  slot). The runtime routes the string and its newline through `wfr_std_write` (R59b).
  It is not zero-cost-monomorphized — it is IO.
- **R39b.** Runtime-prelude calls, including `print` and `assert`, in any comptime context are
  compile errors. Comptime assertions use the separate `@assert` builtin.
- **R39c.** `print` and the other runtime-prelude helpers obey §9.2's name reservation
  (R31d). Integer-to-string conversion is specified by R61; other formatted IO functions
  are outside the frozen prelude and remain follow-on stdlib work.
- **R39d (runtime assertions and tests).** `assert(condition: bool)` returns `void` on success.
  Outside a source test declaration, false lowers to `wfr_std_assert`, which emits an assertion
  diagnostic and terminates nonzero. Within a source test, false records a test failure for the
  synthetic runner instead of using the ordinary immediate-fatal path. Test declarations have
  void bodies, optional string-literal names, and graph-wide execution/order under R62d.

### 9.4 Prelude Result and Option — R67

- **R67 (implicit generic enums).** `Option[T]` with variants `Some(T)` and `None`, and
  `Result[T, E]` with variants `Ok(T)` and `Err(E)`, are predeclared in every module's root
  scope. They require neither an import nor a user declaration. Construction, match
  patterns, generic application and substitution, aggregate layout, and `?` propagation
  use the ordinary enum rules (R19–R29); no runtime constructor functions are emitted.
- **R67a (graph-wide identity).** A module graph shares one implicit declaration of each
  enum. Every `Option` or `Result` application with equal type arguments therefore has the
  same nominal type and instantiation-cache key across module boundaries (R37/R62c).
- **R67b (name reservation).** `Option` and `Result` cannot be redefined or shadowed by any
  declaration or binding. A violation is a semantic error naming the prelude type.
- **R67c (variant fallback).** Module declarations are searched for a variant constructor
  before the implicit enums. Consequently a user-declared enum may use `Some`, `None`,
  `Ok`, or `Err` without changing that enum's meaning; when no module declaration provides
  the name, the constructor denotes the corresponding prelude variant.

### 9.5 Panic and match fallback — R68

- **R68 (prelude panic).** `panic(message: String)` is a reserved runtime-prelude call. It
  lowers to a direct `wfr_std_panic` extern call with no environment argument. The runtime
  writes `panic: `, the complete message, and a newline to stderr, then terminates with
  status `1`. It does not return, run defers, or reset regions. Its source-level result is
  `void` because Wolframite has no separate `noreturn` return type.
- **R68a (match no-arm path).** If no arm pattern matches, or every matched arm's guard
  fails, execution calls the R68 panic path with `non-exhaustive match at path:line:column`.
  The location identifies the `match` keyword in the original source file, including for
  imported modules. This applies to statement and expression matches and to the range
  precheck for R57 dense dispatch; an expression merge receives values only from arms that
  actually reach it. The compiler may place a defensive IR `trap` after the nonreturning
  extern call, but source `unreachable` remains the raw trap specified by R42 and does not
  print a panic message. No-arm execution never joins the ordinary post-match control flow.

## 10. Interaction rules

- **R32 (fn values as data).** A fn value may appear in a struct field, array, slice,
  or env record; copying such aggregates copies the pair (§3.3). Equality is
  single-`==` on both words; storing a fn value never moves the underlying env — it
  copies the reference. The env's lifetime is that of the record that created it (§5.6);
  a copied fn value and its creator share one env.
- **R33 (closures over closures).** R9/R32 compose: nested and captured closures are
  ordinary 16-byte values in envs; escaping follows R10 through the innermost enclosing
  region.
- **R34 (`?` and pipes).** `f()?.g()?` and `v |> f?` are ordinary combinations of R30
  and R26; pipelines desugar first, then `?` applies to the desugared primary. A trailing
  `?` on a pipeline RHS is therefore normalized around the completed pipeline:
  `x |> f()?` becomes `(x |> f())?`. In a multi-stage pipeline each stage's `?` unwraps
  that stage before its success payload feeds the next stage.
- **R35 (defer + envs).** Env/fn-record lifetime follows R12. Deferred expressions run in
  source scope order before any region reset; there is no hidden env destructor whose ordering
  changes M2.
- **R36 (comptime + generics).** Generic fn/struct instances are comptime products:
  no RTTI, no runtime generics, instance mangling (§7.4) only. Comptime builtins operate
  on substituted types (§7.5).
- **R37 (imports).** A module graph has one generic table and instantiation cache.
  Imported generic declarations instantiate under the same `(decl_node, args)` key as
  local uses; all importers therefore share one instance. The instance is checked and
  lowered in the generic declaration's defining module, never in an importer's scope.
- **R38 (diagnostics).** All error messages use the free-fn model: no "method",
  "interface", "class", "Self", "vtable" wording anywhere (§5.2 of `docs/syntax.md`).
- **R40 (loop control).** `break` and `continue` are legal only lexically inside a
  `while`/`for` body belonging to the same function or closure; any other use is a
  semantic error. They target the innermost enclosing loop. `break` branches to that
  loop's exit. `continue` branches to its condition for `while`, or to its latch for
  `for` so the increment runs before the next condition check. Deferred expressions in
  every scope exited by the transfer run last-in-first-out before the branch.
- **R41 (labeled loops).** `name: while` and `name: for` declare a loop label visible
  only in that loop's body. Labels must be unique among enclosing loops in the same
  function or closure; sibling loops may reuse a name. `break name` and `continue name`
  target the nearest enclosing loop with that label instead of the innermost loop, and
  an unknown label is a semantic error. Label lookup never crosses a function or closure
  boundary. Targeted transfers use the selected loop's R40 destination and run deferred
  expressions from every scope they exit, last-in-first-out.
- **R42 (unreachable and trap).** `unreachable` is a statement legal in a function or closure
  of any return type. It terminates the current IR block, produces no value, and lowers to the
  operand-less Tungsten `trap` opcode with no fallthrough return on that path. Native x86-64
  lowering emits `int3` (`0xcc`); the IR simulator stops with the hard error `Trap`. `trap` is
  a terminator alongside `br`, `cond_br`, `ret`, and `ret_void`, so IR verification rejects any
  instruction following it in the same block.
- **R43 (reference dereference and non-null references).** `&x` has type `&T` and
  `&mut x` has type `&mut T`; shared and exclusive references are distinct types and
  argument mutability must match the parameter. Postfix `p.*` is legal only when `p`
  is a reference. It reads the pointee for either reference kind, while assignment or
  compound assignment through `p.*` requires `&mut T`. Scalar reads lower to a load
  through the reference and writes lower to a store through it. Plain references are
  non-null: `null` is rejected in every position that expects `&T` or `&mut T`,
  including initializers, arguments, returns, fields, and assignments. Nullability is
  represented by `Option[&T]`, not by a null plain reference.
- **R44 (address-of lvalues and storage escape).** `&` and `&mut` accept identifiers,
  fields, indices, dereferences, and parenthesized lvalues. Addressing a dereference
  produces the pointee address without a load; addressing a field or index produces
  the corresponding storage address. Addressing an rvalue is a semantic error, as is
  forming `&mut` through a shared reference. Every address of local or parameter
  storage carries that storage's lexical block depth. It may move into bindings and
  aggregates at the same or a deeper depth, but may not be returned or assigned into
  shallower, module-global, or unknown-lifetime storage. Bindings, aggregates, branch
  results, closure capture sets, and reference/aggregate-returning calls conservatively
  propagate this origin; retaining the deepest known origin is intentional. A function
  may accept a local address as a temporary argument, and a reference parameter may be
  returned directly because its pointee storage belongs to the caller. Raising a closure
  environment under R10 does not extend the lifetime of any local address carried by
  that environment. Lowering uses stable local slots, one cached spill slot per scalar
  parameter, field/index address arithmetic, or the existing pointee pointer as
  appropriate; it never takes the address of an SSA temporary.
- **R45 (scope-based borrows and argument aliasing).** Every value-position `&` or
  `&mut` creates a borrow of the addressed root local or parameter binding. Any number
  of shared borrows of one root may coexist. An exclusive borrow excludes every other
  shared or exclusive borrow of that root, and a shared borrow is rejected while an
  exclusive borrow is live. Field and index projections conservatively share their root
  binding, so two exclusive borrows of different fields of one binding conflict; known
  reference chains are canonicalized to their original local root. For caller-owned
  reference parameters, the reference binding plus dereference depth identifies the
  borrowed pointee conservatively.
- **R45a.** An address-of borrow remains live until the lexical scope in which the
  address-of expression is evaluated exits. Exiting that scope ends every borrow created
  directly in it; borrows from enclosing scopes remain live. This rule is lexical, not
  flow-sensitive: last use, branch takenness, and reference-value copies do not shorten
  a borrow. Nested blocks, loop bodies, match arms, function bodies, and closure bodies
  are borrow scopes in the same way that they are name-resolution scopes.
- **R45b.** At every call, reference-typed arguments are also compared pairwise after
  their types are known. Reusing the same borrowed place as two exclusive arguments, or
  as an exclusive and a shared argument, is an error even when the arguments are existing
  reference variables rather than new address-of expressions. Two shared arguments may
  name the same place. Different root bindings do not conflict. Pipeline arguments are
  included in their effective argument positions, and enum payload constructors follow
  the same rule.
- **R45c.** A conflict is diagnosed at the later borrow and accompanied by a note at the
  earlier borrow; both source locations and the root binding's name are reported. These
  checks have no runtime representation and add no IR instructions, copies, drops, or
  ABI state. Legal programs lower exactly as they would without the borrow checks.
- **R46 (definite initialization).** A local `let`/`mut` binding may omit its initializer
  only when it has an explicit type annotation. The binding is then uninitialized until a
  direct assignment to its name completes; a compound assignment is a read and therefore
  cannot initialize it. Field, index, and dereference writes do not initialize their root
  binding. An uninitialized binding that is never read or captured requires no assignment.
- **R46a.** Reads of an uninitialized binding are semantic errors. After an `if`, a binding
  is initialized only when every reachable continuation assigns it; a branch ending in
  `return`, `unreachable`, `break`, or `continue` does not contribute a fallthrough state.
  Consequently, one-sided assignments do not initialize for the join, while assignments
  in both branches, or in one branch whose alternative cannot fall through, do.
- **R46b.** A `match` join includes every arm that can fall through. The no-arm path does
  not contribute the entry state: it terminates through R68a's panic path, whether the
  match is non-exhaustive or a guard rejects the final candidate. `while` and `for` bodies
  are optional for the post-loop state, so assignments only in a loop body are not definite
  after it. The right operand of `&&`/`||` is likewise optional at their expression join.
- **R46c.** Creating a closure reads every binding it captures. Any read or write capture
  of an uninitialized or maybe-initialized outer binding is rejected at its use in the
  closure, even if the closure is never called or the outer binding is assigned later.
  Assignments inside a closure never change the definite-initialization state of the
  enclosing continuation. Closure parameters, loop variables, and enum payload bindings
  start initialized in their respective bodies.
- **R46d.** The analysis runs on source generic bodies before monomorphization and has no
  runtime representation. It introduces no IR instructions or implicit value: the existing
  slot initialization remains only a backend implementation detail, not an observable
  language-level initialization.
- **R47 (fixed-length arrays).** `[N]T` denotes an array of exactly `N` values of type `T`,
  where `N` is a non-negative compile-time integer. `[a, b, c]` infers its length and element
  type from its contents; every element must have one common type. An expected `[N]T`
  ascribes the literal's element type and requires exactly `N` elements. An empty literal is
  legal only with such an expected type. Arrays have value semantics: initialization,
  assignment, argument passing, and returns copy each element into independent destination
  storage, using the contiguous element layout of the existing aggregate slot model.
- **R47a (array indexing and bounds safety).** Array subscripts must be integers and produce
  the element type; a subscript is an lvalue for both reads and writes. A compile-time index
  must be in `0..N` or type checking rejects it. Every other array access evaluates an
  unsigned `index < N` guard before element address arithmetic, so a negative index also
  fails, and executes `trap` when the guard fails. No array load, store, or address-of may
  bypass this check.
- **R48 (slice values and views).** `[]T` is a two-word fat pointer containing an element-data
  pointer followed by a length. It uses the existing 16-byte aggregate argument and
  small-aggregate return path (R55a); copying a slice copies only this descriptor and preserves its element-storage
  alias. `array[..]` creates a view of the whole array, and `array[start..end]` creates a view
  of the half-open range. Creating a view directly from an array requires an lvalue with
  storage, while an existing slice may be subsliced. R44 storage-escape checks apply to the
  view as they do to an address of the original array. Slice and String `.len` fields produce
  integers, are read-only, and are not addressable lvalues.
- **R48a (slice indexing and iteration).** Slice subscripts must be integers and produce the
  element type. A subscript is an lvalue for element reads and writes, but a range-slice
  expression itself cannot be assigned. Every slice access evaluates an unsigned `index < len`
  guard before element address arithmetic, rejecting negative indices as well, and executes
  `trap` on failure. `for value in slice` evaluates the descriptor once and visits exactly
  `len` elements in storage order. No slice load, store, iteration, or address-of may bypass
  these checks. String subscripts use the same unsigned runtime guard and yield one byte as
  `u8`.
- **R48b (slice range validation).** Range bounds must be integers; omitted bounds in `xs[..]`
  denote zero and the source length. Before constructing a view, lowering evaluates unsigned
  `start <= end` and `end <= source_len` guards and executes `trap` if either fails. These
  checks also reject negative bounds and `start > end`. A valid view has data pointer
  `source_data + start * element_size` and length `end - start`; range validation precedes both
  computations on every executable path.
- **R49 (typed pointer arithmetic and comparison).** For `p: &T` or `p: &mut T` and an integer
  `i`, `p + i` and `p - i` produce the same reference type as `p`. The integer is an element
  offset, not a byte count: lowering multiplies it by `T`'s storage stride, negates it for
  subtraction, and passes the resulting byte offset to `ptr_add`. The pointer must be the left
  operand. Pointer difference, `i + p`, other arithmetic operators, and compound pointer
  assignment are not defined. Two pointers of the same type may be compared with `==`, `!=`,
  `<`, `>`, `<=`, and `>=`; relational comparisons use unsigned address order. Arithmetic and
  comparison do not access memory or check allocation bounds, and computed pointers may cross
  parameter and return boundaries as ordinary reference values.
- **R49a (computed/raw-pointer dereference).** Dereferencing a pointer produced by R49 arithmetic
  or by the integer-to-pointer and pointer-to-pointer conversions of R52a requires an `unsafe`
  block (R50). Parentheses and local aliases preserve this classification; assignment to a local
  binding marks it conservatively even if a later assignment would replace the computed or raw
  value. Safe code accesses arrays and slices through R47a/R48a checked indexing instead. R44
  storage origins propagate through pointer arithmetic, so arithmetic cannot make a reference to
  local storage legal to return or otherwise escape.
- **R50 (`unsafe` blocks — the single escape hatch).** `unsafe { ... }` is a block expression
  that evaluates its body in a context where the unsafe-only memory operations are permitted.
  It is the language's only opt-out: there are no attributes and no per-function annotations,
  so unsafe code remains a greppable review surface. Inside an unsafe block the R49a
  computed/raw-pointer dereference and the R52a pointer conversions and bitcasts are permitted.
  Every check that is not unsafe-gated still applies inside: R43 mutability, R44
  storage escape, R45 borrows, R46 definite initialization, and R47a/R48a bounds checks are
  unchanged, and the block is an ordinary scope for name resolution and borrows (R45a). The
  block's value is its trailing expression, or unit when it has none; nesting is legal and
  redundant. The permission is lexical and does not transfer: a computed or raw pointer
  carried out of an unsafe block stays classified by R49a, so dereferencing it outside still
  errors.
  Unsafe blocks have no runtime representation: lowering emits the inner block unchanged,
  and no IR, ABI, or object state records them.
- **R51 (module-level constants and mutable globals).** A top-level `let name = init`
  declares an immutable module global, and a top-level `mut name: T = init` declares a
  mutable module global. Globals share the module declaration namespace with functions and
  types, are visible to every function in the module regardless of declaration order, and
  may be shadowed by a local binding.
- **R51a.** A module global requires an initializer that evaluates to a comptime value
  under R66. This includes literals and scalar operations, value-producing `comptime`
  expressions and blocks, the six comptime builtins, fixed-length arrays, structs with
  constant or omitted fields, and reads of other comptime globals. Runtime calls,
  runtime-local reads, address-of, and values that remain unknown after evaluation are
  rejected. Forward global references are evaluated on demand; dependency cycles are
  compile-time errors.
- **R51b.** Assignment, compound assignment, indexing/field assignment, and `&mut` are
  rejected for an immutable global. A mutable global obeys the ordinary R43 mutability and
  R44/R45 rules for its projections and references.
- **R51c.** `&global`, `&global.field`, and `&global[index]` produce the global's static
  address. A global address does not carry a local storage origin, so it may be returned
  and stored freely; conversely, assigning a local address into a global remains an R44
  escape error. Address-of borrows of globals participate in the same live-borrow scope
  rules as local borrows.
- **R51d.** Globals lower to named initialized static data addressed by `global_addr`.
  Scalar slots are eight bytes wide, matching local aggregate slots; array and struct
  element/field slots are laid out contiguously, with packed elements for byte arrays.
  A `String` global uses the shared `[data pointer][length]` slice descriptor, with its
  pointer relocated to the module's interned string bytes. Reads of scalar globals load
  from static storage; aggregate globals use
  their address as their value representation. Reads and writes through indices and fields
  use the same checked access paths as locals. A global mutable value persists across
  function calls in one execution.
- **R52 (`as` casts — explicit numeric conversions).** `expr as T` converts the operand
  to the target type `T` explicitly; there are no implicit conversions between differing
  integer widths or signednesses (R53). The ordinary numeric matrix is: integer↔integer
  at any width and signedness — widening sign-extends a signed source and zero-extends an
  unsigned source, narrowing truncates, and equal widths reinterpret the signedness with
  the destination's signedness defining the value's canonical form; integer↔float, except
  equal-width `f32`/`f64` pairs — the conversion treats the integer source as signed, so
  unsigned values above 2⁶³ convert through their signed interpretation; float↔float between
  `f32` and `f64`; and enum→tag-integer, which reads the variant index the enum
  aggregate carries in its first slot (the only direction — an integer never becomes an
  enum). Equal-width `f32`/`f64` and integer pairs instead belong to R52a and reinterpret
  their bits. Every other
  operand/target pair outside R52a is a compile-time error: struct, `String`, array, slice,
  function, and `bool` values do not cast, and no cast may reinterpret aggregates. `as`
  binds at postfix-tight precedence (tighter than every binary and prefix operator) and
  chains left-associatively; the result is an rvalue, so it cannot be assigned through or
  address-of'd. An ordinary numeric cast over compile-time-known constants folds at compile
  time with target-width wrapping, making it a legal static initializer (R51a); enum tags
  and R52a bitcasts do not fold.
- **R52a (unsafe pointer interop and bitcasts).** Inside `unsafe` (R50), a reference may be
  cast to `usize` or `isize` with `ptrtoint`, and a `usize` or `isize` may be cast to any
  reference type with `inttoptr`. Other integer types do not participate in pointer↔integer
  conversion even when their representation happens to have the same width. Two differently
  typed references may be cast with `bitcast`, preserving their address bits and the target's
  reference mutability; this includes conversion to a byte reference for allocator and
  storage code. An `f32` or `f64` and an integer of equal width may also be cast with
  `bitcast` (`f64 ↔ u64`, `f64 ↔ i64`, `f32 ↔ u32`, and `f32 ↔ i32`): the bits are preserved rather
  than numerically converted. Every R52a cast outside `unsafe` is a semantic error naming
  the required escape hatch. Integer-to-pointer and pointer-to-pointer results are raw
  pointers whose dereference remains unsafe-gated by R49a even after they leave the creating
  block. These operations do not validate addresses, allocation provenance, alignment, or
  floating-point values; the unsafe block is the programmer's assertion that those invariants
  hold. All non-unsafe-gated checks remain active.
- **R52b (pointer-width integer aliases).** `usize` and `isize` are the unsigned and signed
  integer aliases whose width is the selected target's pointer width. All currently supported
  targets are x86-64, so they respectively have the representation and arithmetic rules of
  `u64` and `i64`. They are ordinary integer types for literal inference, arithmetic, array
  and slice indices, `@sizeOf`/`@alignOf` results, and generic type arguments. Only these
  aliases, not every same-width integer spelling, are the integer side
  of R52a pointer conversions. The frozen source-type roster admits `f32` and `f64` but not
  `f16`; backend IR `f16` values and conversions do not make `f16` a source type.
- **R53 (strict integer widths and literal inference).** Integer types differ when their
  widths or signednesses differ. There is no implicit conversion of an already-typed integer
  expression: widening, narrowing, and signedness changes all require `as`. Arithmetic,
  bitwise, shift, and comparison operands must have identical integer types. Initialization,
  assignment, argument passing, and returns likewise require the destination integer type.
  A mixed-width arithmetic diagnostic identifies both types, carries a source location, and
  recommends `as`. R49 pointer arithmetic remains the explicit exception: its one
  offset operand may have any integer type and is not converted to the pointer's pointee type.
- **R53a (integer-literal typing).** Without an expected numeric type, an integer literal has
  type `i32`. In an expected integer context the literal is typed directly as that type; this
  is inference, not an implicit runtime conversion. The expected type propagates through
  parentheses, unary `-` and `~`, numeric binary expressions, assignment right-hand sides,
  initializers, arguments, and returns. When exactly one operand of a numeric binary
  expression is a literal-only expression, it adopts the other operand's numeric type in
  either source order. Explicitly typed operands and `as` results never adopt a sibling or
  destination type, so context cannot silently legalize a mixed-width expression.
- **R57 (dense integer match dispatch).** An integer `match` with at least eight unique,
  consecutive literal arms and no guards or wildcard may lower to the Tungsten
  `table_switch` terminator instead of an `icmp` ladder. Source arm order is irrelevant:
  the table is sorted into value order and maps `scrutinee - first_value` to its target.
  Wildcard and guarded matches retain their ordinary compare-ladder behavior. The source
  lowerer performs an unsigned range check before dispatch so a scrutinee below or above
  the contiguous range follows R68a's panic path, including in expression matches. Native
  x86-64 table emission uses a position-independent table of signed 32-bit target offsets.
  The `table_switch` opcode itself retains its defensive out-of-range `int3`/`Trap`
  behavior for direct IR consumers, but that raw trap is not the source match's fallback.
- **R58 (extern declarations).** `extern fn name(params) -> T` declares a bodyless external
  function. Extern declarations cannot have generic parameters, a block or shorthand body,
  or the entry-point name `main`; an omitted return type means `void`. Their parameter and
  return types are checked exactly like declared-function signatures at every call site.
- **R58a (direct extern calls).** An extern name is a direct callee, not a Wolframite fn
  value. Taking its address, passing it to a higher-order function, or converting it to a
  closure is a semantic error. Direct calls and pipeline calls lower to `extern_call` with
  only the visible C arguments: there is no hidden environment parameter and no internal
  sret slot (R14/R17/R55b). The called name is emitted as an undefined object symbol with
  the ordinary PC-relative call relocation for Ferro to resolve.
- **R58b (extern results and runtime names).** A non-void extern call produces an SSA result
  that later instructions may consume. Native emission saves integer and pointer results
  from `RAX`, extending narrow integers from their C return width, and saves floating
  results from `XMM0`; aggregate returns retain the R55b limitation
  and do not use the internal sret protocol. The `wfr_std_` namespace names runtime exports:
  an extern declaration may reference one, but a body-bearing function cannot redefine it.
  Duplicate function declarations, including repeated extern declarations, are rejected.
- **R59 (runtime contract).** `wfr_std_alloc`, `wfr_std_free`, `wfr_std_memcpy`,
  `wfr_std_memset`, `wfr_std_write`, `wfr_std_read`, and `wfr_std_exit` use the native C ABI
  and the signatures, failure results, and caller invariants in `docs/runtime.md`. They are
  extern symbols resolved by Ferro against the target's `wfr_std` archive, not internal
  Wolframite functions (R58a).
- **R59a (allocation safety boundary).** `wfr_std_alloc(size)` returns a writable address
  or `0` for a zero request or allocation failure. Its result must be checked before an
  unsafe integer-to-reference conversion. `wfr_std_free(0)` is a no-op; every other address
  must be a live, unchanged result of `wfr_std_alloc`. Neither `alloc` nor `free` is in the
  prelude, and the compiler does not track allocation provenance or lifetimes across an
  extern call. Raw conversion/dereference remains governed by R49a/R50/R52a, and explicit
  buffer operations carry the validity and non-overlap invariants in `docs/runtime.md`.
- **R59b (portable standard I/O and print routing).** Runtime descriptors 0, 1, and 2 mean
  stdin, stdout, and stderr on every target. `wfr_std_write` completes the requested write
  or returns `-1`; `wfr_std_read` returns a byte count, `0` at EOF, or `-1` on error.
  `print(String)` reaches stdout through `wfr_std_print` → `wfr_std_write_bytes` →
  `wfr_std_write(1, ...)`, including its trailing newline.
- **R59c (process exit).** `wfr_std_exit(code)` terminates immediately and never returns.
  It runs no Wolframite defers or region cleanup. Since extern declarations have no
  `noreturn` type, source code follows a call with `unreachable` where a value-returning
  control path would otherwise be required.
- **R60 (String/char unification).** `String` is exactly the type `[]u8`, and `char` is
  exactly `u8`; neither has a distinct semantic type or ABI. A slice descriptor contains
  its data pointer at offset zero and its signed 64-bit length at offset eight. String
  literals produce such a descriptor over interned global bytes, with the explicit length
  authoritative even for embedded NUL bytes. Byte arrays and slices use packed byte
  elements, and native and simulated integer loads/stores honor their memory width and
  signedness before extending values into ordinary SSA slots. String indexing, mutation,
  slicing, and iteration therefore use R48's ordinary slice behavior and produce `u8`.
- **R60a (string operations and helpers).** `a + b` on two byte slices calls
  `wfr_std_string_concat`, which allocates a new runtime-owned descriptor and copies both
  byte ranges into new storage; overflow or allocation failure terminates rather than
  producing a null slice. The six comparison operators call `wfr_std_string_compare` and
  test its `-1`/`0`/`1` lexicographic result, so descriptor addresses and capacities are
  irrelevant. `.len` remains a direct read-only slice field. The prelude additionally
  exposes `string_len(String) -> i64`, `string_concat(String, String) -> String`,
  `string_compare(String, String) -> i32`, and `string_eq(String, String) -> bool`, backed
  by their corresponding runtime symbols. The runtime's C predicate result is `i32`; the
  prelude equality helper normalizes it to `bool`.
- **R61 (integer-to-string conversion).** The prelude exposes `itoa(i64) -> String` and
  `utoa(u64) -> String`, lowered as direct extern calls to `wfr_std_itoa` and
  `wfr_std_utoa`. The runtime renders base ten without leading zeroes, includes `-` for
  negative signed inputs, and covers both full 64-bit ranges. Every call returns a new
  runtime-owned descriptor and copied decimal bytes; the result is an ordinary `String`
  under R60 and can be printed, concatenated, compared, indexed, or sliced. Allocation
  failure terminates rather than returning a null slice.
- **R62 (recursive module graph).** One source file is one module. `import x` resolves to
  `x.wfr` relative to the importing file, and each component before the final component of
  a multi-component import names a subdirectory: `import a::b` resolves to `a/b.wfr`.
  Imports are followed recursively, with each edge relative to its own importing file.
  Normalized paths identify modules, so repeated and diamond imports share
  one AST, source record, root scope, and lowering. An edge to a module already on the
  active loading stack is an import-cycle error at the importing declaration; the
  diagnostic names the cycle and uses the importing file's source location.
- **R62a (module bindings and direct calls).** Each module has a distinct root scope with
  its own prelude. An import binds the final path component, or its `as` alias, as a
  module symbol in the importing root scope; it does not inject the target's declarations
  as unqualified names. For a direct call `module.name(args)`, `name` resolves in the
  target root scope, argument and return checking use the shared type pool, and lowering
  uses the ordinary direct internal-call ABI. Generic calls instantiate through R37 with
  inferred or explicit type arguments. Struct and enum members are qualified type names;
  their declaration identity is preserved when values flow through calls. This is
  module-qualified access, not struct field access or method dispatch. Unknown members,
  duplicate aliases, and declarations that collide with an import binding are errors.
- **R62b (graph source identity and emission).** Every AST string reference retains its
  source-file identity, and diagnostics retain the corresponding path and text. A graph
  compilation shares one AST arena, type pool, scope graph, and emission context. Every
  non-entry module-owned symbol has a deterministic module-qualified internal name so
  identical source names in different files cannot collide; only the entry module's
  `main` retains its entry-point spelling.
- **R62c (cross-module typing and monomorphization).** A graph compilation shares
  builtin types, expression types, generic templates, comptime results, and function
  instances. Foreign signatures and generic bodies are typed against their defining
  module's root scope. Each `(decl_node, args)` function instance is emitted exactly once,
  by its defining module. R22 nominal type arguments include their source-module
  identity, and the defining module's R62b prefix qualifies the emitted function symbol.
- **R62d (graph-wide tests).** Test-mode graph emission replaces only the entry module's
  `main` with a synthetic runner. That runner invokes every test declaration in the entry
  and all reachable imported modules exactly once, including tests behind repeated or
  diamond imports. Tests run in deterministic order: entry-module declarations first,
  followed by non-entry modules in graph load order and declarations in source order.
  Imported test functions retain their R62b module-qualified symbols.
- **R62e (module namespaces and export visibility).** Function and struct/enum declarations
  are exported by default; there is no `pub` keyword or visibility annotation. An import makes
  those declarations visible through the imported module binding without flattening them into
  the importer's unqualified scope. Qualified access supports type members and direct function
  calls; R51 globals are accessed through exported functions rather than qualified global-value
  reads/writes. The binding name is the final path component unless `as` supplies an alias. If
  two imports in one module would bind the same name, qualified access is ambiguous and the
  second binding is a compile error, even when the imports denote different directory paths;
  distinct aliases disambiguate them. A non-import declaration that collides with an import
  binding is likewise an error.
- **R63 (region-scoped arenas).** `region name { body }` is a void expression. Lowering calls
  `wfr_std_region_new` before `body` and associates the resulting opaque handle with the
  source scope. Except for R65b's explicit outer placement, every nonzero runtime allocation
  during the body's dynamic extent uses the innermost active arena, including allocations made
  by callees and runtime helpers. This covers string concatenation, `itoa`/`utoa`, closure
  environment records, fn-value records, and explicit `wfr_std_alloc` calls; the backend's `malloc` opcode reaches the same runtime
  allocator. Arena allocations are at least 16-byte aligned and are released together rather
  than individually. The region name is not a value binding. The optional custom allocator
  annotation is reserved and rejected; only the default runtime arena is currently valid.
- **R63a (nested regions and cleanup).** Regions form a last-in-first-out stack. Creating an
  inner region does not allocate its metadata in the parent, and resetting it restores the
  parent as the active allocation scope. `wfr_std_region_reset` requires the innermost active
  handle. On ordinary block exit, all pending defers in the region body run before its reset.
  A function return, error propagation, `break`, or `continue` resets every region it unwinds,
  innermost first, after the corresponding defers. Copying a large return value into its
  caller-owned return slot completes before arena reset. Region-owned storage is invalid
  after reset; `wfr_std_free` on an allocation owned by an active region is a no-op. R65
  defines when a value may cross that cleanup boundary.
- **R63b (region allocation accounting).** `wfr_std_allocation_count() -> usize` reports live
  nonzero results of `wfr_std_alloc` and `wfr_std_region_alloc_outer`, excluding region handles
  and arena chunk metadata. A region allocation increments the count and its region's
  outstanding-allocation total; reset subtracts exactly that total and releases all its chunks. Consequently, with no
  independent concurrent allocation, the count immediately after a region equals the count
  immediately before it. Zero-sized and failed allocations do not change the count.
- **R63c (region runtime boundary).** `wfr_std_region_new`, `wfr_std_region_reset`,
  `wfr_std_region_alloc_outer`, and `wfr_std_allocation_count` use the native C ABI and are
  resolved from the `wfr_std` archive like R59's core symbols. Region creation failure, an
  invalid reset, and an invalid outer-allocation level are fatal runtime errors because
  neither source-level regions nor arena reset has a fallible result. The hooks are not
  prelude functions; explicit extern declarations are a low-level diagnostics and
  conformance surface.
- **R64 (explicit moves).** `move operand` has exactly the operand's type and runtime value.
  When the operand denotes a local or parameter place of affine type, that place becomes
  unavailable after the move. Moving an rvalue is legal and has no source place to invalidate.
  These are explicit, affine source-availability rules: ordinary initialization, assignment,
  argument passing, returns, and closure capture retain their existing copy behavior and do
  not become implicit moves.
- **R64a (copy and affine types).** Booleans, integers, floats, compile-time type values, and
  shared `&T` references are copy types for this rule. Applying `move` to one still evaluates
  and yields its value but leaves the source usable. Structs, enums, fixed-length arrays,
  slices and Strings, fn values, and exclusive `&mut T` references are affine under an
  explicit move. In particular, `let new_ref = move old_ref` legally transfers an exclusive
  reference and subsequent use of `old_ref` is an error. Element or field types do not change
  an aggregate's own classification.
- **R64b (places, fields, and restoration).** Moving a whole binding rejects every later read
  of that binding or any of its projections. Moving a struct field rejects later reads of
  that field and reads of an enclosing aggregate as a whole, but independent sibling fields
  remain usable. Array-element and dereference projections conservatively share their base
  place. A direct assignment to a moved binding restores the whole binding; assignment to an
  owned struct field restores that field and its nested projections. A compound assignment is
  a read and therefore requires an available source. Diagnostics identify the invalid use and
  include a note at the move that made it unavailable.
- **R64c (control flow and closure boundaries).** Move availability is flow-sensitive. After
  a branch, match, short-circuit expression, or loop, a place moved on only some reachable
  paths is possibly moved and reads are rejected conservatively. Loop-carried states include
  fallthrough, `break`, and `continue` paths. A direct restoring assignment participates in
  the same joins. Deferred expressions are checked at their scope exit in last-in-first-out
  order. A closure is checked against the states visible at its creation, while moves inside
  its by-value capture environment do not consume the enclosing function's bindings.
- **R64d (identity lowering).** Move checking has no runtime representation. Lowering `move
  operand` is identical to lowering `operand`: it adds no opcode, copy, drop, ownership bit,
  or ABI argument. Existing destination copies and aggregate calling conventions remain in
  force, so identical programs with and without a semantically redundant explicit move emit
  identical IR.
- **R65 (region-storage origins).** A value produced by string concatenation, a runtime
  allocation, or closure/fn-record construction while a region is active carries that
  region's lexical storage origin. Aggregate fields, array elements, slices, bindings,
  branch results, and closure capture sets propagate the origin using R44's conservative
  deepest-origin rule. A call made in a region conservatively gives an aggregate or fn result
  a region origin unless an argument already supplies a deeper known origin, because the
  callee participates in the caller's dynamic allocation scope. Plain reference returns may
  instead remain caller-owned. Enum variant construction adds no allocation origin of its
  own, but propagates every payload origin.
- **R65a (region cleanup interaction matrix).** On ordinary region exit, deferred expressions
  run last-in-first-out while all region values remain valid, then the arena resets. On a
  return, all unwound defers run before any region reset, and every caller-owned result copy
  required by R55 completes before arena reset. The error branch of `?` follows the same
  defer-then-reset order. `break` and `continue` reset only the regions they unwind. Nested
  regions always reset innermost first, restoring the parent allocation scope between resets. An
  outer-region value is valid in an inner region; an inner-region value cannot be used after
  the inner reset.
- **R65b (escaping closure records).** Returning a closure literal or fn reference from inside
  a region, or assigning one into a longer-lived local/aggregate, selects outer placement for
  every literal that can produce the value, including through local bindings and value-
  producing branches. At the literal site, captured values are copied directly into storage
  outside every currently active region rather than copying a dangling record during cleanup.
  The runtime allocates this storage in the nearest enclosing region after skipping those
  active levels, which may be a caller-owned arena, or in non-region storage when no such
  arena exists. Assignment to a global or unknown-lifetime pointee remains an error. Every
  capture must independently be safe for that destination: a captured local address, region-
  owned String/slice/aggregate, or non-escaping region closure rejects the escape. Ordinary
  non-escaping closures retain R63's active-region allocation behavior.
- **R65c (region escape diagnostics).** A region-derived value is rejected when returned,
  assigned into shallower storage, or carried in an error payload through `?`, unless R65b
  explicitly gives a closure/fn record outer placement. Assignment into a global or unknown-
  lifetime pointee is always rejected. A region-derived success payload remains tracked after
  `?` and is checked at its eventual escape. These are R44 storage-escape checks, not borrow-
  checker extensions; `unsafe` does not disable them. Diagnostics name the region whose
  storage could be invalidated.
- **R69 (unary operand discipline).** Prefix `-` requires an integer or float operand, `!`
  requires `bool`, and `~` requires an integer. The result retains the operand type. These
  checks apply both to ordinary inference and to expected-type inference under R53a: an
  annotation cannot make an invalid unary expression valid. Unresolved closure/generic
  placeholders remain permissive until their concrete types are known, at which point the
  same rules apply.
- **R69a (range-bound and match-guard typing).** Both bounds of a numeric `for` range must be
  integers of the same type, including width and signedness under R53; a literal bound may
  adopt the other bound's integer type through R53a. The loop variable has that common type.
  Every `match` guard must have type `bool`, whether the scrutinee is an enum, an integer, or
  another scalar and whether the match is a statement or a value expression. Guard checking
  is independent of pattern validity and of R68a's runtime no-arm path.
- **R69b (value-position rejection).** Statements, declarations, and structural AST nodes do
  not silently acquire `void` type when used as values. Loops are statements rather than value
  expressions; array/slice/function type constructors and generic type applications are not
  runtime values. Typechecking or lowering rejects each misplaced node with a diagnostic that
  identifies the invalid context. Error-recovery sentinel values may still be emitted after a
  diagnostic, but never as a successful silent no-op.

## 11. Conformance checklist

Each `docs/syntax.md` surface construct and its binding rule:

| Construct | Rule(s) |
|---|---|
| `fn(A, B) -> R` type + value typing | R4, R4b |
| fn-name-as-value | R5, R6 |
| closure `\|x\| e` / `\|x\| {...}` | R7, R8, R11, R13 |
| closure captures by value into runtime/region env records | R8, R10, R12 |
| closure→`fn(T)->U` coercion | R11a |
| nested closures / closure-in-closure | R9, R33 |
| first-class fn values (call-through-ptr) | R3, R6, R14, R16 |
| `extern fn` declarations, direct C calls, and extern return values | R17, R55b, R58–R58b |
| `wfr_std` allocation, memory, portable standard I/O, and exit | R59–R59c |
| `String` as `[]u8`, `char` as `u8`, string operations and helpers | R60–R60a |
| signed and unsigned integer-to-string conversion | R61 |
| recursive and nested imports, aliases, export-by-default namespaces, cross-module calls/types, shared monomorphization, graph-wide tests | R62–R62e |
| `compose`/`curry`/`id`/`pipe` call-only expansion and known-target direct calls | R31 |
| `\|>` pipe + hole | R30 |
| `print` and runtime `assert`; source test declarations and failure reporting | R39, R62d |
| `panic` runtime path and source-located match fallback | R68–R68a |
| prelude `Result` / `Option`, shared identity, and reserved type names | R67–R67c |
| `break` / `continue`, including targeted labels | R40–R41 |
| `unreachable` / native trap | R42 |
| `&T` / `&mut T`, postfix `.*`, non-null references | R43 |
| address-of lvalues and local-storage escape checks | R44 |
| scope-based shared/exclusive borrows and call-argument aliasing | R45 |
| delayed local declarations and definite initialization | R46 |
| fixed-length array types, literals, value copies, checked indexing | R47–R47a |
| slice views, read-only `.len`, checked indexing/ranges, iteration | R48–R48b |
| typed pointer arithmetic, address comparison, computed-pointer safety | R49–R49a |
| `unsafe { ... }` blocks, computed/raw-pointer and cast opt-outs | R49a, R50, R52a |
| module-level constants, mutable globals, and checked global access | R51–R51d |
| `as` casts, pointer interop, bitcasts, and pointer-width aliases | R52–R52b |
| strict integer widths and expected-type literal inference | R53–R53a |
| unary operands, numeric range bounds, match guards, and value-position rejection | R69–R69b |
| dense integer `match` table dispatch and out-of-range panic | R57, R68a |
| `?` on `Result`/`Option` | R26–R29 |
| `match` exhaustiveness with `?` | R28b |
| comptime generics `first[T]` | R19–R25 |
| `@hasField`/`@sizeOf`/`@field`/`@typeOf`/`@alignOf`/`@assert` constraints | R23 |
| comptime blocks, function evaluation, aggregate values, static initializers, array lengths, and match values | R66–R66b |
| structs as pure data, aggregates | R1, R17, R18, R54–R56c |
| aggregate bulk copies and zero initialization | R54–R54c |
| aggregate argument register classes and caller-owned large copies | R56–R56c |
| aggregate return ABI and caller-owned results | R55–R55b |
| enum sum types | R2 |
| region / implicit memory model, cleanup, and region-escape checks | M1–M6, R10, R12, R63–R63c, R65–R65c |
| explicit moves, copy types, field transfers, and use-after-move checks | R64–R64d |
| no `impl`/`interface`/`Self`/vtable | R6, R17, R18, R38 |

A semantic pass or lowering change is complete when:
1. every rule in the sections that layer owns is implemented and mirrored by a test
   (compiler tests for R4–R29, R40–R53, and R64–R65c; backend tests for R3/R16/R42/R58b; lowerer tests for R13–R18,
   R28, R31, R40–R58, and R65a–R65c); and
2. `examples/closures.wfr`, `composition.wfr`, `result_errors.wfr`, `pipeline.wfr`,
   and the generic examples all type-check and lower to IR with **zero**
   vtable/`fn_array`/hidden-`this` artifacts.