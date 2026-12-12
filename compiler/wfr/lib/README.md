# wfc shared core

Shared library modules for the wfc program live in this directory: growable
containers, text utilities, filesystem wrappers, and the shared diagnostic
model. Pass modules reach them through relative imports (for example
`import lib::list` loads `lib/list.wfr` beside the importing file).

No modules yet — the directory is the designated home for the shared core as
the port lands.
