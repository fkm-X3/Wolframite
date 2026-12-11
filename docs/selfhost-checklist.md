# Self-hosting feature audit

This audit compares the Zig implementation of the toolchain with the language and backend
surface that a Wolframite port can use. It is an audit of **constructs and required
capabilities**, not a claim that Zig spelling can be translated mechanically line by line.

## 1. Scope and method

The scan covered every `.zig` file below, including production code and tests:

| Root | Files | Lines | Coverage |
|---|---:|---:|---|
| `compiler/` | 21 | 28,711 | lexer, parser, semantic passes, lowering, formatter, diagnostics, build descriptions |
| `src/` | 9 | 3,285 | executable scaffolding and all of ore, including update and platform code |
| `libs/backend/src/` | 20 | 17,554 | IR, reader, simulator, verifier, x86-64 emission, objects, disassembly, and Ferro |
| **Total** | **50** | **49,550** | complete for this snapshot |

The lexical inventory ignored comments and string contents when identifying Zig builtins and
syntax, so Wolframite snippets in tests did not create false Zig entries. Standard-library
families and calls on returned objects were then inspected separately. `build.zig`,
`libs/std/`, examples, and generated files are outside the input roots; the runtime contract
is included where the scanned code depends on it.

Status meanings:

- **✅** — the current Wolframite language, runtime, or `wfr_abi` boundary has a direct
  equivalent. A syntactic rewrite may still be necessary.
- **Planned** — the construct has a concrete port rewrite built entirely from delivered
  features, but its representation or control flow must change. It is not an unmapped gap.
- **Deferred** — the direct feature or library is deliberately outside the frozen
  language/bootstrap scope. Every such row has a replacement or an explicit follow-on
  dependency; none is silently omitted.

“Delivery” names the landed feature that supplies the equivalent and, where useful, its
normative rule in `docs/semantics.md`. A **Deferred** language spelling does not prevent a
**Planned** replacement elsewhere in the audit. Conversely, this document does not claim
that the current small prelude already contains the containers and host APIs needed for a
complete port of ore.

## 2. Declarations, types, and data modeling

