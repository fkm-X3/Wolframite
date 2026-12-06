# Separate-Object Module Builds

## Usage

```sh
ore build --separate-objects <entry.wfr>
ore run <entry.wfr>
```

`--separate-objects` emits one relocatable object for every source file in the
entry's recursive import graph, then links all of those objects and the
`wfr_std` runtime with Ferro. The default executable remains
`wfr-bin/<entry>.exe`; its module objects are written to
`wfr-bin/<entry>.modules/`.

For example:

```sh
ore build --separate-objects examples/separate_objects.wfr
```

produces five objects because the example has five source modules:

```text
wfr-bin/separate_objects.modules/
  0_separate_objects.obj   # .o for a Linux target
  1_separate_left.obj
  2_separate_core.obj
  3_separate_right.obj
  4_separate_util.obj
wfr-bin/separate_objects.exe
```

The numeric prefix is the deterministic module-graph index and prevents two
modules with the same filename stem from overwriting one another. Object names
use the target's normal extension: `.obj` for Windows and `.o` for Linux.

## Cross-module symbols

The frontend still resolves and type-checks the import graph as one unit, so a
generic instance is lowered only once. Each lowered function and global is
assigned to its owning source module. An object contains the machine code or
data for its own definitions; references to definitions owned by other modules
are undefined symbols with relocations. Ferro resolves those references across
the complete object set before resolving runtime and operating-system imports.

Inspect an individual object's unresolved calls with `ore disasm`:

```sh
ore disasm wfr-bin/separate_objects.modules/0_separate_objects.obj
```

Relocation annotations name cross-module symbols such as
`___wfr_m1_compute` (the object-symbol form of `__wfr_m1_compute`). To inspect
the resolved addresses and all merged inputs, add `--dump-image` to the build:

```sh
ore build --separate-objects --dump-image examples/separate_objects.wfr
```

## Composition and limits

- Ordinary `ore build` remains a single-program-object build; separate emission
  is opt-in.
- `--separate-objects` requires executable output. It cannot be combined with
  `--obj`, `--ir`, or `--emit-annotated`. When `--target` selects a different
  platform, add `--emit-bin` as usual and install that target's runtime.
- `-o/--output` selects the executable path. Replacing its extension with
  `.modules` selects the object directory.
- This mode establishes separate object boundaries; it does not yet cache
  objects or skip frontend work for unchanged modules.
