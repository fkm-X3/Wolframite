# Wolframite Syntax Specification

The implemented, frozen grammar for the functional-imperative language. The header table
below ties each surface feature to the language constraint it satisfies. Features explicitly
listed as reserved or unsupported are not part of the frozen source language.

Documentation fences have a conformance contract: `wfr` contains a complete module,
`wfr-body` contains statements wrapped in a synthetic void function, and `wfr-imports` is a
multi-file entry compiled with its documented support modules. `text` is reserved for grammar,
IR, pseudocode, and intentionally invalid historical syntax. The compiler conformance test
compiles every Wolframite fence through IR verification and relocatable-object emission.

## 1. Design constraints that shape the grammar

The syntax must express:

| Constraint | Syntax consequence |
|---|---|
| **Immutable by default** | `let` (immutable binding) vs `mut` (explicit mutable); fn params immutable; assignment only to `mut` bindings |
| **No OOP class hierarchy** | no `class`, `interface`, `impl`, `Self`, vtables, hidden `this` |
| **Compile-time metaprogramming** | `comptime` expressions/blocks; comptime builtins `@name(...)` |
| **Value-oriented errors** | `Result[T, E]` / `Option[T]` sum types + `match` + postfix `?` |
| **Zero-cost functional abstractions** | fn types `fn(T) -> U`, fn-name-as-value, closures `|...|`, pipeline `|>`, prelude `compose`/`curry`/`id` |
| **No lifetime annotations** | no `'a`-style syntax anywhere |
| **Regions / explicit allocation** | `region name { ... }` arena scope; custom allocator annotations remain reserved |

## 2. Token set

The keywords `impl` and `interface` are **de-lexed**: they are no
longer keywords and re-lex as ordinary identifiers. No token grammar depends on them.

### 2.1 Keywords

```text
fn  extern  let  mut  struct  enum  return  break  continue  unreachable  if  else  while  for  in
match  import  as  defer  true  false  null  comptime  move  region  unsafe  test
```

`true`/`false` are keyword literals; `null` is the unit/null literal.

### 2.2 Punctuation & operators

```text
( ) { } [ ]                 delimiters
: ; ,                       separators
.   field access            ..  range
->  return/arrow            =>  match arm / block arrow
|>  pipeline                |   bit-or / closure delimiter
?   error propagation       &   ref / bit-and        &mut  mut ref
@   comptime builtin prefix ( '@name', '@name(args)' )
=   assignment (init / assign)    ==  !=  <  >  <=  >=
+ - * / %  <<  >>  &  |  ^  ~  !  &&  ||
+= -= *= /=                       compound assignment
```

Literal lexing: `int_literal`, `float_literal`, `string_literal` (double-quoted),
`char_literal` (single-quoted), identifiers start with a letter or `_`.

## 3. Lexical grammar

```text
identifier  ::= [a-zA-Z_][a-zA-Z0-9_]*
int_literal ::= decimal | 0x hex | 0b binary | 0o octal        (parsed base-0)
float_literal ::= digits '.' digits ( [eE] [+-]? digits )?
string_literal ::= '"' chars '"'
char_literal   ::= "'" char "'"
comment     ::= '//' to end of line
newline     ::= physical newline (significant as statement separator)
```

Newlines are statement separators (like Python, unlike C); `;` is an accepted synonym.
Inside `( )` / `[ ]` / `{ }` and between elements the parser skips newlines.

A character literal contains exactly one byte, either directly or as one of the escapes
`\n`, `\r`, `\t`, `\0`, `\\`, `\"`, or `\'`. Its type is `char`, an alias for `u8`;
multi-byte and empty character literals are semantic errors.

## 4. Surface grammar

`*` = zero-or-more, `+` = one-or-more, `?` = optional, `|` = choice.
Terminals are the tokens of §2. Non-terminals in `<...>`.

### 4.1 Program / module

```text
<module>      ::= <decl>*
<decl>        ::= <fn_decl>
                | <extern_fn_decl>
                | <test_decl>
                | <struct_decl>
                | <enum_decl>
                | <import_decl>
                | <comptime_stmt>        -- top-level comptime
                | <let_stmt>             -- top-level binding
```

A top-level `let name = value` declares a module-level constant and a top-level
`mut name: T = value` declares a module-level mutable global. Both use the same
binding syntax and namespace as local bindings. A module-level binding requires
an initializer, and that initializer must evaluate to a comptime value under
R66 (including value-producing `comptime` blocks; see R51). A local binding
shadows a global of the same name.

One file = one module; module name is derived from its path (§ `imports.wfr`).

### 4.2 Function declarations

```text
<fn_decl>     ::= 'fn' <identifier> <generic_params>? '(' <param_list> ')' <return_ty>? <fn_body>
<extern_fn_decl> ::= 'extern' 'fn' <identifier> '(' <param_list> ')' <return_ty>? ';'?
<generic_params> ::= '[' <identifier> (',' <identifier>)* ']'
<param_list>  ::= ( <param> (',' <param>)* )?
<param>       ::= <identifier> ':' <type_repr>            -- params immutable
<return_ty>   ::= '->' <type_repr>
<fn_body>     ::= '{' <stmt>* '}'                        -- block body
                | '=' <expr>                             -- single-expression shorthand,
                                                           implicit return
```

Examples (from `examples/functions.wfr`):

```wfr
fn add(a: i32, b: i32) -> i32 { return a + b }
fn double(x: i32) -> i32 = x * 2        // shorthand: implicit `return`
fn greet() { let msg = "hello" }        // no return type = void
```

No return type => unit (`void`) return.

An `extern fn` declaration introduces a function implemented outside the current module. It
has a signature but no body, cannot have generic parameters, and cannot declare `main`. A
direct extern call uses the target C ABI; an extern name is not a Wolframite fn value and
cannot be passed to a higher-order function or converted to a closure. Direct call and
pipeline-call forms are both accepted:

```wfr
extern fn wfr_std_string_len(value: String) -> i64

extern fn wfr_std_print(value: String)

fn main() -> i32 {
    if (wfr_std_string_len("extern") != 6) { return 1 }
    wfr_std_print("externs ok")
    return 0
}
```

### 4.2.1 Test declarations

```text
<test_decl>   ::= 'test' string_literal? <block>
```

A test declaration has an optional string-literal name and a void block body. Tests may use
ordinary declarations visible in their module and the runtime `assert(bool)` prelude call.
`ore test` compiles the entry's complete import graph in test mode and runs every test exactly
once: entry-module tests first, then imported modules in graph load order and declarations in
source order (R62d). A false assertion records a test failure in test mode; outside test mode,
`assert(false)` takes the ordinary fatal runtime assertion path.

```wfr
fn add(a: i32, b: i32) -> i32 = a + b

test "addition" {
    assert(add(1, 2) == 3)
}
```