| Zig construct found | Representative evidence | Wolframite equivalent and required action | Delivery | Status |
|---|---|---|---|---|
| Local `const` / `var` | all roots | `let` / `mut`; retain explicit types where inference is insufficient | existing bindings; definite initialization, R46 | ✅ |
| Top-level `const` / `var` | `compiler/lexer/token.zig`, `libs/backend/src/ir.zig` | top-level `let` / `mut` with comptime initializers | module-level globals, R51 | ✅ |
| `pub` declarations and re-exports | `compiler/root.zig`, `libs/backend/src/root.zig` | declarations are exported by default; use module-qualified access and import aliases | module namespaces, R62e | ✅ |
| Function declarations and returns | all roots | `fn`, explicit parameter/return types, block or expression body | existing functions | ✅ |
| Functions declared inside struct/enum namespaces and method-style calls | `compiler/parser/ast.zig`, `libs/backend/src/codegen.zig` | move functions to module scope; make the receiver an explicit `&T`/`&mut T` parameter and use free calls or pipelines | existing data-only structs and free functions | ✅ |
| Function references, local function values, and nested local helper functions | `libs/backend/src/ferro_reloc.zig` | first-class fn values, closures, or ordinary module-level free functions | existing fn values and closures, R4–R14 | ✅ |
| Anonymous/local struct namespaces containing functions | comparator/helper namespaces in `compiler/codegen/lower.zig` and `libs/backend/src/ferro_reloc.zig` | lift the helper to an ordinary module-level function, or bind a closure when captures are needed; the anonymous namespace itself is unnecessary | existing free functions and closures | Planned |
| Plain structs | all roots | data-only `struct` | existing structs, R1 | ✅ |
| Struct field defaults | `compiler/parser/ast.zig`, `libs/backend/src/ferro_elf.zig` | zero defaults use aggregate zero initialization; nonzero defaults move into explicit initializers or constructor functions | aggregate copies/zeroing, R54 | Planned |
| `union(enum)` with payload access | `compiler/parser/ast.zig`, `compiler/semantic/types.zig` | enums with payload variants and `match` | existing tagged enums and match, R2 | ✅ |
| `enum(T)` with explicit discriminants | `compiler/lexer/token.zig`, `libs/backend/src/ir.zig` | use automatic variant order for identity-only enums; put file-format numeric values in separate typed constants instead of relying on tag values | existing enums; module globals | Planned |
| Non-exhaustive integer-backed enum handles (`enum(u32) { _ }`) | `compiler/parser/ast.zig`, `libs/backend/src/ir.zig` | use a `u32` handle or `struct { value: u32 }` with checked constructor/accessor functions; do not model arbitrary handles as closed source enums | arrays/structs, integer casts | Planned |
| Anonymous structs/enums, tuple types, and tuple literals | `compiler/lexer/token.zig` (`KV`), nested JSON schema types in `src/ore/update.zig`, `enum { ... }` in both fuzz scaffolds | introduce a named struct/enum for heterogeneous values and an array for homogeneous values; use named field initializers | existing structs, enums, and arrays | Planned |
| Type aliases and local `const T = ...` aliases | imports and handle aliases throughout | write the underlying named type, use a generic parameter, or use an import alias for a module; no alias-specific runtime feature is needed | modules and generics | Planned |
| `anytype` for ordinary generic values | `compiler/formatter.zig`, `compiler/semantic/typecheck.zig` | declare `[T]` and use ordinary type-argument inference; heterogeneous format tuples are deferred separately below | comptime generics, R19–R25 | ✅ |
| `comptime T: type` and type-valued computation | `libs/backend/src/reader.zig` | generic `[T]`; use type values and comptime evaluation where a type must be computed | comptime generics/evaluator, R19, R66 | ✅ |
| Other comptime value parameters | formatting helpers in `compiler/` and `libs/backend/src/reader.zig` | ordinary comptime expressions/functions cover fixed values; format-string interpretation itself is deferred | comptime evaluator and function evaluation | Planned |
| Named error sets and `error.Name` | public error declarations throughout | declare a payload-free enum for each public error domain and construct `Err(ErrorType.Name)` | existing enums; prelude `Result`, R67 | ✅ |
| Inferred error unions `!T` | most Zig functions | choose the concrete error enum and return `Result[T, E]`; use postfix `?` for propagation | prelude `Result`; propagation, R26–R29 | ✅ |
| `anyerror` / `anyerror!T` | formatter, resolver, lowering, simulator | replace the open global error set with a declared enum shared by the API, or map errors at the boundary | prelude `Result` and enums | Planned |
| Error-set composition and merging (`A \|\| B`, inferred sets across calls) | `src/ore/update.zig` and backend pipelines | unify variants in one error enum or translate between error enums explicitly; no dynamic error-set value is required | enums and `Result` | Planned |
| Optional types and `null` | `?T`, optional fields/returns throughout | `Option[T]`, `Some(value)`, and `None`; nullable references use `Option[&T]` | prelude `Option`, R43/R67 | ✅ |
| `undefined` scalars, arrays, slices, and struct fields | buffers in `libs/backend/src/`, lowerer temporaries | use definite initialization for true delayed scalar assignment; otherwise zero/fill storage or construct the complete value before reading it | definite initialization, R46; aggregate zeroing, R54 | Planned |
| Single-item `*T` / `*const T` | receiver and output pointers throughout | `&mut T` / `&T`; keep dereference and storage-escape rules | non-null references, R43–R45 | ✅ |
| `[]T` mutable slices | buffers, operands, object sections | `[]T` with checked indexing, `.len`, range views, and iteration | slices, R48–R48b | ✅ |
| `[]const T` | source text and read-only buffers everywhere | use `[]T`/`String` with a read-only API convention, or `&[]T` when descriptor mutation must be restricted; element-level const is not inferred | slices; String/char unification | Planned |
| `[N]T`, comptime-length arrays, and zero-length arrays | machine-code buffers and format tables | `[N]T`, including comptime-computed `N` and `[0]T` | arrays; comptime evaluator, R47 | ✅ |
| Many-item pointers `[*]T` / `[*]const T` | object-input reinterpretation in `api.zig`, `codegen.zig`, `disasm.zig` | use `&T`/`&mut T` for one element, a slice when a length exists, or a custom raw buffer descriptor for allocation-backed storage | references, slices, `unsafe` pointer casts | Planned |
| `.len` on slices | pervasive | `.len` | slices and String unification | ✅ |
| `.len` on fixed arrays | buffer loops and object writers | use the comptime length constant or `array[..].len`; no new field is required | arrays and slices | Planned |
| Slice `.ptr` and pointer/length slice reconstruction | `std.mem.asBytes`, object writers, allocators | obtain `&xs[0]` only for nonempty storage, or retain a custom `{ data, len }` raw buffer; direct safe raw-to-slice construction is deferred below | address-of, slices, `unsafe` | Planned |
| Full and bounded slicing `xs[..]`, `xs[a..b]` | pervasive | identical syntax with checked bounds | slices, R48b | ✅ |
| Open-ended slicing `xs[a..]`, `xs[..b]` | text readers and object writers | write `xs[a..xs.len]` or `xs[0..b]` explicitly | slices, R48b | Planned |
| `void` | functions and IR types | `void` | existing type | ✅ |
| `bool`, `i8/i16/i32/i64`, `u8/u16/u32/u64`, `usize/isize`, `f32/f64` | all roots | same named types; pointer-width aliases are target-dependent | existing integers/floats; pointer-width aliases, R52b | ✅ |
| `u1`, `u4`, `u6`, `i128` | shift counts, dense-match checks, fuzz scaffolding | use `bool`, `u8`, or `u64` plus masks/range checks; replace the `i128` comparison with an overflow-safe `i64`/`u64` check | strict widths and explicit casts | Planned |
| `f16` | `libs/backend/src/ir.zig`, `libs/backend/src/sim.zig` | IR and conversion opcodes know `f16`, but the source resolver currently admits only `f32`/`f64`; port the simulator conversion through explicit half-float bit routines or fix that conformance gap before using source `f16` | backend conversion opcodes; source `f16` not yet green | Planned |

