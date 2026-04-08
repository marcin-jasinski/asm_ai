# GitHub Copilot Instructions — asm_ai

This project is a pure NASM x86_64 assembly AI agent. No C, no libc, no compiler.
These instructions govern all code generated for this repository.

## Target Platform

- **Architecture:** x86_64 (64-bit) only
- **OS:** Linux (ELF64 binary format)
- **Assembler:** NASM with Intel syntax (`nasm -f elf64`)
- **Linker:** `ld` — never use `gcc` or any other linker
- **Runtime:** no libc, no CRT; entry point is `_start` not `main`

## Calling Convention

Use the **System V AMD64 ABI** for all functions:

- Arguments: `rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9` (in that order)
- Return value: `rax` (primary), `rdx` (secondary/extended)
- Callee-saved: `rbx`, `rbp`, `r12`, `r13`, `r14`, `r15` — **must be saved/restored** in every function that uses them
- Caller-saved: `rax`, `rcx`, `rdx`, `rsi`, `rdi`, `r8`, `r9`, `r10`, `r11`
- Before every `call` instruction, `rsp` must be 16-byte aligned

## Required Macros

Every non-trivial function **must** use `PROLOGUE` and `EPILOGUE` from `macros.inc`:

```nasm
my_function:
    PROLOGUE
    ; ... function body ...
    EPILOGUE
```

Use `DEFSTR` for all static string definitions:

```nasm
DEFSTR my_string, "some text"    ; defines my_string and my_string_len
```

Use the `SYSCALL` macro from `macros.inc` instead of inline `mov rax, N` / `syscall` sequences.

## File Structure Rules

- `src/*.inc` — **only** constants (`equ`), structure definitions (`struc`/`endstruc`), macros (`%macro`), and `extern` declarations. No executable code, no data.
- `src/*.asm` — executable code and `.data`/`.bss` sections. Export symbols with `global`, import with `extern`.
- Every `.asm` module must include the project headers it needs via `%include`.
- `tests/` — each test is a standalone `.asm` file linked with the module(s) under test.

## Language

- All identifiers, comments, labels, strings, and documentation must be in **English**.
- Non-trivial instruction sequences must have inline comments explaining their purpose.
- Every module must have a header comment block describing its purpose and exported symbols.

## Memory Management

- Use only the brk-based **arena allocator** (`memory.asm`) — never call `mmap` or `malloc`.
- **Always check** the return value of `arena_alloc` for `NULL` (zero) before using the pointer.
- Use `arena_mark()` / `arena_reset()` to free temporary DOM trees after processing each API response.
- History strings are permanent — allocated from the arena and never reset.
- Static buffers (input, response, request, config) are declared in `.bss` — do not allocate them from the arena.

## Syscalls

- Never invoke `syscall` directly in application code. Always call the thin wrappers in `syscalls.asm` (`sys_read`, `sys_write`, `sys_fork`, etc.).
- After every syscall wrapper call, check for errors: a negative return in `rax` indicates failure (`js` or `test rax, rax` + `js`).

## Bounds Checking

- **Every** write to a buffer must be preceded by a length check against the buffer's maximum size.
- The `json_builder` functions return `ERR_BUFFER_OVERFLOW` if the buffer would overflow — callers must check this.
- `read_line` always receives a `max_len` argument and never writes past it.

## Security Requirements

### JSON Injection Prevention

- `json_escape` (from `strings.asm`) **must** be called on all user-supplied content before it is inserted into any JSON string — in `history_add_user`, `history_add_tool`, and anywhere else user data enters a JSON body.
- Never inline user input directly into a `jb_append_raw` call.

### curl Invocation

- curl is always invoked via `sys_fork` + `sys_execve` — never via `system()` or a shell, which don't exist here anyway.
- The request body is passed via stdin (`-d @-`), not via argv, to prevent process list exposure.
- The wttr.in city name must be URL-encoded before building the URL (spaces → `+`, special chars → `%XX`).
- The argv array for execve must be NULL-terminated and built on the stack.

### File Descriptor Leaks

- Every error path in `curl.asm` **must** close all pipe file descriptors that were opened before the error, before returning.
- After `sys_fork`, the child must close all file descriptors it inherited but does not need.
- The child process must call `sys_exit(127)` if `sys_execve` returns (execve only returns on error).

## Error Handling

- Syscall errors: check `rax < 0`, handle or propagate.
- Fatal errors (arena OOM, missing config, missing API key): print a message to stderr and call `sys_exit(1)`.
- Per-request errors (curl failure, JSON parse error): print an error message and return to the REPL loop — do not exit.
- API error responses (the `"error"` field in the JSON body): extract and print the `message` field.

## JSON Parser and DOM

- The recursive-descent parser in `json_parser.asm` produces a DOM tree in the arena.
- Every `json_node` stores `src_start`/`src_end` pointers into the raw response buffer — use `json_source` to extract raw substrings without re-serialization.
- DOM navigation uses `json_obj_get`, `json_arr_get`, `json_get_str`, etc. from `json_access.asm`.
- The recursion depth in the parser is capped at 64 to protect against malformed input.

## Conversation History

- Each history entry is a pre-built JSON fragment (ready to concatenate into the `messages` array).
- Assistant messages are stored as raw JSON from `choices[0].message` — never re-serialize them.
- This is required because OpenAI must receive `tool_calls` assistant messages echoed back verbatim.
- Maximum history size: `MAX_MESSAGES` (100) entries as defined in `constants.inc`.

## Agent Loop

- The agent loop is LLM-driven: the model decides when to call tools via `tool_calls` in its response.
- Tool dispatch is gated by `MAX_TOOL_ROUNDS` (5) to prevent infinite loops.
- After each complete API round-trip, call `arena_reset(saved_mark)` to free the temporary DOM.

## Build System

- Use `make` to build — the Makefile compiles all `src/*.asm` to `build/*.o` and links with `ld`.
- NASM flags: `-f elf64 -g -F dwarf -I src/` for all source files.
- The `-I src/` flag means `%include "constants.inc"` works without a path prefix in all source files.

## What NOT to Do

- Do not use AT&T syntax (`gcc -S` style) — Intel syntax only.
- Do not use `global _start` with a `main` label — the entry point is always `_start`.
- Do not use `call printf`, `call malloc`, or any other libc symbol — they do not exist.
- Do not use `%include` in `.inc` files to include other `.inc` files (avoid circular dependencies).
- Do not put executable code or initialized data in `.inc` files.
- Do not use a shell (`/bin/sh -c`) for external commands — always use `execve` with a full path and explicit argv array.
