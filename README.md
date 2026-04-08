# asm_ai

Because Python was too slow.

## Overview

The agent communicates with OpenAI's API via HTTP (curl), conducts multi-turn conversations, dispatches to tools (like weather lookup), and maintains conversation history — all implemented in x86_64 assembly targeting 64-bit Linux (ELF64).

## Build

**Requirements:**
- Linux x86_64
- NASM (Netwide Assembler)
- `ld` (GNU linker)
- `make`
- `curl` (for HTTP requests; invoked via fork/execve)

**Compile and run:**

```bash
make
./build/agent
```

**Clean:**

```bash
make clean
```

**Tests:**

```bash
make test
```

## Usage

Start the agent:

```bash
./build/agent
```

The agent prints a banner and waits for input:

```
Welcome to asm_ai — a pure x86_64 assembly AI agent.
Type /quit to exit, /clear to reset.

> your message here
You said: your message here
> /quit
```

### Commands

- `/quit` — Exit the program.
- `/clear` — Clear conversation history and reset the agent.

## Configuration

Create a `config` file with your OpenAI API key and endpoint (or copy and edit `config.example`):

```
OPENAI_API_KEY=sk-your-key-here
OPENAI_MODEL=gpt-4o
OPENAI_ENDPOINT=https://api.openai.com/v1/chat/completions
```

The agent loads this at startup.

## Architecture

- **Entry point:** `src/main.asm` — REPL loop.
- **Syscall wrappers:** `src/syscalls.asm` — thin Linux x86_64 ABI wrapper layer.
- **Terminal I/O:** `src/io.asm` — print and read functions.
- **Constants and macros:** `src/constants.inc`, `src/macros.inc` — project-wide definitions.

## Calling Convention

System V AMD64 ABI (Linux standard):

| Purpose | Registers |
|---|---|
| Arguments | rdi, rsi, rdx, rcx, r8, r9 |
| Return | rax (primary), rdx (extended) |
| Callee-saved | rbx, rbp, r12–r15 |
| Caller-saved | rax, rcx, rdx, rsi, rdi, r8–r11 |

Every function uses `PROLOGUE`/`EPILOGUE` macros to save/restore callee-saved registers.

## Memory Model

- **Stack:** grows downward (LIFO, caller-allocated).
- **Arena (brk-based):** bump-pointer allocator (2 MB max), used for DOM trees and string storage.
- **Static buffers:** 4 KB input, 256 KB response, 512 KB request body — all in `.bss`.

## License

Apache License 2.0. See [LICENSE](LICENSE).