## 3. Statements, control flow, and errors

| Zig construct found | Representative evidence | Wolframite equivalent and required action | Delivery | Status |
|---|---|---|---|---|
| Boolean `if` / `else`, including expression values | all roots | `if` expression | existing control flow | ✅ |
| `while` | scanners and emitters | `while` | existing loops | ✅ |
| `while (...) : (increment)` | `compiler/formatter.zig`, `libs/backend/src/codegen.zig` | prefer a numeric `for`; otherwise place the increment in a latch and ensure every `continue` reaches it | loops; labeled break/continue | Planned |
| Numeric `for (0..n)` | pervasive | `for i in 0..n` | existing ranges | ✅ |
| Single-value `for (slice)` | pervasive | `for value in slice` | slice iteration, R48a | ✅ |
| Indexed and zipped `for` captures | `for (xs, 0..)`, `for (a, b)` | iterate indices and access each slice explicitly; check all lengths before indexing | arrays/slices and checked indexing | Planned |
| Pointer captures `for (xs) \|*x\|` | deinitialization and byte filling | use `for i in 0..xs.len` and `&mut xs[i]`, or assign `xs[i]` directly | address-of and checked indexing | Planned |
| Value-producing `for ... else` | `libs/backend/src/check_codegen.zig` | return `Option[&T]` from a helper and `match` it, or track a result explicitly | `Option`, functions, loops | Planned |
| Optional `if (value) \|payload\|` | pervasive | `match value { Some(payload) => ..., None => ... }` | prelude `Option` and match | ✅ |
| Optional pointer captures such as `\|*owned\|` | `src/ore/compile.zig` | match by value and take `&mut value` for the arm, or keep ownership outside the `Option`; reconstruct the optional aggregate if it must be retained | `Option`, match, mutable references | Planned |
| Optional `while (next()) \|value\|` | iterators and readers | loop over `match next()` and `break` on `None` | `Option`, `match`, break | ✅ |
| Error-union `if (result) \|value\| ... else \|err\|` | link/update paths | `match result { Ok(value) => ..., Err(err) => ... }` | `Result` and match | ✅ |
| `switch` on enums, integers, and tagged-union payloads | all roots | `match`, including payload bindings and guards; dense integer matches may use `table_switch` | existing match; table dispatch, R57 | ✅ |
| Multiple switch prongs and inclusive ranges | `.a, .b =>`, `0x40...0x4F` in `check_codegen.zig` | duplicate simple arms or use a guard such as `value >= low && value <= high` | match guards and comparisons | Planned |
| Pointer-to-payload switch captures | `libs/backend/src/reader.zig` (`\|*data\|`) | match the value, construct the changed aggregate, then assign it back through the original `&mut` reference | enums, mutable references | Planned |
| `break` / `continue` | scanners, parsers, emitters | same statements | break and continue, R40 | ✅ |
| Labeled loops | nested loops | `name: while` / `name: for`, `break name`, `continue name` | labeled loops, R41 | ✅ |
| Labeled blocks and `break :label value` | `blk:` throughout compiler and backend | extract a helper returning `Option`/`Result`, or rewrite as value-producing `if`/`match`; do not confuse this with a loop label | `Option`/`Result`, existing block expressions | Planned |
| `inline for` | closure tests and IR reader keyword dispatch | use an ordinary/comptime loop over a fixed array, or unroll explicitly when compile-time expansion matters; inline code layout is not semantic | arrays and comptime evaluator | Planned |
| `defer` | resource cleanup throughout | `defer` with LIFO scope behavior and early-exit interaction | existing defer; R35/R63a/R65a | ✅ |
| `errdefer` | allocation ownership transfers | set a success flag immediately before the successful return and use `defer if (!success) { cleanup() }`; `?` then takes the failure cleanup path | existing defer and `?` | Planned |
| `try` | pervasive | postfix `?` with a concrete `Result`/`Option` return type | propagation in all contexts, R26–R29 | ✅ |
| `catch`, `catch \|err\|`, and error fallback | allocators, IO, error translation | `match` the `Result`; use a small helper for repeated default-on-error logic | `Result` and match | ✅ |
| `orelse` and optional unwrap `.?` | map/lookup and optional paths | `match` the `Option`; use `?` when the enclosing function returns the same optional shape | `Option`, `?`, match | ✅ |
| `unreachable` | impossible IR/AST paths | `unreachable` and its raw trap | trap path, R42 | ✅ |
| `return error.Name` | all fallible APIs | `return Err(ErrorType.Name)` | `Result` | ✅ |
| `test` declarations | all roots | source `test` declarations run through `ore test`; host-specific test APIs are separate below | graph-wide test emission, R62d | ✅ |
| `comptime` expressions, blocks, and branch selection | static maps, layout assertions, generic helpers | `comptime`, `@assert`, comptime functions, and `comptime if` | comptime evaluation and branch elimination, R66/R66b | ✅ |

