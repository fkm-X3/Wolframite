# wfr_abi textual IR, version 1

`wfr_abi` is the frontend-independent boundary to Tungsten. A frontend emits a
serialized module; Tungsten verifies that module and lowers it to x86-64 machine
code and a relocatable object. The Zig `api.Context.print` method is the
canonical writer for this format.

The recommended file extension is **`.wfir`**.

This document is normative for the textual module format. Object-file layout,
linker behavior, Wolframite source-level mangling, and runtime symbol contracts
are specified separately.

## 1. Version and compatibility

- The first line is exactly `wfr_abi 1`.
- Version 1 files use the `.wfir` extension and contain one module.
- Readers must reject a missing header or an unsupported version before
  interpreting the remainder of the file.
- The format version must increase for an incompatible change to a production,
  opcode, type, target, index rule, or canonical spelling. A reader must not
  silently interpret a newer version as version 1.
- Keywords, opcode names, and type names are lowercase and case-sensitive.
- Version 1 has no comment syntax. Blank lines occur only as section separators
  in canonical output.

`api.wfr_abi_version` and `ir.wfr_abi_version` expose the writer's version as a
`u32`.

## 2. Canonical bytes and determinism

Canonical output is ASCII with LF (`0a`) line endings, regardless of host
platform. Non-ASCII string data is escaped, so it never affects the file's text
encoding.

For contexts with equivalent module contents, repeated calls to `print` and
calls on independently constructed contexts produce byte-identical output. The
writer achieves this by:

1. emitting the header and target first;
2. emitting types, externs, globals, functions, blocks, instructions, operands,
   and relocation entries in their stored declaration order;
3. using decimal indices rather than addresses or hash-map iteration order;
4. using signed decimal for integer constants and fixed-width hexadecimal for
   floating-point bit patterns;
5. using the escaping and whitespace rules in this document; and
6. never embedding timestamps, allocation addresses, random identifiers, or
   host-specific paths.

A writer need not canonicalize declaration order. Reordering declarations can
change their indices and therefore changes the serialized module.

## 3. Lexical conventions

The grammar below uses quoted literals, `[ optional ]`, `{ repetition }`, and
`a | b`. Whitespace shown in a production is significant in canonical output.

```ebnf
newline        = "\n" ;
uint           = digit, { digit } ;
int            = [ "-" ], digit, { digit } ;
hex            = "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7"
               | "8" | "9" | "a" | "b" | "c" | "d" | "e" | "f" ;
hex64          = "0x", hex, hex, hex, hex, hex, hex, hex, hex,
                       hex, hex, hex, hex, hex, hex, hex, hex ;
digit          = "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" ;
letter         = "a"…"z" | "A"…"Z" ;
symbol-start   = letter | "_" | "." | "$" ;
symbol-rest    = symbol-start | digit | "-" ;
symbol         = symbol-start, { symbol-rest } ;
type-ref       = "%t", uint ;
value-ref      = "%", uint ;
block-ref      = "bb", uint ;
function-ref   = "@fn", uint ;
global-ref     = "@", symbol ;
```

A symbol must match `symbol`; arbitrary byte strings are not valid symbol names
in version 1. Function, global, and extern names occupy separate namespaces.
All references must resolve within their corresponding table or definition set.

Integer ranges are those of the corresponding IR fields: indices, counts,
alloca sizes, and data bytes are unsigned; data bytes must fit `u8`, type widths
must fit `u16`, relocation offsets must fit `u64`, and signed immediates must
fit `i64`. Decimal output has no leading `+` and no unnecessary leading zeroes.
Hexadecimal output uses lowercase digits.

### 3.1 String literals

String literals represent bytes, not Unicode scalar values:

```ebnf
string-literal = '"', { string-byte }, '"' ;
string-byte    = printable-ascii | escape ;
escape         = '\\"' | "\\\\" | "\\n" | "\\r" | "\\t"
               | "\\0" | "\\x", hex, hex ;
```

Canonical escaping is bytewise:

