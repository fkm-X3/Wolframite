# Compiler and IR coverage audit

This audit checks that source syntax and serialized IR have explicit handled, contextual,
structural, or rejected paths. Its executable inventories are authoritative: adding an AST
node or IR opcode without classifying it fails the corresponding test.

## 1. Source AST

`compiler/coverage.zig` classifies every tag in `ast.Node` for both typechecking and lowering.
The inventory currently covers **55 node kinds**, each exactly once.

| Disposition | Meaning |
|---|---|
| `handled` | The pass has a direct implementation for the node in its ordinary position. |
| `contextual` | A parent handles the node, or validity depends on statement/type/comptime position. |
| `structural` | The node organizes other nodes and intentionally has no independent runtime action. |
| `rejected` | Runtime use is invalid and produces a diagnostic; comptime/type use may remain valid. |

Typechecking no longer treats an unrecognized value-position node as `void`. Lowering has an
explicit expression case or rejection for every AST tag. Recovery may construct a sentinel IR
value after a diagnostic, but a diagnostic is mandatory and compilation cannot succeed through
that path.

The same file contains **41 negative source tests**. They pin the diagnostic phase and message
for parser, semantic, and lowering failures, including unary operands, match guards, range
bounds, arrays/slices, strict widths, references and `unsafe`, globals, comptime, regions,
moves, functions, closures, casts, and loop control. R69–R69b in `docs/semantics.md` define the
additional rules established by this sweep.

## 2. Tungsten IR

`libs/backend/src/coverage.zig` classifies every `ir.Opcode` exactly once. The inventory
currently covers **61 opcodes** and records:

- whether the instruction produces an SSA value and whether it terminates a block, checked
  directly against `Instruction.producesValue` and `Instruction.isTerminator`;
- generic or opcode-specific verification coverage;
- simulator support, with `extern_call` as the sole intentional `ExternalCallUnimplemented`
  stop; and
- native x86-64 lowering coverage.

Generic verification includes operand slots, value results, block termination, and predecessor
rules. Table switches, conversions, and phi nodes additionally have opcode-specific checks.
Existing builder, printer/reader round-trip, verifier, simulator, and object-code tests provide
the behavioral coverage behind these dispositions.

The simulator has an optional instruction budget so audit and fuzz-style callers can bound
execution. SSA slots and byte-addressed memory are independent, and call-entry/return rebuilds
function-specific block and value-type maps, with branch targets resolved through each block's
physical `first_inst` rather than label order. Focused regressions cover the budget,
alloca/store pointer identity, deterministic aggregate memory, non-contiguous block layout,
and branching inside callees.

## 3. Example-wide verification and simulation

The ore test in `src/ore/compile.zig` processes every top-level `examples/*.wfr` entry plus
`examples/bootstrap/main.wfr`. For each entry it:

1. compiles textual IR and a native relocatable object;
2. parses the IR back through `wfr_abi` and runs `verify_ir` over every function;
3. records the opcodes present in real lowered examples;
4. runs `main` in the IR simulator with a 1,000,000-instruction budget when a main exists; and
5. requires the parsed IR to emit byte-identical object bytes.

Normal return, an intentional `Trap`, `ExternalCallUnimplemented`, and the instruction budget
are valid simulator stop conditions. Any other simulator error fails with the example path and
executed-instruction count. The test also requires broad example and opcode counts so an empty
or accidentally skipped sweep cannot pass.