## 4. Expressions, literals, and operators

| Zig construct found | Representative evidence | Wolframite equivalent and required action | Delivery | Status |
|---|---|---|---|---|
| Ordinary integer/float arithmetic, comparison, bitwise operators, shifts, and short-circuit logic | all roots | same operators with exact-width operands; `and`/`or` become `&&`/`\|\|` | existing operators; strict widths, R53 | ✅ |
| Wrapping `+%`, binary/unary `-%`, `*%` | hashes, comptime negation/evaluation, closure simulator, relocation arithmetic | use explicit modular fixed-width helpers (with limb arithmetic where intermediate overflow must be avoided); do not silently substitute potentially overflowing signed arithmetic | integer types/casts and functions | Planned |
| Division and remainder (`@divTrunc`, `@rem` use cases) | comptime evaluator and simulator | integer `/` and `%`; preserve divide-by-zero checks | existing arithmetic and comptime evaluator | ✅ |
| Exact division (`@divExact`) | `compiler/semantic/typecheck.zig` | assert/check `value % divisor == 0`, then use `/` | arithmetic and assertions | Planned |
| `+=`, `-=`, `*=`, `/=` | pervasive | same operators | existing compound assignment | ✅ |
| Bitwise compound assignment (`\|=`, `^=`) | `check_codegen.zig`, `typecheck.zig` | expand to `x = x \| y` / `x = x ^ y` | ordinary assignment/operators | Planned |
| Address-of and dereference | all roots | `&`, `&mut`, postfix `.*`; computed/raw dereferences stay inside `unsafe` | references and `unsafe`, R43–R50 | ✅ |
| Element-scaled pointer arithmetic and comparison | object parsing and raw buffers | typed reference `+`/`-` and address comparisons; raw access requires `unsafe` | pointer arithmetic, R49/R49a | ✅ |
| Array and struct literals with inferred result type | `&[_]u8{...}`, `.{ .field = ... }` | use `[ ... ]` with an expected array type and `Type{ .field = ... }` with an explicit named type | arrays and structs | ✅ |
| Comptime array/string concatenation `++` | long golden IR strings and expected source strings | use comptime construction helpers or explicit byte/string assembly; runtime byte-slice `+` is not assumed to replace every comptime array operation | comptime evaluator and String operations | Planned |
| Integer bases and floating scientific notation | machine constants and numeric tests | decimal, hexadecimal, binary, octal, and floating forms map directly | existing literals | ✅ |
| Numeric `_` separators | `100_000`, `0x1234_5678_9ABC_DEF0` | remove separators when porting; this is lexical cleanup only | existing numeric literals | Planned |
| String and character literals and ordinary escapes | all roots | same literal roles; `char` is `u8`, `String` is `[]u8` | String/char unification, R60 | ✅ |
| Zig multiline string literals (`\\ ...`) | embedded Wolframite tests and CLI help | use escaped newlines plus comptime/runtime concatenation, or generated ordinary strings | strings and comptime evaluation | Planned |
| `\xNN` byte escapes | `libs/backend/src/api.zig`, `reader.zig` | express arbitrary bytes as numeric array elements; use supported escapes where one exists | arrays and supported literal escapes | Planned |
| Enum/tag literals `.name` | switches and enum values throughout | variant constructors/patterns with the expected enum type; numeric file constants remain plain constants | existing enums | ✅ |
| Escaped keyword identifiers (`@"error"`, `.@"error"`) | `compiler/diagnostics.zig` | `error` is an ordinary Wolframite identifier, so use it without quoting; rename any other escaped name that collides with a Wolframite keyword | existing identifiers and enums | ✅ |
| Discard `_ = value` and unused capture `_` | all roots | use `let _ = value`, an expression statement where legal, or `_` wildcard/discard | existing discard and wildcard forms | ✅ |

## 5. Builtin inventory and mappings

The complete observed Zig builtin call set is covered below. `@import` forms for standard and
build-provided modules are separated from ordinary source modules.