### 4.3 Struct declarations (pure data)

`struct` is **data only**. There is no method syntax, no `self`, no associated
functions. Behavior lives in free functions over the struct.

```text
<struct_decl> ::= 'struct' <identifier> <generic_params>? '{' <field>+ '}'
<field>       ::= <identifier> ':' <type_repr>
```

Target for `examples/structs.wfr`:

```wfr
struct Vec2 { x: f64  y: f64 }

fn add(v1: Vec2, v2: Vec2) -> Vec2 { return Vec2{ .x = v1.x + v2.x, .y = v1.y + v2.y } }
fn len(v: Vec2) -> f64 { return v.x * v.x + v.y * v.y }
fn zero() -> Vec2 { return Vec2{ .x = 0.0, .y = 0.0 } }
```

### 4.4 Enum declarations (sum types)

```text
<enum_decl>   ::= 'enum' <identifier> <generic_params>? '{' <variant>+ '}'
<variant>     ::= <identifier> ( '(' <type_repr> (',' <type_repr>)* ')' )?
```

For example, a user-declared generic enum can define its own variant names:

```wfr
enum Choice[T] { Yes(T)   No }
```

The standard `Option[T] { Some(T), None }` and `Result[T, E] { Ok(T), Err(E) }`
declarations are provided by the prelude (§6.3) and must not be repeated in source.

### 4.5 Import declarations

```text
<import_decl> ::= 'import' <identifier> ( '::' <identifier> )* ( 'as' <identifier> )?
```

A single-component `import math` loads `math.wfr` relative to the file containing the
import. In a multi-component import, every component before the last names a subdirectory:
`import os::path` loads `os/path.wfr` beside the importing file. Imports are followed
recursively and each normalized file path is loaded once. Relative imports inside nested
modules are resolved from that module's own directory.

The import binds the module's final path component, or the name after `as`, in the
importing module's root scope. Functions, generic functions, and struct/enum type names
are used through that binding with field syntax:

```wfr-imports
import math
import os::path
import util::helpers as u

fn main() -> i32 {
    return math.abs(-5) + path.increment(1) + u.increment(1)
}
```

For this example, the support modules define `math.abs(i32) -> i32` and an
`increment(i32) -> i32` function in each of `os/path.wfr` and `util/helpers.wfr`.

Imported generic calls use the same inferred or explicit type arguments as local generics
(`u.identity(1)` and `u.identity[i32](1)`). Qualified generic types are also ordinary type
references, as in `let p: types.Pair[i32, i32] = types.make_pair(1, 2)`.

Functions and struct/enum declarations are exported by default; there is no `pub` keyword or
visibility annotation. An import makes those declarations available through its module
binding, not as unqualified names in the importer. Qualified access currently accepts type
members and direct function calls; module-global values require an exported accessor function.
Two imports that bind the same name are ambiguous and are rejected even when their paths
differ; use `as` to give them distinct names. Declarations that collide with an import binding
are also errors.

Import cycles and unreadable files are compile errors. `examples/imports.wfr` is a complete
three-file example, `examples/namespaces.wfr` exercises nested directory modules with
qualified and aliased access, and `examples/module_generics.wfr` exercises cross-module
generics and aggregate types.

`ore build` compiles the entry and every reachable imported file through one shared
emission context, and `ore run` executes that built binary. Diagnostics identify the
originating file, line, and column. `ore test` follows the same graph and runs every
test declaration in the entry and imported modules, including transitively imported
modules.

### 4.6 Statements & bindings

```text
<stmt>        ::= <let_stmt> | <return_stmt> | <break_stmt> | <continue_stmt> | <unreachable_stmt> | <expr_stmt>
                | <if_expr> | <while_expr> | <for_stmt> | <match_expr>
                | <block> | <defer_stmt>

<let_stmt>    ::= ('let' | 'mut') <name> (':' <type_repr>)? ('=' <expr>)? <terminator>
<name>        ::= identifier | '_'                       -- `_` discards
<return_stmt> ::= 'return' <expr>?                       -- no value => unit
<break_stmt>  ::= 'break' <identifier>? <terminator>
<continue_stmt> ::= 'continue' <identifier>? <terminator>
<unreachable_stmt> ::= 'unreachable' <terminator>
<expr_stmt>  ::= <expr> <terminator>
<defer_stmt>  ::= 'defer' <expr> <terminator>            -- RAII hook, runs at scope exit
<block>       ::= '{' <stmt>* '}'
<terminator>  ::= newline | ';'
```

`let` = immutable (default), `mut` = explicitly mutable. Bindings are immutable unless `mut`.
Assignment targets only `mut` bindings, apart from the initializing assignment to a binding
declared without a value. Such a delayed declaration requires an explicit type (`let x: T;`);
definite-initialization rule R46 requires every read or closure capture to be dominated by
an assignment on every reachable path. There is no `:=` token; `let name = expr` (with type
inference) is the ordinary binding form. From `examples/variables.wfr`:

```wfr-body
let x: i32 = 42        // immutable, annotated
mut y: f64 = 3.14      // mutable, annotated; `y = 2.71` allowed later
let z = x + 10         // type inferred: z: i32
```

An integer literal defaults to `i32` when no numeric type is expected. An expected integer
type instead types the literal directly, including through parentheses, unary numeric
operators, arithmetic expressions, assignment right-hand sides, call arguments, and returns.
Thus `let wide: u64 = 42` and `wide + 1` need no casts. Once an expression has a typed integer
value, no conversion is implicit: arithmetic and comparison operands must have the same width
and signedness, and assignments and returns may not narrow or otherwise convert that value.
Use `as` explicitly, as in `small as i64 + large` or `large as i32` (R53).

`usize` and `isize` are respectively the unsigned and signed integer aliases whose width
matches the target pointer width. On every currently supported x86-64 target they are
`u64` and `i64`; they can be used anywhere an ordinary integer type is accepted, including
array indices, sizes, arithmetic, and pointer roundtrips inside `unsafe` (R52a/R52b).

### 4.7 Control flow

```text
<if_expr>     ::= 'if' <expr> <block_or_if> ( 'else' ( 'if' <expr> <block_or_if> | <block> ) )?
<loop_label>  ::= <identifier> ':'
<while_expr>  ::= <loop_label>? 'while' <expr> <block>
<for_stmt>    ::= <loop_label>? 'for' <identifier> 'in' <expr> '..' <expr> <block>  -- numeric range
                | <loop_label>? 'for' <identifier> 'in' <expr> <block>              -- iterate over value
<match_expr>  ::= 'match' <expr> '{' <match_arm> (','? <match_arm>)* ','? '}'
<match_arm>   ::= <pattern> ( 'if' <expr> )? '=>' <expr>
<pattern>     ::= literal | '_' | <identifier>           -- enum variant / binding
                | <identifier> '(' <identifier> ')'     -- variant with payload
```