| Byte value | Output |
|---|---|
| `22` (`"`) | `\"` |
| `5c` (`\`) | `\\` |
| `0a` | `\n` |
| `0d` | `\r` |
| `09` | `\t` |
| `00` | `\0` |
| other printable ASCII `20`…`7e` | the byte itself |
| every other byte | `\xhh`, with exactly two lowercase hex digits |

A `string` global's literal contains its payload bytes only. Object emission
adds the global's implicit trailing NUL; that terminator is not printed.

## 4. Module structure

```ebnf
module          = header, newline,
                  [ type-section ],
                  [ extern-section ],
                  [ global-section ],
                  { function-decl } ;

header          = "wfr_abi 1", newline, "target ", target, newline ;
target          = "linux_x86_64" | "windows_x86_64" ;

type-section    = type-decl, { type-decl }, newline ;
type-decl       = "type ", type-ref, " = ", type-definition, newline ;

extern-section  = extern-decl, { extern-decl }, newline ;
extern-decl     = "extern ", symbol, newline ;

global-section  = global-decl, { global-decl }, newline ;
```

The target selects both the calling convention and object format:

| Target | Calling convention | Relocatable object |
|---|---|---|
| `linux_x86_64` | System V x86-64 | ELF64 |
| `windows_x86_64` | Win64 x86-64 | PE/COFF |

An empty module consists of the two header lines followed by one blank line.
Each nonempty type, extern, and global section is followed by one blank line.
Each function, including the last, is followed by one blank line.

## 5. Types

Type declarations are numbered sequentially from zero in printed order. `%tN`
always refers to declaration `N`; it is not an SSA value.

```ebnf
type-definition = "void"
                | "bool"
                | signed-int-type
                | unsigned-int-type
                | float-type
                | pointer-type
                | function-type
                | fn-value-type ;

signed-int-type = "i", uint ;
unsigned-int-type = "u", uint ;
float-type      = "f16" | "f32" | "f64" ;
pointer-type    = "ptr ", type-ref ;
function-type   = "fn(", [ type-list ], ") -> ", type-ref ;
type-list       = type-ref, { ", ", type-ref } ;
fn-value-type   = "fn_value ", type-ref ;
```

Examples:

```text
type %t0 = void
type %t1 = i32
type %t2 = ptr %t1
type %t3 = fn(%t1, %t2) -> %t1
type %t4 = fn_value %t3
```

`bool` is the IR Boolean type. `iN` and `uN` are signed and unsigned `N`-bit
integers. `ptr` records its element type. `fn(...) -> T` is a function signature.
`fn_value S` is the 16-byte `{ fn_ptr, env_ptr }` record whose visible signature
is the function type `S`; the hidden environment parameter is not repeated in
`S`.

Duplicate type declarations are legal and retain distinct indices. This is
necessary for serialized output to reproduce the context's type table exactly.

## 6. Externs and globals

Extern declarations are numbered from zero in declaration order. Their names
must be unique. An `extern_call` names the external symbol directly; it does not
use its numeric index in the text.

### 6.1 Globals

```ebnf
global-decl     = string-global | data-global | fn-array-global ;
string-global   = "global ", global-ref, " = string ", string-literal, newline ;
data-global     = "global ", global-ref, " = ", mutability, "data ",
                  byte-list, [ " reloc ", relocation-list ], newline ;
mutability      = "const " | "mut " ;
byte-list       = "[", [ uint, { ", ", uint } ], "]" ;
relocation-list = "[", [ relocation, { ", ", relocation } ], "]" ;
relocation      = uint, ":", global-ref ;
fn-array-global = "global ", global-ref, " = fn_array ",
                  "[", [ function-list ], "]", newline ;
function-list   = function-ref, { ", ", function-ref } ;
```

- `string` stores immutable, NUL-terminated literal storage.
- `const data` and `mut data` store exactly the listed bytes. An empty byte list
  is `[]`.
- A relocation `offset:@global` patches an address of `global` at the given byte
  offset within the data image. Relocations retain their printed order.
- `fn_array` stores one function address per entry, in list order. `@fnN` refers
  to the function declared at ordinal `N`, not to a function literally named
  `fnN`.

Examples:

```text
global @message = string "hello\n"
global @descriptor = const data [0, 0, 0, 0, 0, 0, 0, 0] reloc [0:@message]
global @counter = mut data [0, 0, 0, 0, 0, 0, 0, 0]
global @helpers = fn_array [@fn0, @fn1]
```

## 7. Functions, blocks, and SSA values

```ebnf
function-decl   = "fn @", symbol, "() {", newline,
                  "  .return-type ", type-ref, newline,
                  "  .param-count ", uint, newline,
                  { basic-block },
                  "}", newline, newline ;
basic-block     = "  ", block-ref, ":", newline,
                  { "    ", instruction, newline } ;
```

The empty parentheses are fixed function-definition syntax; parameter types are
not part of a function definition in the in-memory IR. `.return-type` gives the
function's return `TypeIdx`, and `.param-count` gives its parameter count. Both
directives are mandatory, appear in that order, and precede every block.

Blocks and functions are numbered from zero in declaration order. A block label
is local to its function. Block declaration order need not match physical
instruction-array order: each block owns a contiguous instruction range, but
those ranges can be non-monotonic in printed block order. Explicit result slots
anchor ranges containing values; non-value-only blocks can occupy the remaining
gaps. Readers must preserve these ranges rather than compacting instructions in
printed order.

Parameters occupy value slots `%0` through `%(param-count - 1)`. If an
instruction at function-wide instruction index `I` produces a value, its result
is:

```text
%(param-count + I)
```

The instruction index counts **every** instruction, including `store`, branches,
returns, and traps, which produce no value. Consequently, result numbers can
have gaps. The explicit result on the left of `=` must equal this computed slot.

Every typed instruction ends in ` : %tN`. The suffix records the instruction's
`type_idx`; for a value-producing instruction it is the result type, and for
`store` it describes the stored value. Control-flow instructions, returns, and
traps have no suffix and use type index zero when reconstructed.

## 8. Instructions

In the forms below, `%r` denotes the required result assignment for opcodes
marked “value”. `args` is a possibly empty comma-separated list of SSA values,
and `targets` is a nonempty comma-separated list of block references.

### 8.1 Constants and arithmetic

| Opcode | Body after the optional `%r = ` prefix | Value | Typed |
|---|---|---:|---:|
| `iconst` | `iconst int` | yes | yes |
| `fconst` | `fconst hex64` | yes | yes |
| `add` | `add %a, %b` | yes | yes |
| `sub` | `sub %a, %b` | yes | yes |
| `mul` | `mul %a, %b` | yes | yes |
| `sdiv` | `sdiv %a, %b` | yes | yes |
| `udiv` | `udiv %a, %b` | yes | yes |
| `srem` | `srem %a, %b` | yes | yes |
| `urem` | `urem %a, %b` | yes | yes |
| `and` | `and %a, %b` | yes | yes |
| `or` | `or %a, %b` | yes | yes |
| `xor` | `xor %a, %b` | yes | yes |
| `shl` | `shl %a, %b` | yes | yes |
| `shr` | `shr %a, %b` | yes | yes |
| `fadd` | `fadd %a, %b` | yes | yes |
| `fsub` | `fsub %a, %b` | yes | yes |
| `fmul` | `fmul %a, %b` | yes | yes |
| `fdiv` | `fdiv %a, %b` | yes | yes |

`iconst` prints the signed decimal interpretation of its exact 64-bit two's
complement payload. `fconst` prints exactly 16 hexadecimal digits after `0x`.
Those digits are the raw 64-bit constant payload, so negative zero, infinities,
and NaN payloads round-trip without host floating-point formatting or parsing.

### 8.2 Comparisons

```ebnf
icmp-predicate = "eq" | "ne"
               | "slt" | "sle" | "sgt" | "sge"
               | "ult" | "ule" | "ugt" | "uge" ;
fcmp-predicate = "oeq" | "one" | "olt" | "ole" | "ogt" | "oge" ;
```

| Body | Value | Typed |
|---|---:|---:|
| `icmp icmp-predicate %a, %b` | yes | yes |
| `fcmp fcmp-predicate %a, %b` | yes | yes |

The comparison predicate is part of the opcode spelling, not a type or an SSA
operand.

### 8.3 Control flow

| Opcode | Complete instruction | Value | Typed |
|---|---|---:|---:|
| `br` | `br bbN` | no | no |
| `cond_br` | `cond_br %condition, bbTrue, bbFalse` | no | no |
| `table_switch` | `table_switch %value, int, [targets]` | no | no |
| `ret` | `ret %value` | no | no |
| `ret_void` | `ret_void` | no | no |
| `trap` | `trap` | no | no |

`table_switch %v, first, [bb0, bb1, …]` jumps to the target at index `v - first`.
The table covers one contiguous signed-integer range; an out-of-range value
traps. `first` is an `i64` decimal immediate. Canonical lists contain comma and
one space between entries. `trap` is a terminator and emits the processor trap.

### 8.4 Calls

| Opcode | Body after `%r = ` | Value | Typed |
|---|---|---:|---:|
| `call` | `call @fnN(args)` | yes | yes |
| `call_ptr` | `call_ptr %callee(args)` | yes | yes |
| `extern_call` | `extern_call symbol(args)` | yes | yes |

Examples:

```text
%2 = call @fn0(%0, %1) : %t1
%3 = call_ptr %2(%0) : %t1
%4 = extern_call wfr_std_write(%0, %1) : %t3
```

Calls have result slots even when their type is `void`; this preserves the IR's
instruction-index numbering rule. `call_ptr` calls through a `fn_value` record
and supplies its environment pointer according to the internal calling
convention. `extern_call` resolves `symbol` in the extern declaration set and
uses no hidden environment argument.

### 8.5 Memory and addresses

| Opcode | Body after the optional `%r = ` prefix | Value | Typed |
|---|---|---:|---:|
| `alloca` | `alloca` or `alloca uint` | yes | yes |
| `load` | `load %pointer` | yes | yes |
| `store` | `store %pointer, %value` | no | yes |
| `ptr_add` | `ptr_add %pointer, %byte_offset` | yes | yes |
| `malloc` | `malloc %size` | yes | yes |
| `global_addr` | `global_addr @symbol` | yes | yes |
| `func_addr` | `func_addr @fnN` | yes | yes |

`alloca` without an immediate requests the default slot allocation. The optional
immediate is an explicit byte size. `ptr_add` uses an unscaled byte offset.
`global_addr` resolves by global name; `func_addr` resolves by function ordinal.

### 8.6 Conversions

Every conversion has one SSA source operand, produces a value, and carries a
result type suffix:

```text
%r = sext %value : %tN
%r = zext %value : %tN
%r = trunc %value : %tN
%r = fptosi %value : %tN
%r = sitofp %value : %tN
%r = fptrunc %value : %tN
%r = fpext %value : %tN
%r = inttoptr %value : %tN
%r = ptrtoint %value : %tN
%r = bitcast %value : %tN
```

The source type comes from the source value's definition. The verifier applies
the opcode-specific category, width, and equal-size rules; the textual reader
must not infer or replace the explicit result type.

### 8.7 Phi nodes

```ebnf
phi-instruction = value-ref, " = phi ",
                  incoming, { ", ", incoming },
                  " : ", type-ref ;
incoming        = "[ ", value-ref, ", ", block-ref, " ]" ;
```

Example:

```text
%4 = phi [ %1, bb1 ], [ %2, bb2 ] : %t1
```

Each pair selects a value for a predecessor block. Incoming pairs retain their
printed order. Phi type suffixes follow the same rule as other typed
instructions.

## 9. Complete example

```text
wfr_abi 1
target linux_x86_64

type %t0 = void
type %t1 = i32

fn @main() {
  .return-type %t1
  .param-count 0
  bb0:
    %0 = iconst 42 : %t1
    ret %0
}

```

This defines function ordinal `@fn0`, one `i32` constant in `%0`, and a return
of that value. There are no extern or global sections. The type named `%t0` is
unused here; as with all declarations, unused entries remain in canonical
output so indices are preserved.

## 10. Reader requirements

A conforming reader reconstructs the target, type table, extern table, globals,
functions, block membership, instruction opcodes, operand payloads, and explicit
type indices. After parsing it must run Tungsten IR verification before object
emission. In particular, a reader must not:

- renumber types, functions, blocks, or SSA values for convenience;
- compact non-contiguous block instruction ranges into printed block order;
- deduplicate types or declarations;
- infer omitted function metadata;
- parse `fconst` through a host decimal floating-point formatter;
- treat `@fnN` as a symbol name rather than a function ordinal;
- assign result numbers without counting non-value instructions; or
- silently accept an unsupported format version.

Syntactically valid text can still be semantically invalid IR. Verification
errors are distinct from syntax errors and do not relax the canonical writer
rules above.

## 11. Tungsten reader API

The Zig module exposes the reader as `Tungsten.reader`:

```zig
const parsed = try Tungsten.reader.parse(gpa, source, &diagnostic);
defer parsed.deinit();
const object_bytes = try parsed.emitObject();
```

`parse` preserves the serialized tables and indices and runs `verify_ir` before
returning the `api.Context`. `Tungsten.reader.emitObject(gpa, source,
&diagnostic)` combines parsing and object emission when the context itself is
not needed. The caller owns the returned context or object bytes.

`error.MalformedInput` reports lexical or grammatical errors. `Diagnostic.kind`
is `.syntax`, and `line` and `column` are one-based byte positions.
`error.VerificationFailed` reports unresolved references or `verify_ir`
failures with kind `.verification`; a verifier-originated diagnostic may have
zero line and column because it describes the reconstructed module rather than
one token. Allocation and object-emission errors retain their normal Zig error
values. Passing `null` instead of a diagnostic pointer is supported when error
names alone are sufficient.