| Builtin found | Representative evidence | Wolframite equivalent and required action | Delivery | Status |
|---|---|---|---|---|
| `@import("relative.zig")` | all 50 files | `import path` / `import path as alias`; qualified declarations remain available | recursive imports and namespaces, R62 | ✅ |
| Zig package imports (`@import("Tungsten")`, `"compiler"`, `"Wolframite"`) | compiler, ore, backend roots | organize the port as relative-file module graphs; the self-hosted frontend drives Tungsten through `.wfir`, not a Zig package import. Build-system package-name mapping is not assumed | modules and `wfr_abi` pipeline | Planned |
| `@import("std")` | all roots | no monolithic standard namespace; use the specific language/runtime replacements in §6 and follow-on libraries where marked deferred | runtime contract and prelude | Planned |
| `@import("builtin")` (`os.tag`, `cpu.arch`) | `compiler/link_description.zig`, `src/ore/` | use a target-configuration module with comptime constants and `comptime if`; do not expect host reflection from the language | comptime branch elimination and modules | Planned |
| `@import("build_options")` | `src/ore/main.zig`, `update.zig` | a generated version/configuration module can carry `git_sha`; updater-specific use remains deferred host tooling | module globals and comptime | Planned |
| `@This()` | `libs/backend/src/codegen.zig` | spell the enclosing named struct type explicitly | named structs | Planned |
| `@as(T, value)` | pervasive | `value as T` only where the cast matrix permits it; otherwise use a typed initializer or helper | `as` casts, R52/R52a | ✅ |
| `@intCast`, `@truncate` | pervasive | `as` integer conversion with explicit destination type | numeric casts, R52 | ✅ |
| `@floatFromInt`, `@intFromFloat`, `@floatCast` | evaluator and simulator | `as` numeric conversion | numeric casts, R52 | ✅ |
| `@bitCast` | object encoding, float bits, relocation arithmetic | same-width `as` bitcast in `unsafe`; aggregate reinterpretation instead uses byte serialization | unsafe bitcasts, R52a | ✅ |
| `@ptrCast` | object input symbol/reloc pointers | pointer-to-pointer `as` in `unsafe`, with alignment/validity established by the caller | unsafe pointer casts, R52a | ✅ |
| `@constCast` | `libs/backend/src/reader.zig` | restructure ownership so the aggregate is already mutable; no const cast is needed after the const-slice rewrite | mutable references | Planned |
| `@backingInt` | enum-backed handles and tag values | enum-to-tag `as` works for closed enums; handle newtypes use their `u32` field directly | enum-to-integer cast, R52 | Planned |
| `@fromBackingInt` | handle construction throughout IR/AST pools | handle constructor from `u32`, or retain plain `u32` indices; direct integer-to-enum conversion is deferred below | structs and integer types | Planned |
| `@tagName` | diagnostics, IR printer, verifier, simulator | explicit `match`-based name functions returning string literals; these tables also keep `wfr_abi` output deterministic | enums, match, String | Planned |
| `@errorName` | diagnostics and ore error reporting | map the concrete error enum through the same explicit name-function pattern | error enums and match | Planned |
| `std.meta.Tag` / `std.meta.activeTag` | AST/SemType tag comparisons and tests | `match`, enum-to-tag comparison, or a separate parallel tag enum when a tag-only value is genuinely needed | enums, match, enum casts | Planned |
| `@sizeOf` | packed ELF layouts and tests | `@sizeOf(T)` where ordinary layout is intended; for file formats assert serialized byte counts instead of host packed layout | existing comptime builtin | ✅ |
| `@memcpy` | AST lists, object readers/writers | `wfr_std_memcpy` for valid raw buffers, or aggregate/array assignment for typed values | bulk copies; runtime memory contract, R54/R59 | ✅ |
| `@memset` | selected-function arrays, object bytes, simulator memory | `wfr_std_memset` for bytes or a checked fill loop for typed elements | runtime memory contract and loops | ✅ |
| `@splat` | zero/fill arrays in object tests and writers | explicit array literal, comptime-generated array, or fill loop | arrays and comptime evaluator | Planned |
| `@min`, `@max` | bounds and layout calculations | small generic `min`/`max` helper functions or `if` expressions | generics and comparisons | Planned |
| `@abs` | Ferro near-limit checks | an explicit magnitude helper with the signed-minimum case handled deliberately | integer arithmetic | Planned |
| `@intFromBool` | lowerer ABI parameter count | `if condition { 1 } else { 0 }` | `if` expressions | Planned |
| `@divExact` | `compiler/semantic/typecheck.zig` | divisibility check followed by `/` | ordinary arithmetic | Planned |
| `@divTrunc`, `@rem` | evaluator and simulator | `/` and `%` | ordinary arithmetic | ✅ |
| `@panic` | OOM paths in semantic passes and lowering | `panic(message)`; construct the message before the call | panic path, R68 | ✅ |