`if`/`while`/`for` bodies are blocks; braces are required.
Without a label, `break` exits the innermost enclosing loop and `continue` starts its next
iteration: a `while` loop rechecks its condition, and a `for` loop runs its increment before
the next condition check. Both are statements and are illegal outside a loop in the same
function or closure.

A prefix label (`outer: while ...` or `outer: for ...`) names that loop for `break outer`
and `continue outer`. A targeted statement names an enclosing loop; labels must be unique
among the enclosing loops in the same function or closure, and may be reused by sibling
loops. Label lookup does not cross a function or closure boundary. Deferred expressions in
every scope exited by labeled or unlabeled loop control run before control transfers.

`unreachable` marks a path that must never be executed. It is a statement, produces no value,
and may end a function of any return type. Reaching it executes a raw processor trap rather
than returning normally.

`if` and `match` are **expressions** (each arm/body yields a value when used as an expression).
`match` arms are delimited by newlines/commas; arms may share commas. If no arm matches, or
all matched guards fail, the program panics with `non-exhaustive match at path:line:column`
on stderr and exits with status `1`; there is no unmatched fallthrough. This panic path is
distinct from `unreachable`, which remains a raw processor trap with no message.
From `examples/control_flow.wfr`:

```wfr
fn abs(x: i32) -> i32 = if x > 0 { x } else { -x }
fn sum_range() -> i32 {
    mut s: i32 = 0
    for i in 0..10 { s = s + i }
    return s
}
```

From `examples/match.wfr`:

```wfr
fn value_or_default(opt: Option[i32]) -> i32 {
    return match opt {
        Some(v) => v,
        None => -1,
    }
}
```

### 4.8 Expressions (with precedence)

Precedence, loosest→tightest. Assumed left-associative except assignment/arrow-params.

| Level | Operators | Associativity |
|---|---|---|
| 1 pipeline | `|>` | left |
| 2 range | `..` | left |
| 3 assignment | `=` `+=` `-=` `*=` `/=` | **right** |
| 4 logical or | `\|\|` | left |
| 5 logical and | `&&` | left |
| 6 bitwise or | `\|` | left |
| 7 bitwise xor | `^` | left |
| 8 bitwise and | `&` | left |
| 9 equality | `==` `!=` | left |
| 10 comparison | `<` `>` `<=` `>=` | left |
| 11 shift | `<<` `>>` | left |
| 12 term | `+` `-` | left |
| 13 factor | `*` `/` `%` | left |
| 14 prefix | `-` `!` `~` `&` `&mut` `move` `@name` | — |
| 15 postfix | call `(...)`, index `[...]`, field `.x`, deref `.*`, as-cast `expr as T`, `?` | left |
| 16 primary | literals, identifiers, `(expr)`, `{ block }`, closure | — |

