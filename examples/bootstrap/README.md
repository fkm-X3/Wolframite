# Bootstrap calculator

A small, multi-module language implementation written entirely in Wolframite. It includes a
byte lexer, a recursive-descent/Pratt parser, a flat AST made of structs, a recursive evaluator,
and an interactive REPL over the runtime's standard input and output contract.

## Grammar

An input line contains one or more statements separated by semicolons:

```text
statement  := "let" NAME "=" expression | NAME "=" expression | expression
expression := unary (binary unary)*
unary      := ("+" | "-" | "!")* primary
primary    := NUMBER | NAME | "(" expression ")"
```

Binary operators, from lowest to highest precedence, are `||`, `&&`, `==`/`!=`, comparisons,
`+`/`-`, and `*`/`/`/`%`. Decimal, `0x` hexadecimal, and `0b` binary integers are supported.
Values are signed 64-bit integers; zero is false and nonzero is true. `&&` and `||` short-circuit.
Division or remainder by zero, unknown names, and assignment to an undeclared name are reported
without terminating the REPL.

The REPL also understands `:help`, `:env`, `:stats`, `:clear`, and `:quit`.

## Implementation map

- `lexer.wfr` scans source slices into fixed token columns and uses a captured closure for radix
  validation.
- `parser.wfr` builds indexed AST nodes through recursive-descent statements and Pratt expressions.
- `ast.wfr` owns checked node/root storage and node constructors.
- `evaluator.wfr` recursively evaluates nodes, propagates scalar `Result` errors with `?`, and keeps
  a persistent 16-variable environment.
- `console.wfr` reads one byte at a time into a checked 512-byte line buffer.
- `errors.wfr` turns scalar diagnostic codes into user-facing text.
- `main.wfr` implements the labeled REPL loop and commands.

The fixed limits are 96 tokens, 128 AST nodes, and 24 statements per line. These deliberate limits
avoid any dependency on growable container libraries. Comptime-computed capacities, arrays, slices,
regions, globals, casts, closures, modules, and labeled loops all participate in the implementation.

## Build, run, and verify

From the repository root:

```sh
zig build ore -- build examples/bootstrap/main.wfr
zig build ore -- run examples/bootstrap/main.wfr
```

Run the source tests across the import graph with:

```sh
zig build ore -- test examples/bootstrap/main.wfr
```

`golden.in` and `golden.out` contain the deterministic input and expected output. To capture and
compare a run on Windows:

```powershell
cmd /c "zig build ore -- run examples/bootstrap/main.wfr < examples\bootstrap\golden.in > wfr-bin\bootstrap.actual"
git diff --no-index -- examples/bootstrap/golden.out wfr-bin/bootstrap.actual
```

The equivalent POSIX input redirection is:

```sh
zig build ore -- run examples/bootstrap/main.wfr < examples/bootstrap/golden.in > wfr-bin/bootstrap.actual
git diff --no-index -- examples/bootstrap/golden.out wfr-bin/bootstrap.actual
```

A successful comparison produces no diff.