No observed builtin is absent from the table. In particular, the scan found no actual use of
Zig `@asm`, `@alignCast`, `@ptrFromInt`, `@typeInfo`, `@compileError`, `@export`, or varargs
builtins in the selected roots; occurrences inside embedded Wolframite strings were excluded.

## 6. Standard-library and host capabilities

These are dependencies rather than extra grammar. They are included because otherwise a
syntax-only audit would hide real port requirements.

| Zig facility found | Observed surface | Replacement / disposition | Status |
|---|---|---|---|
| `std.mem.Allocator`, `Allocator.Error` | allocation, `create`/`destroy`, duplication, resizing, freeing | pass an explicit allocator struct of fn values plus context where polymorphism is needed, or use runtime allocation and a region around the whole compilation | Planned |
| `std.heap.ArenaAllocator` | AST/type/module ownership | `region` at an enclosing pipeline scope; returned values must remain within that region | ✅ |
| `std.ArrayList`, `ArrayListUnmanaged` | append/insert/remove/resize, slices over `.items`, ownership transfer | **containers are deferred**: implement a follow-on generic growable-array library over a raw buffer descriptor, capacity/length fields, checked indexing, and allocation helpers; small fixed vectors can use arrays meanwhile | Deferred |
| `std.AutoHashMapUnmanaged`, `std.StringHashMap`, `std.StringHashMapUnmanaged`, `std.AutoArrayHashMapUnmanaged` | scope/type/symbol/interning maps and iteration | **containers are deferred**: follow-on generic hash map, or deliberate linear arrays for small bootstrap tables | Deferred |
| `std.StaticStringMap` | comptime keyword lookup in `compiler/lexer/token.zig` | no hash map is necessary: use an ordinary lookup function with ordered `string_eq` comparisons and `Option[TokenTag]`; initialization-time comptime string equality is not assumed | Planned |
| `std.mem.eql` | string and byte comparisons | `string_eq` for strings; a generic checked slice-equality loop for other elements | ✅ |
| `std.mem.startsWith`, `endsWith`, `count`, `indexOf`, `indexOfPos`, `indexOfScalar`, `indexOfAny` | parsing, symbol lookup, object parsing | follow-on slice/string algorithms implemented with checked loops; no new language feature is required | Planned |
| `std.mem.trim`, `splitScalar`, `concat` | manifest and source processing | follow-on slice views/iterators and byte-buffer assembly; avoid allocation for trim/split where possible | Planned |
| `std.mem.sort` | deterministic symbol/report ordering | follow-on generic in-place sort; insertion sort is sufficient for the initial small tables | Planned |
| `std.mem.readInt`, `writeInt`, endian selectors | ELF/COFF and machine encoding | explicit little-endian shifts and byte loads/stores, preserving the existing checked-width rules | Planned |
| `std.mem.asBytes` | packed object headers and test values | replace host-layout reinterpretation with explicit byte serialization; use unsafe byte references only for validated in-memory records | Planned |
| `std.mem.alignForward` | section and TLS layout | integer alignment helper using division/remainder or masks with overflow checks | Planned |
| `std.ascii.isAlphabetic`, `isAlphanumeric`, `isDigit`, `isHex`, `eqlIgnoreCase` | lexer and target parsing | small `u8` predicate/comparison functions | Planned |
| `std.math.minInt`, `maxInt` | range checks and handle limits | comptime constants/functions per fixed-width type | Planned |
| `std.math.isNan` | simulator floating-point behavior | use an `unsafe` same-width bitcast plus integer masks to test an all-ones exponent with a nonzero mantissa; ordered floating `!=` is not a portable NaN test | Planned |
| `std.fmt.allocPrint`, `bufPrint`, writer `.print`, format tuples | diagnostics, mangling, IR/object text, CLI | **general formatting and heterogeneous varargs are deferred**: use `itoa`/`utoa`, concat, specialized decimal/hex/padding helpers, and separate typed writer functions | Deferred |
| `std.fmt.parseInt`, `parseFloat` | numeric lexer/reader conversion | follow-on checked parsers over `[]u8`; integer parsing is straightforward, while full floating parsing is a library task | Planned |
| `std.Io.Writer`, `std.Io.File.Writer`, `std.Io.Writer.fixed` | buffered IR/diagnostic output over caller storage | a custom writer struct with byte-slice storage, a position, and typed write functions | Planned |
| `std.Io.Writer.Allocating` | buffered output with owned growth | deferred together with the growable byte-array container; use a fixed writer or explicit raw-buffer owner initially | Deferred |
| `std.debug.assert` | invariant checks | `if (!condition) { panic(...) }`, or `@assert` for comptime conditions | ✅ |
| `std.debug.panic`, `std.log.info` | fatal diagnostics/tracing | `panic` for fatal paths; structured logging is host tooling and not required for compilation | Planned |
| `std.debug.print` | diagnostics and tests | stderr runtime writes plus specialized formatting; general formatted printing remains deferred | Deferred |
| `std.process.exit` | CLI termination | `wfr_std_exit` followed by `unreachable` when required by return typing | ✅ |
| `std.Io` standard streams, `read`/`write` calls | CLI and runtime IO | `wfr_std_read`/`wfr_std_write` for descriptors 0/1/2 | ✅ |
| `std.Io.Dir`, `std.Io.File`, and returned directory/file objects | `cwd`, `access`, `createDirPath`, `createDirAbsolute`, `createFile`, `close`, `deleteFile`, `deleteFileAbsolute`, `openDir`, `openDirAbsolute`, `openFile`, `readFileAlloc`, `realPath`, `statFile`, `writeFile`, `copyFileAbsolute`, `renameAbsolute`, `writePositionalAll`, reader/writer construction, directory iteration/`Iterator.next`, and delete trees; `OpenError` becomes a concrete error enum | **filesystem API is deferred** to a runtime/platform module; the core frontend can remain a pure source-to-IR transform, but a complete self-hosted ore needs this follow-on API | Deferred |
| `std.fs.path` and `std.fs.max_path_bytes` | `basename`, `dirname`, `stem`, `join`, `resolveAlloc`, separators, absolute-path checks | platform-aware path helpers over slices; filesystem calls themselves remain deferred | Planned |
| `std.process.Init`, `Child`, `spawn`, executable-path lookup | ore run/test/smelt/update | **subprocess and executable-discovery APIs are deferred** host facilities; they are not language prerequisites | Deferred |
| `std.Io.sleep`, `Duration` | updater retry/polling | deferred host timing facility; no core compiler dependency | Deferred |
| `std.http.Client` | ore self-update download | deferred networking; exclude self-update from the initial compiler port | Deferred |
| `std.json.parseFromSliceLeaky` | release metadata | deferred JSON library; exclude self-update | Deferred |
| `std.compress.flate`, `std.zip`, `std.tar` | release archive extraction | deferred compression/archive libraries; exclude self-update | Deferred |
| `std.testing.allocator`, `expect*`, `testing.io` | unit tests everywhere | source tests plus regions, explicit assertion helpers, and runtime IO; these are test-library rewrites, not production syntax gaps | Planned |
| `std.testing.tmpDir` | object/link tests | deferred filesystem test support; use checked-in byte fixtures or a host test harness initially | Deferred |
| `std.testing.fuzz`, `std.testing.Smith` | stock fuzz scaffolds in both executable `main.zig` files | deferred fuzzing framework; these scaffolds are not part of the compiler pipeline | Deferred |

