# Example applications (test cases only)

These three folders are **test cases** for the self-test workflow, chosen to
cover kinds of build output, not a list of supported languages. The action
has no code for any of them: each case is only a definition (steps, workdir,
variables, runtimes) in `tests/e2e_case.py`, run exactly like any other.

| Folder | Kind of output | What it proves |
| --- | --- | --- |
| `interpreted` | files from an interpreter, no native code | a declared runtime is installed generically; packing and the workdir |
| `static` | a statically linked binary | the binary is built for the runner's (target's) architecture |
| `jvm` | a JAR (architecture-neutral) | a declared JDK runtime is installed generically |
| `runtimes` | a binary linked by the system C toolchain | dPanel's runtime fields: a mise plugin, mise `env`, `global_packages`, `home`/`profile`/`components`, `os_packages` |
| `venv` | a Python virtualenv, whose interpreter links into the runtime | the runtime path rule: the runtime sits at the server's paths, so the link survives packing and the server's link check |