(This mirrors the parser's `Precedence` ladder in `parser.zig`.)

```text
<expr>        ::= <pipe_expr>
<pipe_expr>   ::= <assign_expr> ( '|>' <assign_expr> )*
<assign_expr> ::= <range_expr> ( assign_op <range_expr> )?          -- right assoc
<range_expr>  ::= <or_expr> ( '..' <or_expr> )?
<or_expr>     ::= <and_expr> ( '||' <and_expr> )*
<and_expr>    ::= <bit_or_expr> ( '&&' <bit_or_expr> )*
<bit_or_expr> ::= <bit_xor_expr> ( '|' <bit_xor_expr> )*
<bit_xor_expr>::= <bit_and_expr> ( '^' <bit_and_expr> )*
<bit_and_expr>::= <eq_expr> ( '&' <eq_expr> )*
<eq_expr>     ::= <rel_expr> ( ('=='|'!=') <rel_expr> )*
<rel_expr>    ::= <shift_expr> ( ('<'|'>'|'<='|'>=') <shift_expr> )*
<shift_expr>  ::= <term_expr> ( ('<<'|'>>') <term_expr> )*
<term_expr>   ::= <factor_expr> ( ('+'|'-') <factor_expr> )*
<factor_expr> ::= <unary_expr> ( ('*'|'/'|'%') <unary_expr> )*
<unary_expr>  ::= prefix_op <unary_expr> | <cast_expr>
<cast_expr>   ::= <postfix_expr> ( 'as' <type_repr> )*
<postfix_expr>::= <primary> postfix_op*
<postfix_op>  ::= '(' <arg_list> ')' | '[' <expr> ']' | '.' <identifier> | '.' '*' | '?'
<primary>     ::= int_literal | float_literal | string_literal | char_literal
                | 'true' | 'false' | 'null'
                | <identifier>                 -- incl. struct/enum type names & fn names
                | '(' <expr> ')'
                | '{' <stmt>* '}'              -- block expression
                | 'if' <expr> ...              -- if-expr, see §4.7
                | 'match' ...                  -- match-expr, see §4.7
                | <closure>                    -- see §4.11
                | <comptime_expr>
                | <region_expr>
                | <unsafe_block>               -- see §4.20
                | <struct_init>
                | <array_literal>              -- fixed-length array value, see §4.18
```

Postfix `.*` dereferences a reference. Both `&T` and `&mut T` permit reads;
assignment through the dereference requires `&mut T`:

```wfr
fn read(p: &i32) -> i32 { return p.* }
fn replace(p: &mut i32, value: i32) { p.* = value }
```

Dereferencing a non-reference is a semantic error. Plain references are non-null:
`null` is rejected wherever `&T` or `&mut T` is expected. A nullable reference is
represented as `Option[&T]`, not by assigning `null`. Shared and exclusive reference
types are distinct, so an argument's reference mutability must match the parameter.

`&` and `&mut` accept any lvalue: a local or parameter, a field, an index, a
dereference, or a parenthesized lvalue. Taking the address of a dereference yields
the pointee's address, which permits pointer-to-pointer chains:

```wfr
struct Box { value: i32 }

fn replaceIndirect(pp: &mut &mut i32, value: i32) { pp.*.* = value }

fn addresses(box: Box, p: &mut i32, text: String) {
    let field = &box.value
    let same = &p.*
    let byte = &text[0]
}
```

### 4.8.1 `as` cast expressions

```text
<expr> 'as' <type_repr>       -- e.g. `x as i64`, `ratio as u8`, `color as u64`
```

Infix `as` converts a value explicitly to a target type. It binds at the postfix
level — tighter than every binary and prefix operator — and chains
left-associatively, so `-x as u64` is `-(x as u64)` and `x as u64 as u32` is
`(x as u64) as u32`. The target is a type reference (§4.17): a type name, a
generic application, or a type constructor.

The ordinary numeric conversions (docs/semantics.md R52) are:

- **integer ↔ integer** at any width and signedness: widening sign-extends a
  signed source and zero-extends an unsigned one, narrowing truncates, and
  equal widths reinterpret the signedness;
- **integer ↔ float**, except equal-width `f32`/`f64` pairs: `sitofp`/`fptosi`;
  float→int truncates toward zero;
- **float ↔ float**: widening and narrowing between `f32` and `f64`;
- **enum → tag-integer**: reads the variant index the enum aggregate carries.

The following reinterpretations are legal only inside `unsafe` (R52a):

- **reference → `usize`/`isize`** with `ptrtoint`, and the reverse with
  `inttoptr`; other integer types are not pointer-interop targets;
- **reference → differently typed reference** with a same-width `bitcast`,
  including casts to byte references such as `&i32 as &u8`;
- **`f32`/`f64` ↔ integer of the same width** with `bitcast`, such as
  `f64 ↔ u64`. This preserves the bits rather than converting the numeric value.
  Use a different-width numeric conversion when value conversion is intended.

A pointer created from an integer or by a pointer-to-pointer bitcast is raw:
dereferencing it also requires `unsafe`, even when the pointer is carried out of
the block that created it. Everything outside the matrices above is rejected —
in particular struct, `String`, array, slice, function, and `bool` values cannot
be reinterpreted. A cast expression is an rvalue: it cannot be assigned through
or address-of'd. An ordinary numeric cast over compile-time constants folds at
compile time, so `1000 as u8` is the constant `232`; unsafe bitcasts do not fold:

```wfr
enum Color { Red Green }

let narrow = 1000 as u8        // 232 — truncation wraps modulo the width
let ratio = 3 as f64           // 3.0
let whole = 3.75 as i32        // 3 — truncates toward zero

fn castExamples(color: Color, pointer: &i32) -> u64 {
    let tag = color as u64     // the enum variant's index
    let bits = unsafe { 1.0 as u64 }       // 0x3ff0000000000000
    let restored = unsafe { bits as f64 }  // 1.0
    let address = unsafe { pointer as usize }
    let same_pointer = unsafe { address as &i32 }
    return tag
}
```

Taking the address of a literal, call result, arithmetic result, or other rvalue is
an error. `&mut` also cannot pass through a shared reference. An address of local or
parameter storage is confined to that storage's block and shorter nested blocks: it
cannot be returned or assigned into outer, global, or otherwise longer-lived storage,
including an aggregate that would carry it out of the block.

Address-of borrows use lexical scope lifetimes. Multiple `&` borrows of a binding may
coexist, but a live `&mut` borrow excludes both another `&mut` and any `&` of that same
binding. The borrow ends when its enclosing block exits, not at its last use:

```wfr
fn scopedBorrows() -> i32 {
    mut value = 1
    {
        let exclusive = &mut value
        exclusive.* = 2
    }
    let shared = &value
    return shared.*
}
```

Fields and indices conservatively borrow their root binding. Calls additionally reject
passing the same borrowed place as two `&mut` arguments, or as both `&mut` and `&`;
passing it as multiple shared arguments is valid. See `docs/semantics.md` R45.

Typed references support element-scaled arithmetic and address comparisons:

```wfr
fn advance(p: &i32, distance: i32) -> &i32 { return p + distance }

fn pointerExample() -> i32 {
    let values = [10, 20, 30, 40]
    let start = &values[0]
    let third = advance(start, 2)
    let second = third - 1
    let ordered = start < second && second < third
    let middle = values[1]  // checked indexing performs the actual access
    return middle
}
```

`p + i` and `p - i` require a reference on the left and an integer offset on the
right. The offset is scaled by the pointee's storage size, and the result preserves
the reference's pointee type and mutability. Pointer difference, `i + p`, pointer
multiplication, and compound pointer assignment are not supported. Two references
of the same type support `==`, `!=`, `<`, `>`, `<=`, and `>=`; relational operators
compare addresses in unsigned order. Arithmetic and comparisons do not themselves
access memory or check allocation bounds, and computed pointers may be passed and
returned as ordinary reference values.

Dereferencing a pointer produced by arithmetic requires an `unsafe` block. Local
aliases and assignments conservatively retain that requirement, as they do for raw
pointers created by the integer/pointer conversions and pointer bitcasts in §4.8.1.
Safe code uses array or slice indexing for memory access, retaining the corresponding
bounds checks. See `docs/semantics.md` R49/R52a.

### 4.9 Struct initializers

```text
<struct_init> ::= <type_ident> ( '[' <type_args> ']' )? '{' '.' <identifier> '=' <expr> (',' '.' <identifier> '=' <expr>)* ','? '}'
```

`Type{ .field = expr, ... }`. Generic application is implicit from context in the
initializer, e.g. `Pair{ .first = 1, .second = 2.0 }` infers `Pair[i32, f64]`.
Field order is free, unknown fields are errors, and omitted fields are zero-initialized under
R54b. At least one field is written in the current initializer syntax; bare `Type{}` is not an
empty struct initializer. Generic arguments must remain inferable from the fields that are
present. Comptime construction applies the same omission rule when the omitted field's zero
value is representable at comptime.

### 4.10 Function types

```text
<fn_type_literal> ::= 'fn' '(' <type_list> ')' '->' <type_repr>
<fn_type>         ::= <fn_type_literal>
<type_list>       ::= ( <type_repr> (',' <type_repr>)* )?
```

A fn type names the full signature: parameter types and a return type.  A fn can be
referenced by name where a value of that type is expected (fn-name-as-value):

```wfr
fn add(a: i32, b: i32) -> i32 { return a + b }

fn apply(f: fn(i32, i32) -> i32, x: i32, y: i32) -> i32 {
    return f(x, y)
}

fn main() -> i32 {
    return apply(add, 2, 3)   // 5 — `add` coerces to a fn value
}
```

A function-type literal is valid in type annotations and supported comptime type contexts. It
is not an anonymous runtime function value. Use a function name or a `|...|` closure when a
runtime value is required (R4b).

### 4.11 Closures

```text
<closure> ::= '|' ( <closure_param> (',' <closure_param>)* )? '|' <fn_body>
<closure_param> ::= <identifier> (':' <type_repr>)?
```

- Parameters are immutable; there is no `mut` parameter syntax.
- Both expression bodies (`|x| x + 1`) and block bodies (`|x| { ... }`) are legal.
- Captured bindings come from the enclosing scope **by value**. The compiler composes a
  capture record (`env`) and a fn-value record through runtime allocation; inside a region they
  use the active arena. Assignments in the lifted body affect fresh local copies, never the
  outer bindings.
- Escaping closure records inside a region use the outer-placement rule R65b so they cannot
  dangle when the active arena resets.

Example (`examples/closures.wfr`):

```wfr
fn main() -> i32 {
    let base = 10
    let add_base = |x| x + base          // captures `base` by value into its env
    return add_base(5)                    // 15
}

fn make_adder(base: i32) -> fn(i32) -> i32 {
    return |x| x + base                    // closure with captured env, returned
}
```

Nested closures capture up through each env. `fn(...)->...` types are closure-compatible:
a closure `|x| e` coerces to `fn(T) -> U` (its env is the captured set).

### 4.12 Pipeline

```text
<pipe_expr> ::= expr '|>' expr
```

`lhs |> rhs` threads `lhs` as an implicit argument into a call/closure on the rhs
(binding at precedence level 1, loosest). Canonical forms (finalized; `docs/semantics.md`
R30):

```wfr
fn speak(d: i32) -> i32 = d
fn add(v1: i32, v2: i32) -> i32 = v1 + v2

fn pipelineForms(d: i32, v1: i32, v2: i32) -> i32 {
    let spoken = d |> speak              // speak(d)
    let with_hole = v1 |> add(_, v2)     // add(v1, v2)
    let prepended = v1 |> add(v2)        // also add(v1, v2)
    return spoken + with_hole + prepended
}
```

With a single `_`-hole the piped value replaces the hole; without a hole it prepends as
argument 0; against a bare fn name it is application. `|>` is the syntactic form of the
prelude `pipe(x, f)` (R30f), which is the first-class form. A trailing `?` applies after
the pipeline desugaring: `x |> f()?` means `(x |> f())?`, and each propagated stage in a
chain feeds its success payload into the next stage.

### 4.13 Error propagation `?`

`postfix_expr ::= primary postfix_op*`, and `'?'` is a postfix op:

```text
expr '?'    -- postfix, tightest binding (with calls/index/field)
```

`x?` unwraps `Result[T, E]`/`Option[T]` in expression position: on `Err`/`None` it
returns early from the enclosing fn or closure (branch-to-return at codegen); on
`Ok(v)`/`Some(v)` it evaluates to `v`. The enclosing return type must be the same
`Result`/`Option` enum or `void`. In a void function the error value is discarded and the
error edge is an early unit return. Propagation outside a function or closure is illegal.

```wfr
struct Config { port: i32 }

fn load_config() -> Result[Config, String] {
    return Ok(Config{ .port = 8080 })
}

fn configured_port() -> Result[i32, String] {
    let cfg = load_config()?     // early-returns Err(String) on failure
    return Ok(cfg.port)
}
```

### 4.14 comptime

```text
<comptime_expr> ::= 'comptime' <expr>
                  | 'comptime' '{' <stmt>* '}'
<comptime_call> ::= '@' <identifier> ( '(' <arg_list> ')' )?      -- builtin
<comptime_stmt> ::= <comptime_expr>                                -- statement position
```

Comptime executes code during compilation (compile-time metaprogramming). A
block's trailing expression is its value. Its interpreter supports literals,
arithmetic and comparisons, lexical `let`/`mut` bindings, assignment, `if`,
`while`, array and struct construction, and field/index access. Direct calls to
ordinary functions are interpreted in fresh parameter/local frames, including
recursive and monomorphized generic calls; `return` exits the current comptime
function. Recursion is limited to 256 nested calls, with a shared 100,000-step
evaluation budget. Bindings and other globals that already have comptime values
may be read; runtime locals, extern or runtime-prelude calls, and indirect
fn-value calls cannot. Array and struct results can initialize globals, integer
results can determine array lengths and match-arm values, and a block used only
for its side effects (such as `@assert`) emits no runtime statements.

`comptime if condition { ... } else { ... }` selects a branch during compilation in
both statement and expression position. The condition must evaluate to a known `bool`.
Only the selected branch is type-checked and lowered; the other branch is parsed but may
contain code that is invalid for the selected configuration. An expression form takes its
type from the selected branch. No runtime condition or dead-branch code is emitted.

```wfr
let squares = comptime {
    mut values: [4]i32 = [0, 0, 0, 0]
    mut i: i32 = 0
    while i < 4 {
        values[i] = i * i
        i += 1
    }
    values
}
```

Comptime builtins are prefixed with `@` and are usable in comptime contexts.
The roster is **final** (locked in ADR-0001):

- `@typeOf(x)` — type of an expression (comptime type value)
- `@sizeOf(T)` — byte size of `T` (`u64`, layout rules in `docs/semantics.md` §3)
- `@alignOf(T)` — natural alignment of `T` (`u64`)
- `@hasField(T, "name")` — `bool`: true iff `T` is a struct with field `name` (drives generic constraints)
- `@field(x, "name")` — dynamic-name field access (comptime iff `x` is comptime)
- `@assert(cond [, "msg"])` — comptime-only; a false condition is a compile error (the
  comptime failure primitive, R23b)

Beyond this roster there are no comptime builtins; `@offsetOf`/`@bitSizeOf`/enum
introspection are deliberately deferred (see ADR-0001). Generic constraints are *only*
expressed through this roster (computed on substituted types, `docs/semantics.md` §7.5).

### 4.15 region

```text
<region_expr> ::= 'region' <identifier> (':' <type_repr>)? '{' <stmt>* '}'
```

Arena scope: `region r { ... }` activates a runtime arena for the dynamic extent of the
body. Runtime allocations in the body and its callees — including string operations,
integer-to-string conversion, and non-escaping closure records — allocate from the innermost
active arena. Pending defers run before the arena is reset at block exit; nested arenas reset
in last-in-first-out order. Region-derived values cannot escape their arena; a lifetime-safe
escaping closure instead copies its captures into outer storage. Memory safety and ownership
follow implicit region / value semantics (R63–R63c and R65–R65c in `docs/semantics.md`).

The optional `: allocator_type` grammar is reserved for a future allocator interface and is
currently rejected with a diagnostic. Omit it to select the default runtime arena. The
region name identifies the source scope; it is not a runtime value binding.

### 4.16 move

```text
move <expr>     -- unary prefix
```

Explicit move of a value into the target binding (linear/affine ownership):
`let dst = move src`. The result has the operand's type and lowering is identical to the
operand itself.

Moving a struct, enum, array, slice/String, fn value, or `&mut` reference makes the source
local or parameter unavailable. Moving a struct field permits sibling-field access but not a
read of the whole partially moved aggregate. A direct assignment restores the moved binding
or field. Scalar values and shared `&` references retain copy behavior and remain usable.
Use-after-move and conditionally moved reads are compile-time errors with a note at the
original move (R64–R64d in `docs/semantics.md`).

```wfr
struct Aggregate { field: i32 }

fn transfer(original: Aggregate) -> i32 {
    let transferred = move original
    mut aggregate = Aggregate{ .field = 20 }
    let field = move aggregate.field
    aggregate.field = move field
    return transferred.field + aggregate.field
}
```

### 4.17 Types

```text
<type_repr>   ::= <named_type>
                | <ref_type>
                | <fn_type>
                | <array_type>
                | <slice_type>
<named_type>  ::= <identifier> ( '.' <identifier> )? ( '[' <type_args> ']' )? -- incl. module.Type
<ref_type>    ::= '&' <type_repr>                             -- shared reference
                | '&mut' <type_repr>                          -- exclusive reference
<fn_type>     ::= 'fn' '(' <type_list> ')' '->' <type_repr>   -- first-class fn type
<array_type>  ::= '[' <expr> ']' <type_repr>                  -- non-negative comptime integer
<slice_type>  ::= '[' ']' <type_repr>
```

The built-in source types are `void`, `bool`, `i8`/`i16`/`i32`/`i64`,
`u8`/`u16`/`u32`/`u64`, `usize`/`isize`, `f32`/`f64`, `char`, and `String`.
`char` aliases `u8` and `String` aliases `[]u8`. Source-level `f16` is not in the frozen type
roster; `f16` exists only in the backend IR and its conversion operations.

No lifetime annotations anywhere. References `&T` carry no lifetime
arguments; the compiler infers region lifetimes.

A type reference also appears as the target of an `as` cast (`x as u64`,
§4.8.1), including a reference target for the unsafe pointer conversions.
`usize` and `isize` name the target-pointer-width unsigned and signed integer
aliases (64 bits on all current x86-64 targets).

### 4.18 Arrays

```text
<array_literal> ::= '[' ( <expr> (',' <expr>)* ','? )? ']'
```

`[N]T` is a fixed-length array of exactly `N` elements of type `T`; `N` is a
non-negative compile-time integer. Array literals infer their length from the
number of elements and their element type from the first element. Every other
element must have that same type. An expected array type instead ascribes both
parts of the literal's type:

```wfr
let inferred = [1, 2, 3]          // [3]i32
let ascribed: [3]i64 = [1, 2, 3] // [3]i64
let empty: [0]i32 = []
```

An empty literal requires an expected array type. A literal's length must match
the expected length exactly. Arrays are values: initialization, assignment,
function arguments, and returns copy their elements rather than creating an
alias to the source array.

`values[i]` reads an element and is an lvalue for writes. Indices must be
integers. A compile-time index outside `0..N` is a semantic error. Every other
array access checks `0 <= i < N` before computing the element address and traps
on violation; this includes negative runtime indices. There is no unchecked
array subscript form.

### 4.19 Slices

```text
<slice_expr> ::= <expr> '[' '..' ']'
               | <expr> '[' <expr> '..' <expr> ']'
```

`[]T` is a slice of `T`: a fat-pointer value containing an element-data pointer
and a length. `values[..]` views an entire array, and `values[a..b]` views the
half-open range from `a` up to but not including `b`. An array used to create a
view must be an lvalue with storage; a slice can be subsliced with the same
syntax. Copying or passing a slice copies its descriptor, not its elements, so
all such views continue to address the same element storage.

```wfr
fn sum(values: []i32) -> i32 {
    mut total = 0
    for value in values {
        total += value
    }
    return total
}

fn sliceExample() -> i32 {
    mut values = [2, 4, 6, 8]
    let all: []i32 = values[..]
    let middle = all[1..3]
    middle[0] = 10
    let length = middle.len  // 2
    let total = sum(middle)  // 16
    return total
}
```

The builtin `.len` field is a read-only integer and cannot be assigned or have
its address taken. Slice indices and range bounds must be integers. Every
slice access checks `0 <= i < len` before computing the element address and
traps on violation. Range slicing checks `0 <= start <= end <= len` and traps
before forming an invalid view; negative values therefore fail as well. A slice
subscript is an lvalue for element reads and writes, but the slice expression
itself is not assignable. There is no unchecked slice subscript form. `for
value in values` iterates exactly `len` elements in order. A view of local array
storage is subject to the same escape rules as an address of that storage.

`String` is an alias for `[]u8`, and `char` is an alias for `u8`. String literals
create a slice view over interned global bytes and an explicit length; no separate
string descriptor or element type exists. Byte arrays and slices use packed storage,
so a slice of a byte array has the same representation as a string literal. `text.len`
is read-only, `text[i]` uses the ordinary checked-index rule and yields `u8`, and
`for byte in text` visits the bytes in order. String slicing, mutation through a
slice, and bounds traps follow the same rules as every other byte slice.

`+` concatenates two byte slices into newly allocated runtime-owned storage. All six
comparison operators compare contents lexicographically rather than descriptor
addresses. The runtime helpers `string_len`, `string_concat`, `string_compare`, and
`string_eq` expose the corresponding operations directly (§6.2).

### 4.20 unsafe

```text
<unsafe_block> ::= 'unsafe' '{' <stmt>* '}'
```

`unsafe { ... }` is a block expression that evaluates its body in a context where the
unsafe-only memory operations are permitted. It is the language's **only** opt-out:
there are no attributes and no per-function annotations, so unsafe code stays a
greppable review surface. Inside an unsafe block a computed or raw pointer may be
dereferenced with `.*`; pointer↔`usize`/`isize` conversions, pointer-to-pointer
bitcasts, and same-width float/integer bitcasts are also permitted (R52a). The
identical operations outside an unsafe block are semantic errors. Every always-on
check is unchanged inside: reference mutability (R43), storage-escape checks (R44),
borrows (R45), definite initialization (R46), and bounds checks (R47a/R48a) all still
apply, and the block is an ordinary scope for names and borrows.

```wfr
fn walkSum(data: &i32, count: i32) -> i32 {
    mut total = 0
    mut i = 0
    while i < count {
        total += unsafe { (data + i).* }
        i += 1
    }
    return total
}
```

The block's value is its trailing expression, or unit when it has none. Nesting
`unsafe` blocks is legal but redundant. The permission is lexical and does not
transfer: a computed pointer carried out of an unsafe block stays classified by R49a,
and a raw pointer created by R52a stays raw, so dereferencing either outside still
errors. An unsafe block has no runtime representation — it lowers exactly as its
inner block.

## 5. Removed constructs → replacements

Every removed construct maps to a functional-imperative replacement. "Removed" means
the compiler deletes the parse/lex support; such sources become parse errors.

| Removed | Old example | New form | Example |
|---|---|---|---|
| `class` decl + `prop` | `class Animal { name: String ... }` | `struct` (data only) + free fns | `struct Animal { name: String }` |
| Inheritance / override | `class Dog(Animal) { override fn ... }` | composition (`struct Dog { base: Animal ... }`) + default fns taking `&Dog` | `struct Dog { animal: Animal, breed: String }` |
| `impl Type { ... }` | `impl Person { fn speak(...) }` | free fns over the type | `fn speak(p: Person) -> String` |
| `interface` decl | `interface Speakable { fn speak(self: *Self) }` | comptime generic constraint over a fn signature | `fn greet[T](p: T) -> String` (T must supply `speak`) |
| `*impl Interface` fat pointer | `fn greet(x: &impl Speakable)` | plain fn value / closure | `fn greet(s: fn(Person) -> String)` |
| `Self` / `class_type` | `self: *Self` | explicit receiver param; no `Self` | `fn speak(v: Vec2)` |
| Method mangle `TypeName_method` | `Vec2.add` | free fn call `add(v1, v2)` | `add(v1, v2)`, `v1 |> add(v2)` |
| Dot-call dispatch | `d.speak()`, `p.swap()` | free call / pipeline | `speak(d)`, `swap(p)` |
| Associated fns | `Vec2.zero()` | free fn `zero()` | `FnObjects.zero()` / `zero()` |
| `classes.wfr` example | inheritance demo | replaced by composition + free-fn module | `structs.wfr`/`functions.wfr` style |

### 5.1 Detailed mappings

**Method → free fn with explicit receiver.** The old receiver is the first parameter;
the old call `recv.method(a, b)` becomes `method(recv, a, b)` or `recv |> method(a, b)`.

The removed spelling was:

```text
struct Vec2 { x: f64; y: f64 }
fn add(self: &Vec2, other: &Vec2) -> Vec2 { ... }   // inline method
let v3 = v1.add(&v2)
```

The replacement uses ordinary values and free calls:

```wfr
struct Vec2 { x: f64  y: f64 }

fn add(v1: Vec2, v2: Vec2) -> Vec2 {
    return Vec2{ .x = v1.x + v2.x, .y = v1.y + v2.y }
}

fn addExample(v1: Vec2, v2: Vec2) -> Vec2 {
    let v3 = add(v1, v2)          // or: v1 |> add(v2)
    return v3
}
```

**Interface → comptime generic constraint.** `interface Speakable` becomes a generic
`fn greet[T](p: T) -> String`; the required method set is expressed as an explicit
constraint predicate at comptime (e.g. `comptime` `@hasField`/signature check),
monomorphized per `T`.

The removed spelling was:

```text
interface Speakable { fn speak(self: *Self) -> String }
fn greet(entity: *impl Speakable) -> String { return "says: " + entity.speak() }
```

Both the fn-value and generic replacements are explicit:

```wfr
struct Person { name: String }

fn speak(p: Person) -> String { return "Hi, I'm " + p.name }
fn greet_with(speaker: fn(Person) -> String, p: Person) -> String {
    return "says: " + speaker(p)
}
fn greet[T](p: T) -> String { return "says: " + speak(p) }

fn greetExample(p: Person) -> String {
    let dynamic = greet_with(speak, p)
    let specialized = greet(p)
    return dynamic + specialized
}
```

**`self` / `Self`:** deleted. Every function's parameters are explicit; there is no
implicit receiver binding.

**`properties` (`prop name_len: i32 { get => ... }`):** replaced by free getter fns
`fn name_len(a: Animal) -> i32`. No computed-property sugar; users write accessors as
plain fns (or a pipeline: `animal |> name_len`).

**`&mut self` mutations:** mutation is explicit through `&mut` parameters; ordinary and
closure parameters themselves are immutable. A mutating fn takes `&mut T`:
`fn push(v: &mut Vec2, d: f64) { v.* = ... }`.

## 6. Prelude (surface-level)

The prelude is **compiler-implicit**: no source file, no `import`, no special tokens. The
names below are predeclared reserved identifiers in every module's root scope and **may not
be redefined or shadowed** (a redefinition error; ADR-0001 §4). Prelude functions are
call-only compiler builtins, not first-class fn values. The roster is final.

### 6.1 Composition prelude

- `id(x)` — identity; `id(x) == x`
- `pipe(x, f)` — functional pipeline; `pipe(x, f) == f(x)`; the first-class form of `|>` (R30)
- `compose(f, g)` — right-to-left; `compose(f, g)(x) == f(g(x))`
- `curry(f)` / `uncurry(h)` — currying/uncurrying; `curry(f)(a)(b) == f(a, b)`,
  `uncurry(h)(a, b) == h(a)(b)`

Typing: `id: fn(T) -> T`; `pipe: fn(T, fn(T) -> U) -> U`;
`compose: fn(fn(B) -> C, fn(A) -> B) -> fn(A) -> C`;
`curry: fn(fn(A, B) -> R) -> fn(A) -> fn(B) -> R`;
`uncurry: fn(fn(A) -> fn(B) -> R) -> fn(A, B) -> R`.
These signatures describe polymorphic call forms checked and expanded directly by the
compiler; they are not source generic declarations and do not enter the ordinary generic
instance cache. Their expansions use ordinary closure/env lowering, with direct calls when the
operand targets are statically known and indirect fn-value calls otherwise
(`docs/semantics.md` R31). `curry` and `uncurry` are exactly binary.

### 6.2 Runtime prelude

- `print(x: String)` — writes `x` plus a newline to stdout; lowered to a direct extern
  call to `wfr_std_print`, which routes through `wfr_std_write` (`docs/runtime.md`).
  Runtime-only: comptime use is rejected. Formatted or other IO requires explicit extern
  declarations or follow-on stdlib work (ADR-0001 §2).
- `assert(condition: bool)` — returns `void` when the condition is true. Outside a source test,
  false calls `wfr_std_assert`, which writes an assertion diagnostic and exits nonzero. Inside
  a source test it records that test as failed so the test runner can report it. Runtime-only:
  comptime use is rejected; use comptime `@assert` for compile-time checks.
- `string_len(x: String) -> i64` — returns the byte length through `wfr_std_string_len`.
- `string_concat(a: String, b: String) -> String` — allocates and returns `a + b`
  through `wfr_std_string_concat`.
- `string_compare(a: String, b: String) -> i32` — returns `-1`, `0`, or `1` for
  lexicographic byte order through `wfr_std_string_compare`.
- `string_eq(a: String, b: String) -> bool` — reports byte equality through
  `wfr_std_string_eq`.
- `itoa(value: i64) -> String` / `utoa(value: u64) -> String` — allocate and return the
  decimal representation through `wfr_std_itoa` / `wfr_std_utoa`. The result is runtime-owned
  and can be printed, concatenated, compared, indexed, or sliced like any other `String`.
- `panic(message: String)` — writes `panic: `, the message, and a newline to stderr through
  `wfr_std_panic`, then exits with status `1`. It does not run defers or reset regions. Its
  source-level result is `void`; the runtime never returns from the call.

### 6.3 Result and Option

Their shapes are equivalent to the following declarations, shown here as a schema rather
than source to repeat in a program:

```text
enum Option[T] { Some(T), None }
enum Result[T, E] { Ok(T), Err(E) }
```

Ordinary source uses them directly:

```wfr
fn optionOrDefault(value: Option[i32]) -> i32 {
    return match value { Some(item) => item, None => 0 }
}

fn success(value: i32) -> Result[i32, String] {
    return Ok(value)
}
```

These two generic enums are compiler-implicit and available in every module without an
`import` or a source declaration. `Some`, `None`, `Ok`, and `Err` use the ordinary enum
constructor and match-pattern syntax; generic construction, substitution, and `?`
propagation follow the same rules as source-declared enums. All modules share one
nominal declaration of each type.

`Option` and `Result` may not be redefined or shadowed at any scope. The implicit variant
names are fallback constructor names: a user-declared enum with its own `Some`, `None`,
`Ok`, or `Err` variant keeps its existing meaning in that module.

### 6.4 Comptime builtins

The six `@`-builtins are listed in §4.14. They are the *only* comptime builtins; the
roster is final (ADR-0001 §3).

## 7. Conformance checklist (grammar coverage for the examples)

The frozen grammar above is the contract for the example programs:

| Example | Constructs exercised |
|---|---|
| `hello.wfr` | module, `fn`, call, string literal |
| `functions.wfr` | fn decl, block + `=` shorthand, no-return fn, call nesting |
| `externs.wfr` | bodyless `extern fn` declarations, direct calls, scalar extern return values |
| `runtime.wfr` | runtime allocation/free, raw buffer initialization, portable stdout, explicit process exit |
| `strings.wfr` | `String`/`[]u8` aliasing, `char`/`u8`, checked byte indexing and iteration, content comparison, runtime concat, string helpers, signed/unsigned decimal conversion |
| `variables.wfr` | `let`/`mut`, annotations, assignment, inference |
| `control_flow.wfr` | `if` expr, labeled `while`/`for in a..b`, targeted `break`/`continue`, `defer`, block |
| `unreachable.wfr` | `unreachable` statement, non-void function terminated by a trap |
| `panic.wfr` | prelude `panic(String)`, stderr diagnostic, exit status `1` |
| `match_panic.wfr` | non-exhaustive integer `match`, source-located runtime panic |
| `enums.wfr` | ordinary enums plus prelude `Option[T]`, variant payload `Some(T)`, `None` |
| `match.wfr` | `match` expr, literal patterns, variant patterns, `_` wildcard, guard |
| `structs.wfr` | pure-data struct, struct init, field access, free fns |
| `generics.wfr` | generic fn `first[T]`, generic struct `Pair[A,B]`, generic app |
| `interfaces.wfr` | rewritten: free-fn module + comptime-generic constraint demo |
| `imports.wfr` | `import a`, `import a as b`, namespace use |
| `namespaces.wfr` | `import a::b`, nested-directory relative imports, final-component bindings, aliases |
| `module_generics.wfr` | diamond imports, shared generic instances, qualified generic calls/types, cross-module struct/enum flow |
| `classes.wfr` | **deleted** (superseded by composition demo in `structs.wfr`/new examples) |
| `closures.wfr` (new) | `\|x\| expr`, `\|x\|\{...\}`, captures, fn values, closure→`fn(T)->U` |
| `composition.wfr` (new) | `compose`, `curry`, `id`, `pipe`, fn-type params |
| `result_errors.wfr` (new) | `Result`, `match`, `?`, `Ok`/`Err` construction |
| `error_propagation.wfr` | void early returns, `?` in match arms and closures, chained propagation, multi-stage pipelines |
| `pipeline.wfr` (new) | `\|>`, chained pipelines, hole `_` |
| `pointers.wfr` | references, dereference, address-of, pointer arithmetic and comparison |
| `unsafe.wfr` (new) | `unsafe { ... }` blocks, computed-pointer dereference inside `unsafe`, checked indexing beside unsafe code |
| `casts.wfr` | numeric and enum casts, unsafe pointer-width roundtrips, pointer and `f64`/`u64` bitcasts, `usize`/`isize` |

## 8. Grammar notes / edge cases

1. **Bindings**: every binding is `let name = expr` / `let name: T = expr` (immutable) or
   `mut name = expr` (mutable). There is **no** `:=` token — a bare `name = expr` at statement
   level is a plain assignment to an existing binding, so bindings always use the keyword
   prefix. A name in the `let`/`mut` slot may be `_` to discard the value.
2. **`=` roles**: `=` *introduces* a binding when it follows `let name`/`mut name` (with an
   optional `: T` in between), and *assigns* to an existing `mut` binding as an infix operator.
   The statement form is disambiguated by the keyword; the infix form is right-associative
   (level 3).
3. **Newline sensitivity**: statements end at newline or `;`; parsing continues inside
   brackets. Multi-line fn params, struct fields, and struct-init fields are legal after
   `(`, `[`, `{`.
4. **`fn` in type and value positions**: `fn(…) -> …` is a function type in annotations and
   supported comptime type contexts, never an anonymous runtime function. Runtime fn values
   come from non-generic/instantiated function names or `|...|` closures. The parser's type-ref
   and expression paths diagnose opaque runtime uses rather than eta-expanding them.
5. **`_` roles**: statement discard (`let _ = f()`), wildcard pattern (`match x { _ => … }`),
   and pipeline hole `_`.
6. **`?` is strictly postfix**; it cannot be chained after a block. `f()?.g()?` is legal
   (each `?` binds to its primary).
7. **Qualified calls vs method dispatch**: `.` after a module/namespace name in call position
   (`io.print(x)`, `path.join("a","b")`) is module-qualified access — kept. `.` after a value
   is **field access only** (method-dispatch semantics are removed); `d.speak()` therefore
   stops meaning "call a method on `d`" and is parsed as field access `d.speak` followed by a
   call. It is valid only when that field contains a fn value; other fields are not callable.
   Ordinary operations use free calls (`speak(d)`) or the pipeline (`d |> speak`).
8. **Precedence guarantees**: pipeline is loosest (below assignment); `range` binds looser
   than assignment so `for i in 0..n` parses as a range; fn-arrow params bind loosest on the
   right of `->` so `fn(A, B) -> C` never swallows commas.
9. **No parentheses on constraint `fn` types in `|...|` closures** — closure params are never
   parenthesized; the closure delimiter `|` is the opening token.

## 9. Relationship to implementation

- Token set (§2) requires dropping `impl_kw`/`interface_kw`.
- AST shapes (struct fields-only, `fn_decl` generic+params+return+body, closures with
  `env`, `comptime_call`, `pipeline`, `try_propagate`, no `impl_type`) nest the grammar above.
- Every `<decl>`/`<stmt>`/`<expr>` rule here corresponds one-to-one to a parser routine;
  OOP rules (`parseInterfaceDecl`, `parseImplBlock`, struct `methods`) are deleted.