### Container and formatting rationale

The initial bootstrap exercise does not need a general-purpose standard library. A complete
compiler port does need growable arrays and maps, so those are explicit **follow-on library
work**, not silent assumptions and not new syntax requirements. Their lowest level can be
built from the audited raw-buffer representation: `{ address: usize, len: usize, capacity:
usize }`, allocation through `wfr_std_alloc`, element access through checked `unsafe`
references, and value-oriented `Result` returns.

General Zig formatting combines comptime format-string parsing, heterogeneous tuples,
varargs-like generic arguments, padding, floating rendering, and writer dispatch. That is a
library subsystem, not a prerequisite for the language surface. Compiler diagnostics can use
small typed writers and the existing integer/string helpers until that subsystem exists.

## 7. Explicitly deferred direct language facilities

The following direct Zig facilities appeared (or are needed to interpret an observed idiom)
but are intentionally not additions to the frozen Wolframite surface. The port action in the
earlier tables is authoritative.

| Direct facility | Why deferred | Binding port rule |
|---|---|---|
| Extern varargs and general varargs generics | large ABI/type-system surface; no scanned production extern requires it | specialized typed functions and runtime calls |
| Arbitrary-width integer types and wrapping-operator spellings | fixed 8/16/32/64-bit types cover the implementation with helpers | masks, range checks, explicit modular helpers |
| Source-level `f16` for the initial port | the backend IR kind exists, but the current source resolver does not admit it | use explicit half-float bit routines; enable source `f16` only after a conformance fix |
| Integer-to-enum casts and non-exhaustive enum handles | closed source enums and arbitrary integer handles model different invariants | validated handle constructors or `u32` fields |
| Explicit enum discriminants | ordinary source enums need identity, not object-file numbers | separate typed constants for external encodings |
| Packed structs/unions and host-layout byte casts | explicit serialization is deterministic, endian-correct, and avoids alignment traps | byte arrays plus read/write helpers |
| General enum/error reflection beyond the six comptime builtins | the comptime builtin roster is intentionally closed | explicit match/name tables |
| Anonymous tuples and field-default syntax | named aggregates make layout and substitution explicit | named structs/arrays and constructors |
| Raw `undefined` initialization | conflicts with checked initialization and would hide uninitialized reads | definite assignment or zero/fill initialization |
| Element-const pointers/slices and `@constCast` | ownership/read-only API boundaries can be expressed without a second const system | read-only conventions or `&[]T`; make genuinely mutable storage `&mut` |
| Safe construction of slices from arbitrary pointer/length pairs | a safe constructor cannot establish allocation provenance | custom raw buffers with checked `unsafe` access; ordinary slices from arrays |
| Value-yielding labeled blocks and `for ... else` | helpers and `Option`/`Result` make the control transfer explicit | extract a helper or track the result |
| Guaranteed `inline` expansion | an optimization hint, not required semantics | ordinary/comptime loops; optimization remains follow-on work |
| General comptime array concatenation and array repetition | fixed arrays, loops, and comptime functions cover actual construction sites | explicit generation/fill |
| Additional numeric separators, multiline strings, and `\xNN` escapes | lexical conveniences, not additional expressive power | normalize literals during the port |

The direct source-level `f16` spelling is **not** marked ✅ merely because the backend has an
`f16` IR kind. Its current frontend resolver gap must be fixed or avoided with explicit bit
routines before a port depends on it.

## 8. Backend and ABI boundary

The audit also checked that the Zig-only in-process API is not an unmapped dependency for the
port:

| Zig-side capability | Wolframite-facing boundary | Delivery | Status |
|---|---|---|---|
| Construct IR through `api.Context` | emit versioned deterministic `.wfir` text | `wfr_abi` format | ✅ |
| Parse/verify IR and emit objects | Tungsten reader, verifier, and object emission behind the same text boundary | `wfr_abi` reader | ✅ |
| Consume IR without the Wolframite frontend | ore `.wfir` assemble/link path | frontend-independent pipeline | ✅ |
| Internal aggregate calling conventions | documented bulk-copy, sret, and register-class rules | aggregate ABI features; R54–R56 | ✅ |
| Runtime symbol linkage | extern declarations and documented `wfr_std_*` symbols resolved by Ferro | runtime contract and `wfr_abi` object rules | ✅ |
| Direct ELF/COFF byte emission in Zig | a Wolframite implementation can use the explicit byte-serialization rewrites above; existing binaries can always be driven through `.wfir` | arrays, unsafe memory operations, `wfr_abi` | Planned |

## 9. Coverage conclusion

- Every observed Zig builtin is mapped in §5.
- Every observed construct family, including the less frequent low-level forms, has a row in
  §§2–4.
- Every observed standard-library dependency has a replacement or an explicit deferred
  disposition in §6.
- **Zero constructs are unmapped.** The supported rows and planned rewrites use features that
  have already landed; all remaining direct facilities are listed as deferred with rationale.
- The bootstrap-scale program should restrict itself to ✅ rows and to planned rewrites whose
  supporting helpers are included in that program. It should not depend on deferred containers,
  general formatting, host filesystem/process APIs, networking, or fuzzing.

This establishes language-surface readiness for a bootstrap port. It does not declare the
Wolframite standard library or the complete ore host-tooling port finished.

## Appendix A. File coverage ledger

The following paths are the complete scan set; no file in the selected roots was skipped.

- **`compiler/`**: `codegen/lower.zig`, `codegen/string.zig`, `diagnostics.zig`,
  `fmt.zig`, `formatter.zig`, `lexer/lexer.zig`, `lexer/token.zig`,
  `link_description.zig`, `parser/ast.zig`, `parser/parser.zig`, `prelude.zig`,
  `root.zig`, `semantic/definite_init.zig`, `semantic/generics.zig`,
  `semantic/module_graph.zig`, `semantic/move_check.zig`, `semantic/resolve.zig`,
  `semantic/scope.zig`, `semantic/typecheck.zig`, `semantic/types.zig`, `smeltfile.zig`.
- **`src/`**: `main.zig`, `root.zig`, `ore/compile.zig`, `ore/disasm.zig`, `ore/link.zig`,
  `ore/main.zig`, `ore/manifest.zig`, `ore/update.zig`, `ore/wfir.zig`.
- **`libs/backend/src/`**: `api.zig`, `check_codegen.zig`, `closure_tests.zig`,
  `codegen.zig`, `disasm.zig`, `ferro.zig`, `ferro_elf.zig`, `ferro_pe.zig`,
  `ferro_reader.zig`, `ferro_reloc.zig`, `ferro_resolver.zig`, `ferro_types.zig`,
  `ir.zig`, `main.zig`, `obj_elf.zig`, `obj_pe.zig`, `reader.zig`, `root.zig`,
  `sim.zig`, `verify_ir.zig`.
