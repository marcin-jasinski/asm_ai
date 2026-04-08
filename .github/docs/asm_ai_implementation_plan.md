# Implementation Plan: AI Agent in NASM x86_64

## Table of Contents

1. [Vision and Data Flow](#1-vision-and-data-flow)
2. [Architectural Decisions](#2-architectural-decisions)
3. [Project Structure](#3-project-structure)
4. [System Constants and Limits](#4-system-constants-and-limits)
5. [Data Structures](#5-data-structures)
6. [Module Specification](#6-module-specification)
7. [Key Algorithms](#7-key-algorithms)
8. [Implementation Phases](#8-implementation-phases)
9. [Testing Strategy](#9-testing-strategy)
10. [Error Handling](#10-error-handling)
11. [Security and Mitigations](#11-security-and-mitigations)
12. [Known Limitations](#12-known-limitations)

---

## 1. Vision and Data Flow

### 1.1 High-Level Diagram

```
┌─────────────────────────────────────────────────────────────────┐
│                        MAIN (REPL)                              │
│  ┌──────────┐    ┌───────────┐    ┌──────────┐                  │
│  │ Terminal  │───>│  Agent    │───>│ Terminal  │                  │
│  │ read_line │    │  Loop     │    │ print     │                  │
│  └──────────┘    └─────┬─────┘    └──────────┘                  │
│                        │                                         │
│                   ┌────▼────┐                                    │
│                   │ History │  (messages[] as JSON fragments)     │
│                   │ Manager │                                    │
│                   └────┬────┘                                    │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   JSON Builder     │  (builds request body)       │
│              └─────────┬──────────┘                              │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   curl Wrapper     │  (fork+pipe+execve)          │
│              └─────────┬──────────┘                              │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   JSON Parser      │  (recursive descent → DOM)   │
│              └─────────┬──────────┘                              │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   JSON Access      │  (DOM tree navigation)       │
│              └─────────┬──────────┘                              │
│                        │                                         │
│                   ┌────▼────┐                                    │
│                   │  Tool   │  (dispatch on finish_reason)       │
│                   │ Router  │                                    │
│                   └────┬────┘                                    │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   Weather Tool     │  (curl → wttr.in)            │
│              └────────────────────┘                              │
└─────────────────────────────────────────────────────────────────┘
```

### 1.2 Agent Loop (Detailed)

```
REPL:
  read_line() → user_input
  if user_input == "/quit" → exit
  if user_input == "/clear" → reset history, continue REPL

  history_add_user_message(user_input)
  tool_rounds = 0

  AGENT_LOOP:
    if tool_rounds >= MAX_TOOL_ROUNDS (5) → print error, continue REPL

    json_builder_build_request(history, tools_definition) → request_json
    curl_post(OPENAI_ENDPOINT, api_key, request_json) → response_buf

    arena_mark() → saved_pos          ; save arena position
    json_parse(response_buf) → dom_root

    ; Check for API error
    error_node = json_object_get(dom_root, "error")
    if error_node != NULL:
      msg = json_object_get(error_node, "message")
      print("[API Error] ", msg)
      arena_reset(saved_pos)
      continue REPL

    ; Extract response
    choices = json_object_get(dom_root, "choices")
    choice0 = json_array_get(choices, 0)
    message = json_object_get(choice0, "message")
    finish  = json_object_get(choice0, "finish_reason")

    if finish == "tool_calls":
      ; Save raw JSON of message object to history
      raw_msg_json = source_slice(message.src_start, message.src_end)
      history_add_raw_assistant(raw_msg_json)

      tool_calls = json_object_get(message, "tool_calls")
      for i in 0..json_array_length(tool_calls)-1:
        tc = json_array_get(tool_calls, i)
        tc_id = json_object_get(tc, "id")          → string
        func  = json_object_get(tc, "function")
        name  = json_object_get(func, "name")      → string
        args  = json_object_get(func, "arguments") → string (contains nested JSON)

        result = tool_dispatch(name, args)
        history_add_tool_message(tc_id, result)

      arena_reset(saved_pos)
      tool_rounds++
      goto AGENT_LOOP     ; re-query LLM with tool results

    elif finish == "stop":
      content = json_object_get(message, "content")
      content_str = json_string_value(content)

      ; Save raw JSON of message object to history
      raw_msg_json = source_slice(message.src_start, message.src_end)
      history_add_raw_assistant(raw_msg_json)

      print("Agent: ", content_str)
      arena_reset(saved_pos)
      continue REPL

    else:  ; "length", "content_filter" etc.
      print("[Warning] finish_reason=", finish)
      ; Try to extract partial content if available
      arena_reset(saved_pos)
      continue REPL
```

### 1.3 get_weather Tool Dispatch

```
tool_dispatch(name, args_json_string):
  if name == "get_weather":
    ; args_json_string = "{\"city\": \"Warsaw\"}"
    ; We need to parse this nested JSON
    arena_mark() → inner_mark
    unescaped = json_unescape_string(args_json_string)
    args_dom = json_parse(unescaped)
    city = json_object_get(args_dom, "city") → string

    ; Call wttr.in
    url = string_concat("wttr.in/", city, "?format=3")
    result = curl_get(url)

    arena_reset(inner_mark)   ; free temporary DOM
    return result              ; e.g. "Warsaw: ⛅ +15°C"

  else:
    return "Error: unknown tool"
```

---

## 2. Architectural Decisions

### 2.1 Calling Convention

We use the **System V AMD64 ABI** (Linux standard) for consistency and educational value:

| Purpose | Registers |
|---|---|
| Function arguments | rdi, rsi, rdx, rcx, r8, r9 (in this order) |
| Return value | rax (primary), rdx (extended) |
| Callee-saved | rbx, rbp, r12, r13, r14, r15 |
| Caller-saved | rax, rcx, rdx, rsi, rdi, r8, r9, r10, r11 |
| Stack pointer | rsp (must be 16-byte aligned before `call`) |

**Stack alignment note**: Before every `call` instruction, `rsp` must be divisible by 16.
At `_start`, the stack is 16-byte aligned by the kernel.
The `call` instruction pushes 8 bytes (return address), so at function entry
`rsp % 16 == 8`. The `push rbp` prologue restores alignment.

### 2.2 Multi-file with extern/global

Each `.asm` module compiled separately to `.o`, linked together by `ld`.

- `.inc` files — **only** constants (`equ`), structures (`struc`), macros (`%macro`), `extern` declarations
- `.asm` files — code and data. Export symbols via `global`, import via `extern`

### 2.3 Memory: Hybrid Model

```
┌──────────────────────────────────────────────┐  High address
│              Stack (grows down)              │
│                  ↓ ↓ ↓                       │
├──────────────────────────────────────────────┤
│              (free space)                     │
├──────────────────────────────────────────────┤
│         Arena (brk, grows up)                │
│   - JSON DOM nodes (temporary, resettable)   │
│   - Conversation history (persistent strings)│
│   - Temporary buffers                        │
│                  ↑ ↑ ↑                       │
├──────────────────────────────────────────────┤
│              .bss (static buffers)           │
│   - input_buf     (4 KB)                     │
│   - response_buf  (256 KB)                   │
│   - request_buf   (512 KB)                   │
│   - config buffer (4 KB)                     │
├──────────────────────────────────────────────┤
│              .data (initialized)             │
│   - Static strings (prompts, URLs, constants)│
│   - Tool definition JSON                     │
│   - System prompt                            │
├──────────────────────────────────────────────┤
│              .text (code)                     │
└──────────────────────────────────────────────┘  Low address
```

**Arena allocator (brk-based)**:
- `arena_init` — queries current brk, reserves ARENA_SIZE (2 MB) with a single `sys_brk`
- `arena_alloc(size)` — bump pointer with 8-byte alignment, zero syscalls
- `arena_mark()` — returns current position (for later reset)
- `arena_reset(mark)` — rewinds pointer to saved position (frees temporaries)

Persistent data (history strings) allocated at the BOTTOM of the arena and never reset.
Temporary data (DOM trees) allocated ABOVE and reset after processing each response.

### 2.4 curl: stdin Pipe for Request Body

To avoid exposing the full JSON in the process list (`ps aux`) and to bypass
argument size limits, we pass the request body via stdin:

```
curl -s -X POST <URL> \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <key>" \
  -d @-
```

The `-d @-` flag makes curl read POST data from stdin.

We need TWO pipes:
1. **stdin_pipe** — parent → child (request body)
2. **stdout_pipe** — child → parent (response)

```
Parent:                          Child (curl):
  write(stdin_pipe[1], body)  →    stdin  = stdin_pipe[0]
  close(stdin_pipe[1])             stdout = stdout_pipe[1]
  read(stdout_pipe[0]) ← response  execve("/usr/bin/curl", ...)
  waitpid(child)
```

**Deadlock warning**: With large payloads (>64 KB pipe buffer), write() to stdin_pipe
may block if curl isn't reading (because it is itself blocked writing to stdout_pipe).
PoC mitigation: keep conversation history short enough that request body < 64 KB.
Proper solution: `sys_poll` on both descriptors (out of scope for PoC).

### 2.5 Conversation History Storage

Key design decision: each message stored as a **ready-made JSON fragment**.

Rationale: building the request body reduces to concatenating fragments,
with no need to serialize complex structures.

| Message type | Stored format |
|---|---|
| System | `{"role":"system","content":"<escaped>"}` — static, in .data |
| User | `{"role":"user","content":"<escaped input>"}` — built dynamically |
| Assistant (text) | raw JSON of the `message` object from API response |
| Assistant (tool_calls) | raw JSON of the `message` object from API response |
| Tool result | `{"role":"tool","tool_call_id":"<id>","content":"<escaped result>"}` |

**Why raw JSON for assistant messages?**
OpenAI requires the assistant tool_calls message to be echoed back exactly as received
(including `tool_calls`, `content: null`, etc.).
Copying raw JSON eliminates the risk of losing fields during re-serialization.

The JSON parser stores `src_start`/`src_end` pointers in each node pointing to the
original buffer, enabling substring extraction without re-serialization.

---

## 3. Project Structure

```
asm_ai/
├── Makefile                  # Compilation, linking, clean, test
├── .gitignore                # *.o, agent, build/
├── README.md                 # Build and usage instructions
├── LICENSE                   # Apache 2.0
├── config.example            # Example configuration file
│
├── src/
│   ├── main.asm              # Entry point (_start), REPL, initialization
│   ├── constants.inc         # Constants: syscall numbers, buffer sizes, limits
│   ├── macros.inc            # NASM macros: SYSCALL, PROLOGUE/EPILOGUE, etc.
│   ├── structs.inc           # Structure definitions: json_node, msg_entry, etc.
│   │
│   ├── syscalls.asm          # Thin Linux x86_64 syscall wrappers
│   ├── strings.asm           # String operations (strlen, strcmp, memcpy, etc.)
│   ├── memory.asm            # Arena allocator (brk-based)
│   ├── io.asm                # Terminal I/O (read_line, print_str, print_num)
│   ├── config.asm            # Config file parser (KEY=VALUE format)
│   ├── curl.asm              # fork+pipe+execve wrapper for curl
│   ├── json_parser.asm       # Full recursive-descent JSON parser → DOM tree
│   ├── json_builder.asm      # JSON builder (template + dynamic insertion)
│   ├── json_access.asm       # DOM tree navigation (get by key/index, get string)
│   ├── history.asm           # Conversation history management
│   ├── agent.asm             # Agent loop, tool dispatch
│   └── weather.asm           # get_weather tool implementation (wttr.in)
│
└── tests/
    ├── test_strings.asm      # Unit tests: string operations
    ├── test_json_parser.asm  # Tests: JSON parser (hardcoded JSON → DOM verification)
    ├── test_json_builder.asm # Tests: JSON builder
    └── run_tests.sh          # Test runner script with PASS/FAIL reporting
```

### Makefile

```makefile
NASM      = nasm
NASM_FLAGS = -f elf64 -g -F dwarf -I src/
LD        = ld
LD_FLAGS  = -o

SRC_DIR   = src
BUILD_DIR = build
TARGET    = $(BUILD_DIR)/agent

SOURCES   = $(wildcard $(SRC_DIR)/*.asm)
OBJECTS   = $(patsubst $(SRC_DIR)/%.asm, $(BUILD_DIR)/%.o, $(SOURCES))

.PHONY: all clean test

all: $(TARGET)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/%.o: $(SRC_DIR)/%.asm $(SRC_DIR)/*.inc | $(BUILD_DIR)
	$(NASM) $(NASM_FLAGS) $< -o $@

$(TARGET): $(OBJECTS)
	$(LD) $(LD_FLAGS) $@ $^

clean:
	git clean -fdX

test: all
	@bash tests/run_tests.sh
```

**Note**: `-I src/` allows `%include "constants.inc"` without a path prefix.
Flags `-g -F dwarf` generate debug symbols (GDB).

### .gitignore

```
build/
*.o
config
```

### config.example

```
# OpenAI API key (required)
OPENAI_API_KEY=sk-your-key-here

# Model (optional, defaults to gpt-4o)
OPENAI_MODEL=gpt-4o

# Endpoint (optional, defaults to OpenAI)
OPENAI_ENDPOINT=https://api.openai.com/v1/chat/completions
```

---

## 4. System Constants and Limits

### constants.inc

```nasm
; === Linux x86_64 syscall numbers ===
SYS_READ        equ 0
SYS_WRITE       equ 1
SYS_OPEN        equ 2
SYS_CLOSE       equ 3
SYS_BRK         equ 12
SYS_PIPE        equ 22
SYS_DUP2        equ 33
SYS_FORK        equ 57
SYS_EXECVE      equ 59
SYS_EXIT        equ 60
SYS_WAIT4       equ 61

; === File descriptors ===
STDIN           equ 0
STDOUT          equ 1
STDERR          equ 2

; === open() flags ===
O_RDONLY        equ 0

; === Buffer sizes ===
INPUT_BUF_SIZE      equ 4096            ; 4 KB  — user input
RESPONSE_BUF_SIZE   equ 262144          ; 256 KB — curl response
REQUEST_BUF_SIZE    equ 524288          ; 512 KB — JSON request body
CONFIG_BUF_SIZE     equ 4096            ; 4 KB  — config file

; === Arena allocator ===
ARENA_SIZE          equ 2097152         ; 2 MB

; === Agent limits ===
MAX_MESSAGES        equ 100            ; max messages in history
MAX_TOOL_ROUNDS     equ 5              ; max tool-calling rounds per query
MAX_CONFIG_ENTRIES  equ 16             ; max entries in config file
MAX_CONFIG_KEY_LEN  equ 64
MAX_CONFIG_VAL_LEN  equ 512

; === JSON types ===
JSON_NULL       equ 0
JSON_BOOL       equ 1
JSON_NUMBER     equ 2
JSON_STRING     equ 3
JSON_ARRAY      equ 4
JSON_OBJECT     equ 5

; === History message types ===
MSG_SYSTEM      equ 0
MSG_USER        equ 1
MSG_ASSISTANT   equ 2
MSG_TOOL        equ 3

; === Error codes ===
ERR_OK              equ 0
ERR_ARENA_OOM       equ 1
ERR_JSON_SYNTAX     equ 2
ERR_CONFIG_MISSING  equ 3
ERR_CURL_FAILED     equ 4
ERR_API_ERROR       equ 5
ERR_BUFFER_OVERFLOW equ 6
ERR_FORK_FAILED     equ 7
```

---

## 5. Data Structures

### structs.inc

```nasm
; === JSON DOM Node ===
; Size: 40 bytes, 8-byte alignment
;
; type: JSON_NULL | JSON_BOOL | JSON_NUMBER | JSON_STRING | JSON_ARRAY | JSON_OBJECT
;
; Interpretation of data1/data2 depends on type:
;   JSON_STRING:  data1 = ptr to unescaped string, data2 = length
;   JSON_NUMBER:  data1 = ptr to raw text,          data2 = length
;   JSON_BOOL:    data1 = 0 (false) or 1 (true),    data2 = unused
;   JSON_NULL:    data1 = 0, data2 = 0
;   JSON_ARRAY:   data1 = ptr to json_node* array,  data2 = count
;   JSON_OBJECT:  data1 = ptr to json_kv array,     data2 = count
;
; src_start/src_end: pointers into the original JSON buffer (allow extraction
;                    of raw text for any node without re-serialization)

struc json_node
    .type:      resb 1        ; +0   JSON type
    .padding:   resb 7        ; +1   alignment padding
    .data1:     resq 1        ; +8   primary data (pointer or value)
    .data2:     resq 1        ; +16  secondary data (length or count)
    .src_start: resq 1        ; +24  ptr to start in source JSON
    .src_end:   resq 1        ; +32  ptr to end in source JSON (exclusive)
endstruc
; sizeof(json_node) = 40

; === JSON Key-Value Pair (for objects) ===
struc json_kv
    .key_ptr:   resq 1        ; +0   ptr to unescaped key
    .key_len:   resq 1        ; +8   key length
    .val_ptr:   resq 1        ; +16  ptr to json_node value
endstruc
; sizeof(json_kv) = 24

; === Conversation History Entry ===
; Each entry is a ready-made JSON fragment — for simple concatenation
struc msg_entry
    .json_ptr:  resq 1        ; +0   ptr to JSON string
    .json_len:  resq 1        ; +8   JSON string length
endstruc
; sizeof(msg_entry) = 16

; === Config Entry ===
struc config_entry
    .key_ptr:   resq 1
    .key_len:   resq 1
    .val_ptr:   resq 1
    .val_len:   resq 1
endstruc
; sizeof(config_entry) = 32

; === Arena State ===
struc arena_state
    .base:      resq 1        ; arena start (original brk)
    .current:   resq 1        ; current pointer (bump pointer)
    .limit:     resq 1        ; upper bound (base + ARENA_SIZE)
endstruc
```

---

## 6. Module Specification

### 6.1 macros.inc — NASM Macros

```nasm
; --- Syscall macro (1-6 arguments) ---
; Usage: SYSCALL SYS_WRITE, STDOUT, msg, msg_len
%macro SYSCALL 1-7
    mov rax, %1
    %if %0 >= 2
        mov rdi, %2
    %endif
    %if %0 >= 3
        mov rsi, %3
    %endif
    %if %0 >= 4
        mov rdx, %4
    %endif
    %if %0 >= 5
        mov r10, %5
    %endif
    %if %0 >= 6
        mov r8, %6
    %endif
    %if %0 >= 7
        mov r9, %7
    %endif
    syscall
%endmacro

; --- Function prologue/epilogue ---
%macro PROLOGUE 0
    push rbp
    mov rbp, rsp
%endmacro

%macro EPILOGUE 0
    mov rsp, rbp
    pop rbp
    ret
%endmacro

; --- String definition with automatic length ---
%macro DEFSTR 2
    %1:     db %2
    %1_len: equ $ - %1
%endmacro
```

### 6.2 syscalls.asm — Syscall Wrappers

Thin wrappers — each sets registers and executes `syscall`, returns result in `rax`.
Error checking (`rax < 0`) is the caller's responsibility, NOT the wrapper's.

**Exported symbols (global):**

| Function | Signature | Description |
|---|---|---|
| `sys_read` | (fd, buf, count) → bytes_read | SYS_READ wrapper |
| `sys_write` | (fd, buf, count) → bytes_written | SYS_WRITE wrapper |
| `sys_open` | (path, flags, mode) → fd | SYS_OPEN wrapper |
| `sys_close` | (fd) → 0 | SYS_CLOSE wrapper |
| `sys_brk` | (addr) → new_brk | SYS_BRK wrapper |
| `sys_pipe` | (pipefd_ptr) → 0 | SYS_PIPE wrapper |
| `sys_dup2` | (oldfd, newfd) → newfd | SYS_DUP2 wrapper |
| `sys_fork` | () → pid (0 in child, >0 in parent) | SYS_FORK wrapper |
| `sys_execve` | (path, argv, envp) → does not return | SYS_EXECVE wrapper |
| `sys_exit` | (code) → does not return | SYS_EXIT wrapper |
| `sys_wait4` | (pid, status_ptr, options, rusage) → pid | SYS_WAIT4 wrapper |

**Example implementation:**
```nasm
; sys_write(rdi=fd, rsi=buf, rdx=count)
global sys_write
sys_write:
    mov rax, SYS_WRITE
    syscall              ; rdi, rsi, rdx already set by ABI
    ret
```

### 6.3 strings.asm — String Operations

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `str_len` | (ptr) → length | Null-terminated string length |
| `str_len_n` | (ptr, max_len) → length | Length with limit (safe) |
| `str_cmp` | (s1, s2) → 0/neg/pos | Null-terminated comparison |
| `str_ncmp` | (s1, s2, n) → 0/neg/pos | Compare up to n bytes |
| `str_cmp_len` | (s1, s1_len, s2, s2_len) → 0/1 | Compare with explicit lengths |
| `mem_copy` | (dst, src, n) → dst | Copy n bytes |
| `mem_set` | (dst, byte, n) → dst | Fill n bytes |
| `str_find` | (haystack, h_len, needle, n_len) → offset or -1 | Substring search |
| `str_copy` | (dst, src, max_len) → bytes_copied | Copy with limit |
| `int_to_str` | (value, buf) → length | Convert int → ASCII decimal |
| `str_to_int` | (ptr, len) → value | Convert ASCII decimal → int |
| `json_escape` | (dst, dst_max, src, src_len) → escaped_len | JSON escape: " → \\", \ → \\\\, etc. |
| `json_unescape` | (dst, dst_max, src, src_len) → unescaped_len | Reverse process |

**Implementation notes:**
- `str_find` — simple brute-force O(n*m) is sufficient for our data sizes
- `json_escape` — must handle: `"`, `\`, control chars (0x00-0x1F → `\uXXXX`), `/` (optional)
- `json_unescape` — must handle: `\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t`, `\uXXXX`
  - For `\uXXXX`: convert to UTF-8 (1-3 bytes for BMP). Surrogates (4 bytes) can be skipped in PoC.
- Optimization: for buffers >64 bytes, `rep movsb` can be used (fast string ops on modern CPUs)

### 6.4 memory.asm — Arena Allocator

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `arena_init` | () → 0 or ERR | Initialize arena (reserve via brk) |
| `arena_alloc` | (size) → ptr or 0 | Allocate with 8-byte alignment |
| `arena_mark` | () → mark_value | Save current position |
| `arena_reset` | (mark_value) → void | Reset to saved position |
| `arena_alloc_string` | (src, len) → ptr | Allocate and copy a string |

```nasm
; arena_alloc(rdi = size) → rax = pointer or 0 (OOM)
arena_alloc:
    ; Align to 8 bytes: size = (size + 7) & ~7
    add rdi, 7
    and rdi, ~7

    mov rax, [arena_current]
    lea rcx, [rax + rdi]
    cmp rcx, [arena_limit]
    ja .oom

    mov [arena_current], rcx
    ret   ; rax = pointer to allocated memory

.oom:
    xor eax, eax   ; return NULL
    ret
```

### 6.5 io.asm — Terminal I/O

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `print_str` | (ptr, len) → void | Write to stdout |
| `print_cstr` | (ptr) → void | Write null-terminated string to stdout |
| `print_line` | (ptr, len) → void | Like print_str + newline |
| `print_err` | (ptr, len) → void | Write to stderr |
| `read_line` | (buf, max_len) → bytes_read | Read line from stdin (until \n or EOF) |

**Notes:**
- `read_line` — reads byte-by-byte (`sys_read` with count=1) until `\n` or max_len.
  Alternative: read a block and scan for `\n` — faster for large inputs,
  but complicates buffering. For interactive terminals, byte-by-byte is fine
  (the terminal already buffers by line in cooked mode).
- `read_line` must strip the trailing `\n` from the buffer (not include it in result).

### 6.6 config.asm — Config File Parser

File format:
```
# Comment
KEY=VALUE
KEY2=value with spaces
```

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `config_load` | (path) → 0 or ERR | Load and parse config file |
| `config_get` | (key, key_len) → (val_ptr, val_len) or (0, 0) | Retrieve a value |

**Internal data (.bss):**
```nasm
config_buf:     resb CONFIG_BUF_SIZE
config_entries: resb MAX_CONFIG_ENTRIES * config_entry_size
config_count:   resq 1
```

**`config_load` algorithm:**
1. `sys_open(path, O_RDONLY)` → fd
2. `sys_read(fd, config_buf, CONFIG_BUF_SIZE)` → bytes
3. `sys_close(fd)`
4. Iterate over lines (scan for `\n`):
   - Skip lines starting with `#` or empty lines
   - Find `=` — left side is key, right side is value
   - Save pointers into `config_entries[]`
   - Increment `config_count`

**Note:** Pointers in config_entries point directly into `config_buf`
(zero-copy). The buffer is modified in-place: `\n` and `=` are replaced with
null bytes for convenient string comparison.

### 6.7 curl.asm — curl Process Wrapper

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `curl_post` | (url, url_len, auth_hdr, auth_len, body, body_len, out_buf, out_max) → bytes_read or ERR | HTTP POST with body |
| `curl_get` | (url, url_len, out_buf, out_max) → bytes_read or ERR | HTTP GET |

**`curl_post` algorithm:**
```
1. sys_pipe(stdin_pipe)    → [read_fd, write_fd]   for body → curl
2. sys_pipe(stdout_pipe)   → [read_fd, write_fd]   for curl → agent
3. sys_fork()

CHILD (rax == 0):
    sys_dup2(stdin_pipe[0], STDIN)       ; stdin from pipe
    sys_dup2(stdout_pipe[1], STDOUT)     ; stdout to pipe
    sys_close(stdin_pipe[0])
    sys_close(stdin_pipe[1])
    sys_close(stdout_pipe[0])
    sys_close(stdout_pipe[1])

    ; Build argv on the stack:
    ;   [0] = "/usr/bin/curl"
    ;   [1] = "-s"              (silent — no progress bar)
    ;   [2] = "-X"
    ;   [3] = "POST"
    ;   [4] = url
    ;   [5] = "-H"
    ;   [6] = "Content-Type: application/json"
    ;   [7] = "-H"
    ;   [8] = auth_header       (e.g. "Authorization: Bearer sk-...")
    ;   [9] = "-d"
    ;  [10] = "@-"              (read body from stdin)
    ;  [11] = "--max-time"
    ;  [12] = "30"              (30s timeout)
    ;  [13] = NULL
    sys_execve("/usr/bin/curl", argv, 0)
    sys_exit(127)               ; execve failed

PARENT (rax > 0):
    child_pid = rax
    sys_close(stdin_pipe[0])    ; we don't read from stdin pipe
    sys_close(stdout_pipe[1])   ; we don't write to stdout pipe

    ; Send body to curl
    sys_write(stdin_pipe[1], body, body_len)
    sys_close(stdin_pipe[1])    ; signal EOF

    ; Read response from curl (loop, pipe buffer is limited)
    total_read = 0
    loop:
        n = sys_read(stdout_pipe[0], out_buf + total_read, out_max - total_read)
        if n <= 0: break
        total_read += n
        if total_read >= out_max: break   ; buffer full — overflow protection
    sys_close(stdout_pipe[0])

    ; Wait for child to finish
    sys_wait4(child_pid, &status, 0, 0)
    ; Check exit code from status (WEXITSTATUS = (status >> 8) & 0xFF)

    return total_read
```

`curl_get` — analogous, but without the stdin pipe and without the `-d @-` flag.
The wttr.in URL does not require an Authorization header.

**Building argv on the stack:**
```nasm
; argv must be a NULL-terminated pointer array
; Build on the stack from the end:
    push 0                      ; argv[N] = NULL (terminator)
    lea rax, [str_max_time_val] ; "30"
    push rax                    ; argv[12]
    lea rax, [str_max_time]     ; "--max-time"
    push rax                    ; argv[11]
    ; ... etc ...
    mov rsi, rsp                ; rsi = argv (pointer to array on stack)
```

### 6.8 json_parser.asm — Recursive-Descent JSON Parser

This is the largest module (~600-800 lines).

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `json_parse` | (input_ptr, input_len) → json_node* or NULL | Parse a complete JSON document |

**Parser state** — held in callee-saved registers:
```
r12 = current position in buffer (cursor)
r13 = end of buffer (past-the-end pointer)
r14 = (reserved for internal use)
```

**Call tree:**
```
json_parse
  └→ json_parse_value
       ├→ json_parse_object     (if '{')
       │   └→ json_parse_string  (key)
       │   └→ json_parse_value   (value — recursion)
       ├→ json_parse_array      (if '[')
       │   └→ json_parse_value   (element — recursion)
       ├→ json_parse_string     (if '"')
       ├→ json_parse_number     (if '-' or digit)
       ├→ json_parse_bool       (if 't' or 'f')
       └→ json_parse_null       (if 'n')
```

**Internal helpers:**
- `skip_whitespace` — advances r12 past spaces/tabs/newlines
- `expect_char(char)` — checks current char, advances r12, errors on mismatch
- `peek_char()` — returns current char WITHOUT advancing r12
- `alloc_node()` — `arena_alloc(sizeof json_node)`, zero-initializes

**Implementation details:**

**json_parse_string:**
```
1. expect_char('"')
2. save r12 as start
3. Scan to closing '"':
   - If current char == '\': skip 2 chars (escape sequence)
   - If current char == '"': end of string
   - If r12 >= r13: error (unterminated string)
4. raw_start, raw_len = (start, current - start)  ; without quotes
5. Allocate buffer = arena_alloc(raw_len)
6. json_unescape(buffer, raw_len, raw_start, raw_len) → actual_len
7. Allocate json_node:
   - type = JSON_STRING
   - data1 = buffer (unescaped)
   - data2 = actual_len
   - src_start = start - 1  (including opening quote)
   - src_end = r12 + 1      (past closing quote if not yet advanced)
8. Advance r12 past '"'
9. Return node
```

**json_parse_object:**
```
1. Save src_start = r12 - 1  (position of '{')
2. expect_char('{')
3. skip_whitespace
4. if peek_char == '}': empty object → consume, return node with count=0
5. Temporary kv-pair array (on stack OR in arena with headroom):
   - Allocate json_kv[32] (max 32 pairs per object; expandable if needed)
   count = 0
6. Loop:
   a. skip_whitespace
   b. json_parse_string → key_node
   c. skip_whitespace, expect_char(':')
   d. skip_whitespace
   e. json_parse_value → val_node    (RECURSION)
   f. kv_array[count] = { key_node.data1, key_node.data2, val_node_ptr }
   g. count++
   h. skip_whitespace
   i. peek_char:
      - ',': consume, continue loop
      - '}': consume, break
      - other: syntax error
7. Allocate final kv array in arena: arena_alloc(count * sizeof json_kv)
   Copy from temporary
8. Allocate json_node:
   - type = JSON_OBJECT
   - data1 = kv_array_ptr
   - data2 = count
   - src_start = saved
   - src_end = r12  (past '}')
9. Return node
```

**json_parse_array** — analogous, but stores an array of json_node* instead of kv-pairs.

**json_parse_number:**
```
1. Save start = r12
2. If '-': advance r12
3. Scan digits (0-9)
4. If '.': scan more digits (fractional part)
5. If 'e' or 'E': scan optional sign, then digits (exponent)
6. raw = (start, r12 - start)
7. Allocate json_node:
   - type = JSON_NUMBER
   - data1 = ptr to raw text (points directly into input buffer)
   - data2 = length
   - src_start = start
   - src_end = r12
8. Return node
```

**Recursion depth note:**
Deeply nested JSON ({{{...}}}) consumes stack (each call frame ~32-64 bytes).
With the default 8 MB stack, the limit is ~100 K levels — unreachable in practice
for normal API responses. Still, a recursion depth counter (max 64) is worth adding
as a safeguard against malformed input.

### 6.9 json_builder.asm — JSON Builder

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `jb_init` | (buf, max_len) → void | Initialize builder |
| `jb_append_raw` | (str, len) → 0/ERR | Append raw text |
| `jb_append_str` | (str, len) → 0/ERR | Append JSON string with escaping and quotes |
| `jb_append_int` | (value) → 0/ERR | Append a number |
| `jb_obj_open` | () → 0/ERR | Append `{` |
| `jb_obj_close` | () → 0/ERR | Append `}` |
| `jb_arr_open` | () → 0/ERR | Append `[` |
| `jb_arr_close` | () → 0/ERR | Append `]` |
| `jb_key` | (key, len) → 0/ERR | Append `"key":` |
| `jb_comma` | () → 0/ERR | Append `,` |
| `jb_null` | () → 0/ERR | Append `null` |
| `jb_get_result` | () → (ptr, len) | Retrieve the built JSON |

**Builder state** — in static variables (.bss):
```nasm
jb_buf:     resq 1     ; pointer to buffer
jb_pos:     resq 1     ; current position (offset)
jb_max:     resq 1     ; maximum buffer size
```

Every `jb_*` function checks `jb_pos + append_len < jb_max` before writing
(**bounds checking** — buffer overflow protection).

**Request body build algorithm:**
```nasm
build_openai_request:
    ; jb_init(request_buf, REQUEST_BUF_SIZE)
    ; jb_obj_open()                             →  {
    ; jb_key("model", 5)                        →  "model":
    ; jb_append_str(model_name, model_len)      →  "gpt-4o"
    ; jb_comma()                                →  ,
    ; jb_key("messages", 8)                     →  "messages":
    ; jb_arr_open()                             →  [
    ;
    ; ; System message (static)
    ; jb_append_raw(system_msg_json, ...)       →  {"role":"system","content":"..."}
    ;
    ; ; Iterate over history
    ; for i = 0 to msg_count-1:
    ;   jb_comma()
    ;   jb_append_raw(messages[i].json, messages[i].json_len)
    ;
    ; jb_arr_close()                            →  ]
    ; jb_comma()
    ; jb_key("tools", 5)                        →  "tools":
    ; jb_arr_open()
    ; jb_append_raw(tool_definition, tool_def_len) → {...tool def...}
    ; jb_arr_close()
    ; jb_obj_close()                            →  }
```

### 6.10 json_access.asm — DOM Navigation

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `json_obj_get` | (node*, key, key_len) → json_node* or NULL | Get value by key |
| `json_arr_get` | (node*, index) → json_node* or NULL | Get element by index |
| `json_arr_len` | (node*) → count | Array length |
| `json_get_str` | (node*) → (ptr, len) | Extract string (data1, data2) |
| `json_get_int` | (node*) → int64 | Parse number node to int (simple cases) |
| `json_get_bool` | (node*) → 0/1 | Extract boolean value |
| `json_is_null` | (node*) → 0/1 | Test for null |
| `json_source` | (node*) → (src_start, src_end) | Pointers into raw JSON |

**json_obj_get** — linear scan over json_kv array:
```nasm
; rdi = json_node* (must be JSON_OBJECT)
; rsi = key_ptr
; rdx = key_len
; Returns: rax = json_node* for value, or NULL
json_obj_get:
    cmp byte [rdi + json_node.type], JSON_OBJECT
    jne .ret_null
    mov rcx, [rdi + json_node.data2]      ; count
    mov r8,  [rdi + json_node.data1]      ; kv_array_ptr
    test rcx, rcx
    jz .ret_null
.loop:
    ; Compare key
    cmp [r8 + json_kv.key_len], rdx
    jne .next
    push rdi rsi rdx rcx r8
    mov rdi, [r8 + json_kv.key_ptr]
    ; rsi = key_ptr (already set)
    ; rdx = key_len (already set)
    call str_cmp_len                       ; compare with explicit lengths
    pop r8 rcx rdx rsi rdi
    test eax, eax
    jnz .next
    ; Found!
    mov rax, [r8 + json_kv.val_ptr]
    ret
.next:
    add r8, json_kv_size
    dec rcx
    jnz .loop
.ret_null:
    xor eax, eax
    ret
```

### 6.11 history.asm — Conversation History Management

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `history_init` | () → void | Initialize (zero msg_count) |
| `history_add_user` | (input, len) → 0/ERR | Add user message |
| `history_add_raw_assistant` | (raw_json, len) → 0/ERR | Add raw JSON assistant message |
| `history_add_tool` | (tc_id, tc_id_len, result, result_len) → 0/ERR | Add tool result |
| `history_clear` | () → void | Clear history |
| `history_get_count` | () → count | Number of messages |
| `history_get_entry` | (index) → msg_entry* | Get entry by index |

**Data (.bss):**
```nasm
msg_entries: resb MAX_MESSAGES * msg_entry_size
msg_count:   resq 1
```

**history_add_user** — builds JSON fragment in arena:
```
1. Calculate required size:
   overhead = len('{"role":"user","content":""}') = 26
   escaped_len = json_escape(NULL, 0, input, len)   ; dry-run — compute size only
   total = overhead + escaped_len
2. buf = arena_alloc(total)
3. Copy prefix: {"role":"user","content":"
4. json_escape(buf + offset, ..., input, len)
5. Copy suffix: "}
6. Save msg_entries[msg_count] = { buf, total }
7. msg_count++
```

**history_add_tool** — analogous:
```json
{"role":"tool","tool_call_id":"<id>","content":"<result>"}
```

**history_add_raw_assistant** — simpler, since we copy raw JSON:
```
1. buf = arena_alloc_string(raw_json, len)
2. But we need to wrap it in a message object:
   → No! In OpenAI history, an assistant message IS an object with role/content/tool_calls.
   → The raw JSON from the API response IS exactly that object (choices[0].message).
   → Copy as-is.
3. msg_entries[msg_count] = { buf, len }
4. msg_count++
```

### 6.12 agent.asm — Agent Loop

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `agent_init` | () → void | Initialization (load config, etc.) |
| `agent_handle_input` | (input, len) → void | Handle one user query (full loop) |
| `tool_dispatch` | (name, name_len, args_json, args_json_len) → (result, result_len) | Tool dispatch |

**Pseudocode for agent_handle_input — fully detailed:**

```nasm
agent_handle_input:
    PROLOGUE
    ; Save input in callee-saved registers
    mov r12, rdi                    ; input ptr
    mov r13, rsi                    ; input len
    xor r14d, r14d                  ; tool_rounds = 0

    ; Add user message to history
    mov rdi, r12
    mov rsi, r13
    call history_add_user

.agent_loop:
    ; Check round limit
    cmp r14, MAX_TOOL_ROUNDS
    jge .too_many_rounds

    ; Build request body
    call build_openai_request       ; result in request_buf

    ; Send to OpenAI
    ; curl_post(endpoint, endpoint_len, auth_header, auth_len,
    ;           request_buf, request_len, response_buf, RESPONSE_BUF_SIZE)
    ; → rax = bytes_read or < 0 (error)
    ; (arguments loaded from config and buffers)
    call send_to_openai
    test rax, rax
    js .curl_error
    mov r15, rax                    ; response_len

    ; Parse response
    call arena_mark
    push rax                        ; save mark on stack

    mov rdi, response_buf
    mov rsi, r15
    call json_parse
    test rax, rax
    jz .parse_error
    mov rbx, rax                    ; root node

    ; Check for error in response
    ; ... (see pseudocode in section 1.2) ...

    ; Extract finish_reason
    ; ... navigate: choices → [0] → finish_reason ...
    ; Compare with "tool_calls" vs "stop"

    ; If tool_calls:
    ;   → add raw assistant message to history
    ;   → parse tool_calls, call tool_dispatch for each
    ;   → add results to history
    ;   → arena_reset(mark)
    ;   → inc r14
    ;   → jmp .agent_loop

    ; If stop:
    ;   → extract content
    ;   → add raw assistant message to history
    ;   → print content
    ;   → arena_reset(mark)
    ;   → EPILOGUE

.too_many_rounds:
    ; Print error about exceeded tool round limit
    EPILOGUE

.curl_error:
    ; Print error about curl failure
    EPILOGUE

.parse_error:
    ; Print raw response (debug) + parse error
    pop rax
    call arena_reset
    EPILOGUE
```

### 6.13 weather.asm — get_weather Tool

**Exported symbols:**

| Function | Signature | Description |
|---|---|---|
| `tool_weather` | (args_json, args_len, result_buf, result_max) → result_len | Fetch weather |

**Algorithm:**
```
1. arena_mark()
2. json_unescape(tmp_buf, ..., args_json, args_len)   ; unescape nested JSON
3. json_parse(tmp_buf, ...) → args_dom
4. city_node = json_obj_get(args_dom, "city")
5. city_str, city_len = json_get_str(city_node)
6. Build URL: "wttr.in/<city>?format=3"
   - Note: city may contain spaces — replace with '+' or %20
7. curl_get(url, url_len, result_buf, result_max) → result_len
8. arena_reset(mark)
9. return result_len
```

wttr.in with `?format=3` returns e.g.: `Warsaw: ⛅️  +15°C\n`
This simple text result is ideal to pass back to the LLM as a tool result.

### 6.14 main.asm — Entry Point

```nasm
global _start

_start:
    ; === 1. Initialization ===
    call arena_init
    test rax, rax
    jnz .fatal_error

    ; Load configuration
    lea rdi, [config_path]          ; "config" (relative path)
    call config_load
    test rax, rax
    jnz .config_error

    ; Verify API key is present
    lea rdi, [str_api_key_name]     ; "OPENAI_API_KEY"
    mov rsi, 14
    call config_get
    test rax, rax
    jz .missing_api_key

    ; Initialize history
    call history_init

    ; Print welcome banner
    lea rdi, [banner_msg]
    mov rsi, banner_msg_len
    call print_str

    ; === 2. REPL loop ===
.repl_loop:
    ; Print prompt
    lea rdi, [prompt_str]           ; "> "
    mov rsi, prompt_str_len
    call print_str

    ; Read input
    lea rdi, [input_buf]
    mov rsi, INPUT_BUF_SIZE
    call read_line
    test rax, rax
    jz .eof                         ; EOF (Ctrl+D)
    js .read_error

    mov r12, rax                    ; input_len

    ; Check for special commands
    lea rdi, [input_buf]
    lea rsi, [cmd_quit]             ; "/quit"
    mov rdx, 5
    call str_ncmp
    test eax, eax
    jz .exit_clean

    lea rdi, [input_buf]
    lea rsi, [cmd_clear]            ; "/clear"
    mov rdx, 6
    call str_ncmp
    test eax, eax
    jz .do_clear

    ; Empty lines — ignore
    cmp r12, 0
    je .repl_loop

    ; Handle input through agent
    lea rdi, [input_buf]
    mov rsi, r12
    call agent_handle_input

    jmp .repl_loop

.do_clear:
    call history_clear
    ; Print confirmation
    jmp .repl_loop

.eof:
.exit_clean:
    mov rdi, 0
    call sys_exit

.config_error:
    ; "Error: Cannot load config file."
    jmp .fatal_exit

.missing_api_key:
    ; "Error: OPENAI_API_KEY not found in config."
    jmp .fatal_exit

; ...
```

**Initialized data (.data):**
```nasm
section .data
    DEFSTR banner_msg, "=== ASM AI Agent ===", 10, "Type /quit to exit, /clear to reset.", 10, 10
    DEFSTR prompt_str, "> "
    DEFSTR config_path, "config", 0
    DEFSTR str_api_key_name, "OPENAI_API_KEY"
    DEFSTR cmd_quit, "/quit"
    DEFSTR cmd_clear, "/clear"

    ; System prompt
    DEFSTR system_prompt, "You are a helpful AI assistant. You have access to the get_weather tool to check current weather conditions for any city."
    ; Pre-built system message JSON
    DEFSTR system_msg_json, '{"role":"system","content":"You are a helpful AI assistant. You have access to the get_weather tool to check current weather conditions for any city."}'

    ; Tool definition — static JSON
    tool_definition: db '{"type":"function","function":{"name":"get_weather",'
                     db '"description":"Get current weather for a city",'
                     db '"parameters":{"type":"object","properties":{'
                     db '"city":{"type":"string","description":"City name"}},'
                     db '"required":["city"]}}}'
    tool_definition_len: equ $ - tool_definition

    ; OpenAI endpoint URL
    DEFSTR default_endpoint, "https://api.openai.com/v1/chat/completions"
    DEFSTR default_model, "gpt-4o"

    ; curl path and flags
    DEFSTR curl_path, "/usr/bin/curl", 0
    DEFSTR curl_flag_s, "-s", 0
    DEFSTR curl_flag_X, "-X", 0
    DEFSTR curl_flag_POST, "POST", 0
    DEFSTR curl_flag_GET, "GET", 0
    DEFSTR curl_flag_H, "-H", 0
    DEFSTR curl_flag_d, "-d", 0
    DEFSTR curl_flag_stdin, "@-", 0
    DEFSTR curl_flag_max_time, "--max-time", 0
    DEFSTR curl_flag_timeout, "30", 0
    DEFSTR content_type_hdr, "Content-Type: application/json", 0
    DEFSTR auth_hdr_prefix, "Authorization: Bearer "
```

**Uninitialized data (.bss):**
```nasm
section .bss
    input_buf:       resb INPUT_BUF_SIZE
    response_buf:    resb RESPONSE_BUF_SIZE
    request_buf:     resb REQUEST_BUF_SIZE
    config_buf:      resb CONFIG_BUF_SIZE
    auth_header:     resb 600              ; "Authorization: Bearer " + API key
    auth_header_len: resq 1
```

---

## 7. Key Algorithms

### 7.1 Building the Authorization Header

At startup (after config_load):
```
1. Copy "Authorization: Bearer " to auth_header
2. Copy OPENAI_API_KEY value after the prefix
3. Append null byte
4. Calculate and save auth_header_len
```

### 7.2 Handling \uXXXX in JSON Unescape

```
1. Read 4 hex digits → codepoint (uint16)
2. Convert to UTF-8:
   - codepoint <= 0x7F:    1 byte  [0xxxxxxx]
   - codepoint <= 0x7FF:   2 bytes [110xxxxx 10xxxxxx]
   - codepoint <= 0xFFFF:  3 bytes [1110xxxx 10xxxxxx 10xxxxxx]
3. Surrogates (0xD800-0xDFFF): require a pair (\uD800\uDC00).
   PoC: skip — emit replacement character (U+FFFD) or literal \uXXXX.
```

### 7.3 URL-encoding City Name (for wttr.in)

```
Iterate over characters of city_str:
  - a-z, A-Z, 0-9, '-', '.', '_', '~': copy as-is
  - space: replace with '+'
  - other: replace with %XX (hex)
```

### 7.4 Pipe Read Loop (curl_post)

```nasm
; rdi = fd (stdout_pipe read end)
; rsi = buf
; rdx = max_size
; Returns: rax = total bytes read
read_all_from_pipe:
    push rbx r12 r13
    mov rbx, rdi            ; fd
    mov r12, rsi            ; buf
    xor r13d, r13d          ; total = 0
.loop:
    mov rdi, rbx
    lea rsi, [r12 + r13]
    mov rdx, RESPONSE_BUF_SIZE
    sub rdx, r13
    jle .done               ; buffer full
    call sys_read
    test rax, rax
    jle .done               ; EOF or error
    add r13, rax
    jmp .loop
.done:
    mov rax, r13
    pop r13 r12 rbx
    ret
```

---

## 8. Implementation Phases

### ✅ Phase 1: Foundation ("Hello World")

**Files:** `main.asm`, `constants.inc`, `macros.inc`, `syscalls.asm`, `io.asm`, `Makefile`, `config.example`

**Goal:** Program compiles, prints banner, reads a line, echoes it back.

**✅ Milestone:** `make && ./build/agent` prints banner, waits for input, echoes it.

**Implementation details:**
- `_start` → print banner → loop: print prompt → read_line → print_line → repeat
- `/quit` — exit
- Fully functional Makefile (all, clean, mkdir build)
- .gitignore in place

**Estimated size:** ~400 lines (includes + 3 asm files)

---

### Phase 2: Strings and Memory

**Files:** `strings.asm`, `memory.asm`, `structs.inc`

**Goal:** String utilities and arena allocator work and are tested.

**Milestone:** test_strings links and passes — verifies strlen, strcmp, memcpy, json_escape, json_unescape, int_to_str.

**Implementation details:**
- Every string function with full bounds checking
- Arena: init → alloc a few hundred bytes → mark → alloc more → reset → alloc again (verify pointer rewound)
- json_escape/json_unescape: security-critical — must correctly handle `"`, `\`, `\n`, `\t`, `\uXXXX`

**Estimated size:** ~450 lines

---

### Phase 3: Config

**Files:** `config.asm`

**Goal:** Load `config` file, extract API key.

**Milestone:** Program loads config and prints "API key loaded (length: N)".

**Implementation details:**
- Line-by-line parsing
- Handle comments (#), empty lines, missing values, trailing whitespace
- Build auth_header: "Authorization: Bearer " + key

**Estimated size:** ~200 lines

---

### Phase 4: curl Wrapper

**Files:** `curl.asm`

**Goal:** curl_get and curl_post functions work.

**Milestone #1:** `curl_get("http://httpbin.org/get")` — result printed to stdout.
**Milestone #2:** `curl_post` with hardcoded JSON body to an echo endpoint.

**Implementation details:**
- Building argv on the stack — critical section (easy to introduce alignment and null-termination bugs)
- 2 pipes, fork, dup2 × 2, close × 4 (unused ends), execve
- Read loop, waitpid, exit code check
- Error handling: fork failed, pipe failed, execve failed, curl non-zero exit

**Estimated size:** ~350 lines

**Critical note:** This is the riskiest module for file descriptor leaks.
Every error path MUST close all open descriptors.

---

### Phase 5: JSON Parser

**Files:** `json_parser.asm`, `json_access.asm`

**Goal:** Full parser + DOM tree navigation.

**Milestone:** test_json_parser parses several hardcoded JSON inputs (simple object, nested objects, array, strings with escapes, numbers, null, bool) and verifies the DOM structure.

**Implementation details:**
- Recursive descent — 7 parse procedures + 3 helpers
- Node allocation via arena_alloc
- src_start/src_end stored in every node
- Temporary kv/element arrays — allocated in arena with headroom (or on stack)
- json_access: linear O(n) key search — sufficient for <100 keys per object

**Estimated size:** ~800 lines (parser) + ~200 lines (access) = ~1000 lines

**This module requires the most careful testing.**
Suggested test cases:
1. `{}` — empty object
2. `[]` — empty array
3. `{"key": "value"}` — simple object
4. `{"a": {"b": {"c": 42}}}` — nested objects
5. `[1, "two", true, null, [3]]` — mixed array
6. `{"msg": "hello \"world\"\\n"}` — string with escape sequences
7. `{"x": -3.14e+2}` — number with exponent
8. Hardcoded fragment of a real OpenAI response
9. Fragment with tool_calls
10. Malformed JSON — verify graceful error handling

---

### Phase 6: JSON Builder

**Files:** `json_builder.asm`

**Goal:** Build valid JSON request bodies.

**Milestone:** build_openai_request with hardcoded history produces valid JSON (verified by parsing it back with the Phase 5 parser).

**Implementation details:**
- Builder with bounds checking on every append operation
- Key point: `jb_append_str` must correctly escape user content
  (protection against JSON injection — malicious input with `"` or `\`)

**Estimated size:** ~300 lines

---

### Phase 7: OpenAI API Integration (MVP — single shot)

**Files:** `agent.asm` (partial), `history.asm` (partial)

**Goal:** Agent sends one query to OpenAI and prints the response.

**Milestone:** User types "Hello!", agent sends to API, parses response, prints content.

**Implementation details:**
- Build request body with a single user message
- curl_post to endpoint with auth header
- Parse response: choices[0].message.content
- Handle API error (the `"error"` field in response)
- At this stage: NO tool_calls, NO history

**Estimated size:** ~200 lines

---

### Phase 8: Conversation History (Multi-turn)

**Files:** `history.asm` (full), extend `agent.asm`

**Goal:** Full multi-turn — agent remembers context.

**Milestone:** Conversation:
```
> My name is Alice.
Agent: Nice to meet you, Alice!
> What is my name?
Agent: Your name is Alice.
```

**Implementation details:**
- history_add_user, history_add_raw_assistant
- build_openai_request iterates over history
- System message as first element of messages array
- Handle /clear (reset history)

**Estimated size:** ~250 lines (new history module + agent modifications)

---

### Phase 9: Agent Loop with Tool Calling

**Files:** `agent.asm` (full), `weather.asm`

**Goal:** Agent detects tool_calls, executes the tool, returns result to LLM.

**Milestone:**
```
> What's the weather like in Warsaw?
[Tool call: get_weather(city="Warsaw")]
[Tool result: Warsaw: ⛅  +15°C]
Agent: The current weather in Warsaw is partly cloudy with a temperature of 15°C.
```

**Implementation details:**
- Detect finish_reason == "tool_calls"
- Extract tool_calls array: id, function.name, function.arguments
- tool_dispatch: compare name with "get_weather"
- Parse nested JSON in arguments (unescape + parse)
- weather.asm: build wttr.in URL, curl_get, return result
- history_add_tool (with tool_call_id)
- Re-query LLM (loop) with MAX_TOOL_ROUNDS limit
- Handle multiple tool_calls in a single response (iterate over array)

**Estimated size:** ~400 lines

---

### Phase 10: Polish and Documentation

**Goal:** Robustness, UX, documentation.

**Tasks:**
1. **Error messages** — clear messages for all error scenarios
2. **Edge cases:**
   - Empty input (ignore)
   - Very long input (truncate with warning)
   - curl timeout (--max-time)
   - curl not in system (execve returns -1)
   - API response exceeding buffer (graceful truncation)
   - Malformed JSON from API (print raw + error)
3. **README.md** — complete instructions:
   - Requirements: Linux x86_64, NASM, ld, curl
   - Build: `make`
   - Config: copy config.example → config, fill in API key
   - Usage: `./build/agent`
   - Commands: `/quit`, `/clear`
   - Architecture diagram
4. **Code comments** — every module with a header describing its purpose,
   every non-trivial instruction sequence with a comment
5. **Optional**: display token usage from API response

**Estimated size:** ~200 lines of code + documentation

---

## 9. Testing Strategy

### 9.1 Unit Tests (Assembly)

Each test is a separate .asm file compiled and linked with the module under test.
Testing framework: minimalist — `ASSERT_EQ`, `ASSERT_STR_EQ`, `TEST_PASS`, `TEST_FAIL` macros.

```nasm
; In macros.inc or test_macros.inc:
%macro ASSERT_EQ 2
    cmp %1, %2
    je %%pass
    ; print FAIL + test name
    jmp test_failed
%%pass:
%endmacro
```

`tests/run_tests.sh` compiles and runs each test, reports PASS/FAIL.

### 9.2 Integration Tests (Manual)

| # | Test | Verification |
|---|------|-------------|
| 1 | `echo "Hello" \| ./build/agent` | Agent responds sensibly |
| 2 | Weather query | Tool call executed, result correct |
| 3 | Multi-turn with context | Agent remembers previous messages |
| 4 | `/clear` + context query | Agent does NOT remember |
| 5 | `/quit` | Clean exit (exit code 0) |
| 6 | Ctrl+D (EOF) | Clean exit |
| 7 | Missing config file | Readable error message |
| 8 | Invalid API key | Agent prints API error |
| 9 | Missing curl | Message about missing curl |
| 10 | Very long input (>4KB) | Graceful truncation |

### 9.3 JSON Parser Tests

Hardcoded JSON strings in test_json_parser.asm, DOM tree verification:
- Type of every node
- String values
- Array/object element counts
- src_start/src_end — compare with expected substring

### 9.4 curl Mocking (Optional)

Shell script `tests/mock_curl.sh` instead of real curl — returns predefined responses.
Activated by providing the full path in config or via an environment variable.

---

## 10. Error Handling

### General Strategy

Every syscall returns its result in `rax`. A negative value (`js` / `test rax, rax` + `js`) indicates an error.

**3 levels of handling:**
1. **Fatal** (cannot continue) — e.g. arena_init, config_load: print message, `sys_exit(1)`
2. **Per-request critical** — e.g. curl_failed, parse_error: print message, return to REPL
3. **Warning** — e.g. finish_reason="length": print warning, continue normally

### Error Table

| Module | Error | Level | Response |
|---|---|---|---|
| memory | Arena OOM | Fatal | "Out of memory. Restart agent." |
| config | File not found | Fatal | "Cannot open 'config'. Copy config.example to config." |
| config | Missing API key | Fatal | "OPENAI_API_KEY not set in config." |
| curl | fork() failed | Critical | "System error: fork failed." |
| curl | execve() failed | Critical | "Error: curl not found at /usr/bin/curl." |
| curl | Non-zero exit | Critical | "curl error (exit code N)." |
| json_parser | Syntax error | Critical | "JSON parse error. Raw response: <first 200 bytes>" |
| agent | API error response | Critical | "[API Error] <message from API>" |
| agent | Max tool rounds | Warning | "Tool call limit reached." |
| agent | finish_reason=length | Warning | "Response truncated by token limit." |
| history | Max messages | Warning | "Conversation too long. Use /clear." |
| io | Read error | Critical | "Read error." |
| io | Buffer full | Warning | "Input truncated to N bytes." |

### Cleanup in curl.asm

Every error path in curl_post/curl_get must close all open file descriptors.
Pattern: dedicated cleanup labels with fallthrough:

```nasm
.error_after_fork:
    ; Close 4 pipe fds
    jmp .cleanup_pipes
.error_after_close_unused:
    ; Close 2 remaining pipe fds
    jmp .cleanup_remaining
.cleanup_pipes:
    ; sys_close × 4
.cleanup_remaining:
    ; sys_close × 2
.error_return:
    mov rax, ERR_CURL_FAILED
    ret
```

---

## 11. Security and Mitigations

### 11.1 Buffer Overflow

| Vector | Mitigation |
|---|---|
| User input > INPUT_BUF_SIZE | `read_line` takes max_len, never writes past buffer |
| curl response > RESPONSE_BUF_SIZE | Read loop checks `total_read < max`; optionally use `--max-filesize` |
| Request body > REQUEST_BUF_SIZE | Builder checks bounds on every append, returns ERR on overflow |
| JSON parser over-allocates | Arena has a hard limit (ARENA_SIZE), arena_alloc returns NULL |
| Deeply nested JSON (stack overflow) | Recursion depth counter (max 64) |

### 11.2 JSON Injection

If user input contains `"`, `\`, or control characters and is inserted into JSON
without escaping → malformed JSON.

**Mitigation:** `json_escape` called ALWAYS when inserting user content into
the request body (in `history_add_user` and `history_add_tool`).

### 11.3 Command Injection (curl)

curl is invoked via `execve` with an argv array — NOT through a shell.
This eliminates shellcode injection (no interpretation of `$()`, `;`, `|`, etc.).
The wttr.in URL is URL-encoded (weather.asm), preventing injection via city name.

### 11.4 API Key Exposure

The API key is visible in the process list (`ps aux`) as a curl argument
(Authorization header). This is an acceptable limitation for a PoC
(production systems use kernel keyrings or restrict process listing).

**Optional mitigation:** curl supports `--header @<file>` — the header can be
written to a temporary file with `0600` permissions. Out of scope for PoC.

### 11.5 File Descriptor Leaks

Unclosed descriptors in the child process after a failed execve → the child process
inherits pipe fds and is not terminated.

**Mitigation:** child calls `sys_exit(127)` if execve returns control
(execve only returns on error). The `O_CLOEXEC` flag on pipe descriptors
(via `sys_pipe2` instead of `sys_pipe`) could additionally help, but requires
syscall #293 (pipe2). Worth considering.

---

## 12. Known Limitations

| # | Limitation | Impact | Potential Solution |
|---|---|---|---|
| 1 | No streaming | Response appears all at once after generation completes | SSE parser implementation (very complex) |
| 2 | Max request body ~64 KB via pipe | Long conversations may cause pipe write to block | sys_poll on both pipes (or increase pipe buffer via fcntl F_SETPIPE_SZ) |
| 3 | Static 256 KB response buffer | Extremely long responses are truncated | Dynamic allocation (mmap / arena realloc) |
| 4 | No retry | Transient network errors terminate the request | Retry loop with backoff |
| 5 | Single tool | Only get_weather | Dispatch table architecture makes adding tools straightforward |
| 6 | ASCII-centric string ops | No full UTF-8 support in string utils | Byte-by-byte processing is sufficient for JSON |
| 7 | Hardcoded curl path | `/usr/bin/curl` — fails if curl is installed elsewhere | PATH search or configurable path |
| 8 | No surrogate pair support | `\uD800\uDC00` → replacement character | Full surrogate pair → UTF-8 encoding |
| 9 | Linear key lookup in JSON | O(n) per access | Hash map — overkill for API response sizes |
| 10 | Arena never frees history | Long sessions → growing memory usage | Message limit + ring buffer |

---

## Size Estimates

| Module | Estimated Lines |
|---|---|
| constants.inc + macros.inc + structs.inc | ~200 |
| syscalls.asm | ~150 |
| strings.asm | ~350 |
| memory.asm | ~100 |
| io.asm | ~120 |
| config.asm | ~200 |
| curl.asm | ~350 |
| json_parser.asm | ~800 |
| json_builder.asm | ~300 |
| json_access.asm | ~200 |
| history.asm | ~250 |
| agent.asm | ~350 |
| weather.asm | ~120 |
| main.asm | ~200 |
| **Tests** | ~400 |
| **TOTAL** | **~3890 lines** |

Critical path:
**Phase 1 → 2 → 3 → 4 → 5 → 6 → 7 → 8 → 9 → 10**

Each phase builds on the previous. Largest technical risk: **Phase 5 (JSON parser)** —
the most complex module, requiring the most thorough testing.
# Plan Implementacji: Agent AI w NASM x86_64

## Spis treści

1. [Wizja i przepływ danych](#1-wizja-i-przepływ-danych)
2. [Decyzje architektoniczne](#2-decyzje-architektoniczne)
3. [Struktura projektu](#3-struktura-projektu)
4. [Stałe systemowe i limity](#4-stałe-systemowe-i-limity)
5. [Struktury danych](#5-struktury-danych)
6. [Specyfikacja modułów](#6-specyfikacja-modułów)
7. [Kluczowe algorytmy](#7-kluczowe-algorytmy)
8. [Fazy implementacji](#8-fazy-implementacji)
9. [Strategia testowania](#9-strategia-testowania)
10. [Obsługa błędów](#10-obsługa-błędów)
11. [Bezpieczeństwo i mitigacje](#11-bezpieczeństwo-i-mitigacje)
12. [Znane ograniczenia](#12-znane-ograniczenia)

---

## 1. Wizja i przepływ danych

### 1.1 Schemat wysokopoziomowy

```
┌─────────────────────────────────────────────────────────────────┐
│                        MAIN (REPL)                              │
│  ┌──────────┐    ┌───────────┐    ┌──────────┐                  │
│  │ Terminal  │───>│  Agent    │───>│ Terminal  │                  │
│  │ read_line │    │  Loop     │    │ print     │                  │
│  └──────────┘    └─────┬─────┘    └──────────┘                  │
│                        │                                         │
│                   ┌────▼────┐                                    │
│                   │ History │  (messages[] jako JSON fragmenty)   │
│                   │ Manager │                                    │
│                   └────┬────┘                                    │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   JSON Builder     │  (buduje request body)       │
│              └─────────┬──────────┘                              │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   curl Wrapper     │  (fork+pipe+execve)          │
│              └─────────┬──────────┘                              │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   JSON Parser      │  (recursive descent → DOM)   │
│              └─────────┬──────────┘                              │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   JSON Access      │  (nawigacja po DOM tree)     │
│              └─────────┬──────────┘                              │
│                        │                                         │
│                   ┌────▼────┐                                    │
│                   │  Tool   │  (dispatch po finish_reason)       │
│                   │ Router  │                                    │
│                   └────┬────┘                                    │
│                        │                                         │
│              ┌─────────▼──────────┐                              │
│              │   Weather Tool     │  (curl → wttr.in)            │
│              └────────────────────┘                              │
└─────────────────────────────────────────────────────────────────┘
```

### 1.2 Pętla agentowa (szczegółowo)

```
REPL:
  read_line() → user_input
  if user_input == "/quit" → exit
  if user_input == "/clear" → reset history, continue REPL

  history_add_user_message(user_input)
  tool_rounds = 0

  AGENT_LOOP:
    if tool_rounds >= MAX_TOOL_ROUNDS (5) → print error, continue REPL

    json_builder_build_request(history, tools_definition) → request_json
    curl_post(OPENAI_ENDPOINT, api_key, request_json) → response_buf

    arena_mark() → saved_pos          ; zapamiętaj pozycję areny
    json_parse(response_buf) → dom_root

    ; Sprawdź czy to błąd API
    error_node = json_object_get(dom_root, "error")
    if error_node != NULL:
      msg = json_object_get(error_node, "message")
      print("[API Error] ", msg)
      arena_reset(saved_pos)
      continue REPL

    ; Wyciągnij odpowiedź
    choices = json_object_get(dom_root, "choices")
    choice0 = json_array_get(choices, 0)
    message = json_object_get(choice0, "message")
    finish  = json_object_get(choice0, "finish_reason")

    if finish == "tool_calls":
      ; Zachowaj surowy JSON obiektu message do historii
      raw_msg_json = source_slice(message.src_start, message.src_end)
      history_add_raw_assistant(raw_msg_json)

      tool_calls = json_object_get(message, "tool_calls")
      for i in 0..json_array_length(tool_calls)-1:
        tc = json_array_get(tool_calls, i)
        tc_id = json_object_get(tc, "id")         → string
        func  = json_object_get(tc, "function")
        name  = json_object_get(func, "name")     → string
        args  = json_object_get(func, "arguments") → string (zawiera zagnieżdżony JSON)

        result = tool_dispatch(name, args)
        history_add_tool_message(tc_id, result)

      arena_reset(saved_pos)
      tool_rounds++
      goto AGENT_LOOP     ; re-query LLM z wynikami narzędzi

    elif finish == "stop":
      content = json_object_get(message, "content")
      content_str = json_string_value(content)

      ; Zachowaj surowy JSON obiektu message do historii
      raw_msg_json = source_slice(message.src_start, message.src_end)
      history_add_raw_assistant(raw_msg_json)

      print("Agent: ", content_str)
      arena_reset(saved_pos)
      continue REPL

    else:  ; "length", "content_filter" etc.
      print("[Warning] finish_reason=", finish)
      ; Próbuj wyciągnąć partial content jeśli jest
      arena_reset(saved_pos)
      continue REPL
```

### 1.3 Dispatch narzędzia get_weather

```
tool_dispatch(name, args_json_string):
  if name == "get_weather":
    ; args_json_string = "{\"city\": \"Warsaw\"}"
    ; Musimy rozparsować ten zagnieżdżony JSON
    arena_mark() → inner_mark
    unescaped = json_unescape_string(args_json_string)
    args_dom = json_parse(unescaped)
    city = json_object_get(args_dom, "city") → string

    ; Wywołaj wttr.in
    url = string_concat("wttr.in/", city, "?format=3")
    result = curl_get(url)

    arena_reset(inner_mark)   ; zwolnij tymczasowy DOM
    return result              ; np. "Warsaw: ⛅ +15°C"

  else:
    return "Error: unknown tool"
```

---

## 2. Decyzje architektoniczne

### 2.1 Konwencja wywołań

Stosujemy **System V AMD64 ABI** (standard Linux) dla spójności i wartości edukacyjnej:

| Zastosowanie | Rejestry |
|---|---|
| Argumenty funkcji | rdi, rsi, rdx, rcx, r8, r9 (w tej kolejności) |
| Wartość zwracana | rax (główna), rdx (rozszerzona) |
| Callee-saved | rbx, rbp, r12, r13, r14, r15 |
| Caller-saved | rax, rcx, rdx, rsi, rdi, r8, r9, r10, r11 |
| Stack pointer | rsp (musi być wyrównany do 16 bajtów przed `call`) |

**Uwaga o wyrównaniu stosu**: Przed każdą instrukcją `call`, `rsp` musi być podzielne przez 16.
W entry-point (`_start`) stos jest wyrównany do 16 bajtów przez kernel.
Instrukcja `call` pushuje 8 bajtów (adres powrotu), więc na wejściu do funkcji
`rsp % 16 == 8`. Prolog `push rbp` przywraca wyrównanie.

### 2.2 Multi-file z extern/global

Każdy moduł `.asm` kompilowany oddzielnie do `.o`, linkowane razem przez `ld`.

- Pliki `.inc` — **tylko** stałe (`equ`), struktury (`struc`), makra (`%macro`), deklaracje `extern`
- Pliki `.asm` — kod i dane. Eksportują symbole przez `global`, importują przez `extern`

### 2.3 Pamięć: model hybrydowy

```
┌──────────────────────────────────────────────┐  Wysoki adres
│              Stos (rośnie w dół)             │
│                  ↓ ↓ ↓                       │
├──────────────────────────────────────────────┤
│              (wolna przestrzeń)               │
├──────────────────────────────────────────────┤
│         Arena (brk, rośnie w górę)           │
│   - JSON DOM nodes (tymczasowe, resetowalne) │
│   - Historia konwersacji (trwałe stringi)    │
│   - Tymczasowe bufory                        │
│                  ↑ ↑ ↑                       │
├──────────────────────────────────────────────┤
│              .bss (statyczne bufory)         │
│   - input_buf     (4 KB)                     │
│   - response_buf  (256 KB)                   │
│   - request_buf   (512 KB)                   │
│   - config bufor  (4 KB)                     │
├──────────────────────────────────────────────┤
│              .data (zainicjalizowane)         │
│   - Static strings (prompty, URL-e, stałe)   │
│   - Tool definition JSON                     │
│   - System prompt                            │
├──────────────────────────────────────────────┤
│              .text (kod)                      │
└──────────────────────────────────────────────┘  Niski adres
```

**Arena allocator (brk-based)**:
- `arena_init` — pobiera aktualny brk, rezerwuje ARENA_SIZE (2 MB) jednym `sys_brk`
- `arena_alloc(size)` — bump pointer z wyrównaniem do 8 bajtów, zero syscalli
- `arena_mark()` — zwraca aktualną pozycję (do późniejszego resetu)
- `arena_reset(mark)` — cofa pointer do zapamiętanej pozycji (zwalnia tymczasowe)

Trwałe dane (stringi historii) alokowane NA POCZĄTKU areny i nigdy nie resetowane.
Tymczasowe dane (DOM tree) alokowane POWYŻEJ i resetowane po przetworzeniu odpowiedzi.

### 2.4 curl: stdin pipe dla request body

Aby uniknąć ekspozji pełnego JSON-a w liście procesów (`ps aux`) i obejść
limity rozmiaru argumentów, request body przekazujemy przez stdin:

```
curl -s -X POST <URL> \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <key>" \
  -d @-
```

Flaga `-d @-` powoduje, że curl czyta dane POST z stdin.

Potrzebujemy DWÓCH pipe'ów:
1. **stdin_pipe** — parent → child (request body)
2. **stdout_pipe** — child → parent (response)

```
Parent:                          Child (curl):
  write(stdin_pipe[1], body)  →    stdin  = stdin_pipe[0]
  close(stdin_pipe[1])             stdout = stdout_pipe[1]
  read(stdout_pipe[0]) ← response  execve("/usr/bin/curl", ...)
  waitpid(child)
```

**Uwaga o deadlocku**: przy dużych payloadach (>64KB pipe buffer), write() do stdin_pipe
może zablokować się, jeśli curl nie czyta (bo sam jest zablokowany na write do stdout_pipe).
Mitigacja dla PoC: limit historii konwersacji taki, że request body < 64KB.
Rozwiązanie docelowe: `sys_poll` na obu deskryptorach (poza zakresem PoC).

### 2.5 Przechowywanie historii konwersacji

Kluczowa decyzja: każda wiadomość przechowywana jako **gotowy fragment JSON**.

Uzasadnienie: budowanie request body sprowadza się do konkatenacji fragmentów,
bez potrzeby serializacji złożonych struktur.

| Typ wiadomości | Format przechowywany |
|---|---|
| System | `{"role":"system","content":"<escaped>"}` — statyczny, w .data |
| User | `{"role":"user","content":"<escaped input>"}` — budowany dynamicznie |
| Assistant (text) | surowy JSON obiektu `message` z odpowiedzi API |
| Assistant (tool_calls) | surowy JSON obiektu `message` z odpowiedzi API |
| Tool result | `{"role":"tool","tool_call_id":"<id>","content":"<escaped result>"}` |

**Dlaczego surowy JSON dla assistant?**
OpenAI wymaga, by wiadomość assistant z tool_calls była odesłana dokładnie tak,
jak została odebrana (z polami `tool_calls`, `content: null`, itd.).
Kopiowanie surowego JSON eliminuje ryzyko utraty pól przy re-serializacji.

Parser JSON przechowuje w każdym nodzie wskaźniki `src_start`/`src_end`
do oryginalnego bufora, co umożliwia ekstrakcję podstringów bez re-serializacji.

---

## 3. Struktura projektu

```
asm_ai/
├── Makefile                  # Kompilacja, linkowanie, clean, test
├── .gitignore                # *.o, agent, build/
├── README.md                 # Instrukcja kompilacji i użycia
├── LICENSE                   # Apache 2.0
├── config.example            # Przykładowy plik konfiguracyjny
│
├── src/
│   ├── main.asm              # Entry point (_start), REPL, inicjalizacja
│   ├── constants.inc         # Stałe: numery syscalli, rozmiary buforów, limity
│   ├── macros.inc            # Makra NASM: SYSCALL, PROLOGUE/EPILOGUE, etc.
│   ├── structs.inc           # Definicje struktur: json_node, msg_entry, etc.
│   │
│   ├── syscalls.asm          # Cienkie wrappery syscalli Linux x86_64
│   ├── strings.asm           # Operacje na stringach (strlen, strcmp, memcpy, etc.)
│   ├── memory.asm            # Arena allocator (brk-based)
│   ├── io.asm                # I/O terminala (read_line, print_str, print_num)
│   ├── config.asm            # Parser pliku konfiguracyjnego (KEY=VALUE)
│   ├── curl.asm              # Wrapper fork+pipe+execve dla curl
│   ├── json_parser.asm       # Pełny recursive-descent JSON parser → DOM tree
│   ├── json_builder.asm      # Builder JSON (template + dynamiczne wstawianie)
│   ├── json_access.asm       # Nawigacja po DOM tree (get by key/index, get string)
│   ├── history.asm           # Zarządzanie historią konwersacji
│   ├── agent.asm             # Pętla agentowa, dispatch narzędzi
│   └── weather.asm           # Implementacja narzędzia get_weather (wttr.in)
│
└── tests/
    ├── test_strings.asm      # Testy jednostkowe: operacje na stringach
    ├── test_json_parser.asm  # Testy: parser JSON (hardcoded JSON → weryfikacja DOM)
    ├── test_json_builder.asm # Testy: builder JSON
    └── run_tests.sh          # Skrypt uruchamiający testy i raportujący wyniki
```

### Makefile

```makefile
NASM      = nasm
NASM_FLAGS = -f elf64 -g -F dwarf -I src/
LD        = ld
LD_FLAGS  = -o

SRC_DIR   = src
BUILD_DIR = build
TARGET    = $(BUILD_DIR)/agent

SOURCES   = $(wildcard $(SRC_DIR)/*.asm)
OBJECTS   = $(patsubst $(SRC_DIR)/%.asm, $(BUILD_DIR)/%.o, $(SOURCES))

.PHONY: all clean test

all: $(TARGET)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/%.o: $(SRC_DIR)/%.asm $(SRC_DIR)/*.inc | $(BUILD_DIR)
	$(NASM) $(NASM_FLAGS) $< -o $@

$(TARGET): $(OBJECTS)
	$(LD) $(LD_FLAGS) $@ $^

clean:
	git clean -fdX

test: all
	@bash tests/run_tests.sh
```

**Uwaga**: `-I src/` pozwala na `%include "constants.inc"` bez ścieżki.
Flag `-g -F dwarf` generuje symbole debugowania (GDB).

### .gitignore

```
build/
*.o
config
```

### config.example

```
# Klucz API OpenAI (wymagany)
OPENAI_API_KEY=sk-your-key-here

# Model (opcjonalny, domyślnie gpt-4o)
OPENAI_MODEL=gpt-4o

# Endpoint (opcjonalny, domyślnie OpenAI)
OPENAI_ENDPOINT=https://api.openai.com/v1/chat/completions
```

---

## 4. Stałe systemowe i limity

### constants.inc

```nasm
; === Numery syscalli Linux x86_64 ===
SYS_READ        equ 0
SYS_WRITE       equ 1
SYS_OPEN        equ 2
SYS_CLOSE       equ 3
SYS_BRK         equ 12
SYS_PIPE        equ 22
SYS_DUP2        equ 33
SYS_FORK        equ 57
SYS_EXECVE      equ 59
SYS_EXIT        equ 60
SYS_WAIT4       equ 61

; === Deskryptory plików ===
STDIN           equ 0
STDOUT          equ 1
STDERR          equ 2

; === Flagi open() ===
O_RDONLY        equ 0

; === Rozmiary buforów ===
INPUT_BUF_SIZE      equ 4096            ; 4 KB — input użytkownika
RESPONSE_BUF_SIZE   equ 262144          ; 256 KB — odpowiedź z curl
REQUEST_BUF_SIZE    equ 524288          ; 512 KB — JSON request body
CONFIG_BUF_SIZE     equ 4096            ; 4 KB — plik konfiguracyjny

; === Arena allocator ===
ARENA_SIZE          equ 2097152         ; 2 MB

; === Limity agenta ===
MAX_MESSAGES        equ 100            ; max wiadomości w historii
MAX_TOOL_ROUNDS     equ 5              ; max rund tool-callingu na jedno zapytanie
MAX_CONFIG_ENTRIES  equ 16             ; max wpisów w pliku konfiguracyjnym
MAX_CONFIG_KEY_LEN  equ 64
MAX_CONFIG_VAL_LEN  equ 512

; === Typy JSON ===
JSON_NULL       equ 0
JSON_BOOL       equ 1
JSON_NUMBER     equ 2
JSON_STRING     equ 3
JSON_ARRAY      equ 4
JSON_OBJECT     equ 5

; === Typy wiadomości historii ===
MSG_SYSTEM      equ 0
MSG_USER        equ 1
MSG_ASSISTANT   equ 2
MSG_TOOL        equ 3

; === Kody błędów ===
ERR_OK              equ 0
ERR_ARENA_OOM       equ 1
ERR_JSON_SYNTAX     equ 2
ERR_CONFIG_MISSING  equ 3
ERR_CURL_FAILED     equ 4
ERR_API_ERROR       equ 5
ERR_BUFFER_OVERFLOW equ 6
ERR_FORK_FAILED     equ 7
```

---

## 5. Struktury danych

### structs.inc

```nasm
; === JSON DOM Node ===
; Rozmiar: 40 bajtów, wyrównanie 8-bajtowe
;
; type: JSON_NULL | JSON_BOOL | JSON_NUMBER | JSON_STRING | JSON_ARRAY | JSON_OBJECT
;
; Interpretacja data1/data2 zależy od type:
;   JSON_STRING:  data1 = ptr do unescaped string, data2 = długość
;   JSON_NUMBER:  data1 = ptr do surowego tekstu,  data2 = długość
;   JSON_BOOL:    data1 = 0 (false) lub 1 (true),  data2 = nieużywane
;   JSON_NULL:    data1 = 0, data2 = 0
;   JSON_ARRAY:   data1 = ptr do tablicy json_node* (elementy), data2 = count
;   JSON_OBJECT:  data1 = ptr do tablicy json_kv (pary k-v),    data2 = count
;
; src_start/src_end: wskaźniki do oryginalnego bufora JSON (pozwalają wyciągnąć
;                    surowy tekst dowolnego węzła bez re-serializacji)

struc json_node
    .type:      resb 1        ; +0   typ JSON
    .padding:   resb 7        ; +1   wyrównanie
    .data1:     resq 1        ; +8   dane podstawowe (wskaźnik lub wartość)
    .data2:     resq 1        ; +16  dane dodatkowe (długość lub licznik)
    .src_start: resq 1        ; +24  ptr do początku w source JSON
    .src_end:   resq 1        ; +32  ptr do końca w source JSON (exclusive)
endstruc
; sizeof(json_node) = 40

; === JSON Key-Value Pair (dla obiektów) ===
struc json_kv
    .key_ptr:   resq 1        ; +0   ptr do unescaped klucza
    .key_len:   resq 1        ; +8   długość klucza
    .val_ptr:   resq 1        ; +16  ptr do json_node wartości
endstruc
; sizeof(json_kv) = 24

; === Wpis historii konwersacji ===
; Każdy wpis to gotowy fragment JSON (jako string) — do prostej konkatenacji
struc msg_entry
    .json_ptr:  resq 1        ; +0   ptr do stringa JSON
    .json_len:  resq 1        ; +8   długość stringa JSON
endstruc
; sizeof(msg_entry) = 16

; === Wpis konfiguracji ===
struc config_entry
    .key_ptr:   resq 1
    .key_len:   resq 1
    .val_ptr:   resq 1
    .val_len:   resq 1
endstruc
; sizeof(config_entry) = 32

; === Stan areny ===
struc arena_state
    .base:      resq 1        ; początek areny (oryginalny brk)
    .current:   resq 1        ; aktualny wskaźnik (bump pointer)
    .limit:     resq 1        ; górna granica (base + ARENA_SIZE)
endstruc
```

---

## 6. Specyfikacja modułów

### 6.1 macros.inc — Makra NASM

```nasm
; --- Makro syscall (1-6 argumentów) ---
; Użycie: SYSCALL SYS_WRITE, STDOUT, msg, msg_len
%macro SYSCALL 1-7
    mov rax, %1
    %if %0 >= 2
        mov rdi, %2
    %endif
    %if %0 >= 3
        mov rsi, %3
    %endif
    %if %0 >= 4
        mov rdx, %4
    %endif
    %if %0 >= 5
        mov r10, %5
    %endif
    %if %0 >= 6
        mov r8, %6
    %endif
    %if %0 >= 7
        mov r9, %7
    %endif
    syscall
%endmacro

; --- Prolog/Epilog funkcji ---
%macro PROLOGUE 0
    push rbp
    mov rbp, rsp
%endmacro

%macro EPILOGUE 0
    mov rsp, rbp
    pop rbp
    ret
%endmacro

; --- Definicja stringa z automatyczną długością ---
%macro DEFSTR 2
    %1:     db %2
    %1_len: equ $ - %1
%endmacro
```

### 6.2 syscalls.asm — Wrappery syscalli

Cienkie wrappery — każdy ustawia rejestry i wykonuje `syscall`, zwraca wynik w `rax`.
Sprawdzanie błędów (`rax < 0`) w callerze, NIE w wrapperze (odpowiedzialność wyżej).

**Eksportowane symbole (global):**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `sys_read` | (fd, buf, count) → bytes_read | Wrapper SYS_READ |
| `sys_write` | (fd, buf, count) → bytes_written | Wrapper SYS_WRITE |
| `sys_open` | (path, flags, mode) → fd | Wrapper SYS_OPEN |
| `sys_close` | (fd) → 0 | Wrapper SYS_CLOSE |
| `sys_brk` | (addr) → new_brk | Wrapper SYS_BRK |
| `sys_pipe` | (pipefd_ptr) → 0 | Wrapper SYS_PIPE |
| `sys_dup2` | (oldfd, newfd) → newfd | Wrapper SYS_DUP2 |
| `sys_fork` | () → pid (0 w child, >0 w parent) | Wrapper SYS_FORK |
| `sys_execve` | (path, argv, envp) → nie wraca | Wrapper SYS_EXECVE |
| `sys_exit` | (code) → nie wraca | Wrapper SYS_EXIT |
| `sys_wait4` | (pid, status_ptr, options, rusage) → pid | Wrapper SYS_WAIT4 |

**Implementacja przykładowa:**
```nasm
; sys_write(rdi=fd, rsi=buf, rdx=count)
global sys_write
sys_write:
    mov rax, SYS_WRITE
    syscall              ; rdi, rsi, rdx już ustawione przez ABI
    ret
```

### 6.3 strings.asm — Operacje na stringach

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `str_len` | (ptr) → length | Długość łańcucha null-terminated |
| `str_len_n` | (ptr, max_len) → length | Długość z limitem (bezpieczna) |
| `str_cmp` | (s1, s2) → 0/neg/pos | Porównanie null-terminated |
| `str_ncmp` | (s1, s2, n) → 0/neg/pos | Porównanie do n bajtów |
| `str_cmp_len` | (s1, s1_len, s2, s2_len) → 0/1 | Porównanie z jawnymi długościami |
| `mem_copy` | (dst, src, n) → dst | Kopiowanie n bajtów |
| `mem_set` | (dst, byte, n) → dst | Wypełnienie n bajtami |
| `str_find` | (haystack, h_len, needle, n_len) → offset lub -1 | Wyszukanie podciągu |
| `str_copy` | (dst, src, max_len) → bytes_copied | Kopiowanie z limitem |
| `int_to_str` | (value, buf) → length | Konwersja int → ASCII decimal |
| `str_to_int` | (ptr, len) → value | Konwersja ASCII decimal → int |
| `json_escape` | (dst, dst_max, src, src_len) → escaped_len | Escapowanie dla JSON: " → \\", \ → \\\\, etc. |
| `json_unescape` | (dst, dst_max, src, src_len) → unescaped_len | Odwrotny proces |

**Uwagi implementacyjne:**
- `str_find` — prosty algorytm brute-force (O(n*m)) wystarczy dla naszych rozmiarów
- `json_escape` — musi obsłużyć: `"`, `\`, kontrolne (0x00-0x1F → `\uXXXX`), `/` (opcjonalnie)
- `json_unescape` — musi obsłużyć: `\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t`, `\uXXXX`
  - Dla `\uXXXX`: konwersja do UTF-8 (1-3 bajtów dla BMP). Surogatki (4 bajty) można pominąć w PoC.
- Optymalizacja: dla buforów >64 bajtów można użyć `rep movsb` (RFE na nowoczesnych CPU = fast string operations, bardzo wydajne)

### 6.4 memory.asm — Arena allocator

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `arena_init` | () → 0 lub ERR | Inicjalizacja areny (rezerwacja via brk) |
| `arena_alloc` | (size) → ptr lub 0 | Alokacja z wyrównaniem 8B |
| `arena_mark` | () → mark_value | Zapamiętanie aktualnej pozycji |
| `arena_reset` | (mark_value) → void | Reset do zapamiętanej pozycji |
| `arena_alloc_string` | (src, len) → ptr | Alokacja + kopiowanie stringa |

```nasm
; arena_alloc(rdi = size) → rax = pointer lub 0 (OOM)
arena_alloc:
    ; Wyrównanie do 8 bajtów: size = (size + 7) & ~7
    add rdi, 7
    and rdi, ~7

    mov rax, [arena_current]
    lea rcx, [rax + rdi]
    cmp rcx, [arena_limit]
    ja .oom

    mov [arena_current], rcx
    ret   ; rax = wskaźnik do zaalokowanej pamięci

.oom:
    xor eax, eax   ; return NULL
    ret
```

### 6.5 io.asm — I/O terminala

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `print_str` | (ptr, len) → void | Wypisanie na stdout |
| `print_cstr` | (ptr) → void | Wypisanie null-terminated na stdout |
| `print_line` | (ptr, len) → void | Jak print_str + newline |
| `print_err` | (ptr, len) → void | Wypisanie na stderr |
| `read_line` | (buf, max_len) → bytes_read | Czytanie linii ze stdin (do \\n lub EOF) |

**Uwagi:**
- `read_line` — czyta bajt po bajcie (`sys_read` z count=1) aż do `\n` lub max_len.
  Alternatywa: czytaj blok i szukaj `\n` — szybsze dla dużych inputów,
  ale komplikuje buforowanie. Dla interaktywnego terminala, bajt-po-bajcie jest OK
  (terminal i tak buforuje po liniach w trybie cooked).
- Uwaga: `read_line` musi usunąć trailing `\n` z bufora (nie dołączać do wyniku).

### 6.6 config.asm — Parser pliku konfiguracyjnego

Format pliku:
```
# Komentarz
KEY=VALUE
KLUCZ2=wartość z spacjami
```

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `config_load` | (path) → 0 lub ERR | Wczytanie i sparsowanie pliku |
| `config_get` | (key, key_len) → (val_ptr, val_len) lub (0, 0) | Pobranie wartości |

**Wewnętrzne dane (.bss):**
```nasm
config_buf:     resb CONFIG_BUF_SIZE
config_entries: resb MAX_CONFIG_ENTRIES * config_entry_size
config_count:   resq 1
```

**Algorytm `config_load`:**
1. `sys_open(path, O_RDONLY)` → fd
2. `sys_read(fd, config_buf, CONFIG_BUF_SIZE)` → bytes
3. `sys_close(fd)`
4. Iteruj po liniach (szukaj `\n`):
   - Pomiń linie zaczynające się od `#` lub puste
   - Znajdź `=` — lewa strona to klucz, prawa to wartość
   - Zapisz wskaźniki do `config_entries[]`
   - Inkrementuj `config_count`

**Uwaga:** Wskaźniki w config_entries wskazują bezpośrednio do `config_buf`
(zero-copy). Bufor jest modyfikowany: `\n` i `=` zamieniane na null bytes
dla wygodnego porównywania stringów.

### 6.7 curl.asm — Wrapper procesów curl

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `curl_post` | (url, url_len, auth_hdr, auth_len, body, body_len, out_buf, out_max) → bytes_read lub ERR | HTTP POST z body |
| `curl_get` | (url, url_len, out_buf, out_max) → bytes_read lub ERR | HTTP GET |

**Algorytm `curl_post`:**
```
1. sys_pipe(stdin_pipe)    → [read_fd, write_fd]   dla body → curl
2. sys_pipe(stdout_pipe)   → [read_fd, write_fd]   dla curl → agent
3. sys_fork()

CHILD (rax == 0):
    sys_dup2(stdin_pipe[0], STDIN)       ; stdin z pipe
    sys_dup2(stdout_pipe[1], STDOUT)     ; stdout do pipe
    sys_close(stdin_pipe[0])
    sys_close(stdin_pipe[1])
    sys_close(stdout_pipe[0])
    sys_close(stdout_pipe[1])

    ; Przygotuj argv na stosie:
    ;   [0] = "/usr/bin/curl"
    ;   [1] = "-s"              (silent — bez progress bar)
    ;   [2] = "-X"
    ;   [3] = "POST"
    ;   [4] = url
    ;   [5] = "-H"
    ;   [6] = "Content-Type: application/json"
    ;   [7] = "-H"
    ;   [8] = auth_header       (np. "Authorization: Bearer sk-...")
    ;   [9] = "-d"
    ;  [10] = "@-"              (czytaj body z stdin)
    ;  [11] = "--max-time"
    ;  [12] = "30"              (timeout 30s)
    ;  [13] = NULL
    sys_execve("/usr/bin/curl", argv, 0)
    sys_exit(127)               ; execve failed

PARENT (rax > 0):
    child_pid = rax
    sys_close(stdin_pipe[0])    ; nie czytamy z stdin pipe
    sys_close(stdout_pipe[1])   ; nie piszemy do stdout pipe

    ; Wyślij body do curl
    sys_write(stdin_pipe[1], body, body_len)
    sys_close(stdin_pipe[1])    ; sygnalizujemy EOF

    ; Czytaj odpowiedź z curl (pętla, bo pipe buffer jest ograniczony)
    total_read = 0
    loop:
        n = sys_read(stdout_pipe[0], out_buf + total_read, out_max - total_read)
        if n <= 0: break
        total_read += n
        if total_read >= out_max: break   ; buffer full — ochrona przed overflow
    sys_close(stdout_pipe[0])

    ; Czekaj na zakończenie child
    sys_wait4(child_pid, &status, 0, 0)
    ; Sprawdź exit code z status (WEXITSTATUS = (status >> 8) & 0xFF)

    return total_read
```

**curl_get** — analogiczny, ale bez stdin pipe i bez flagi `-d @-`.
URL dla wttr.in nie wymaga nagłówka Authorization.

**Budowanie argv na stosie:**
```nasm
; argv musi być tablicą wskaźników zakończoną NULL
; Budujemy na stosie od końca:
    push 0                      ; argv[N] = NULL (terminator)
    lea rax, [str_max_time_val] ; "30"
    push rax                    ; argv[12]
    lea rax, [str_max_time]     ; "--max-time"
    push rax                    ; argv[11]
    ; ... itd ...
    mov rsi, rsp                ; rsi = argv (wskaźnik do tablicy na stosie)
```

### 6.8 json_parser.asm — Rekurencyjny parser JSON

To jest najobszerniejszy moduł (~600-800 linii).

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `json_parse` | (input_ptr, input_len) → json_node* lub NULL | Parsuj pełny dokument JSON |

**Stan parsera** — przekazywany przez rejestry callee-saved:
```
r12 = bieżąca pozycja w buforze (kursor)
r13 = koniec bufora (wskaźnik past-the-end)
r14 = (zarezerwowany na użytek wewnętrzny)
```

**Drzewo wywołań:**
```
json_parse
  └→ json_parse_value
       ├→ json_parse_object     (jeśli '{')
       │   └→ json_parse_string  (klucz)
       │   └→ json_parse_value   (wartość — rekurencja)
       ├→ json_parse_array      (jeśli '[')
       │   └→ json_parse_value   (element — rekurencja)
       ├→ json_parse_string     (jeśli '"')
       ├→ json_parse_number     (jeśli '-' lub cyfra)
       ├→ json_parse_bool       (jeśli 't' lub 'f')
       └→ json_parse_null       (jeśli 'n')
```

**Wewnętrzne helper-y:**
- `skip_whitespace` — przesuwa r12 za spacje/taby/newliny
- `expect_char(char)` — sprawdza bieżący char, przesuwa r12, błąd jeśli mismatch
- `peek_char()` — zwraca bieżący char BEZ przesuwania r12
- `alloc_node()` — `arena_alloc(sizeof json_node)`, inicjuje zero

**Szczegóły implementacyjne:**

**json_parse_string:**
```
1. expect_char('"')
2. zapisz r12 jako start
3. Skanuj do zamykającego '"':
   - Jeśli bieżący char == '\': przeskocz 2 znaki (escape sequence)
   - Jeśli bieżący char == '"': koniec
   - Jeśli r12 >= r13: błąd (unterminated string)
4. raw_start, raw_len = (start, current - start)  ; bez cudzysłowów
5. Zaalokuj bufor = arena_alloc(raw_len)
6. json_unescape(bufor, raw_len, raw_start, raw_len) → actual_len
7. Zaalokuj json_node:
   - type = JSON_STRING
   - data1 = bufor (unescaped)
   - data2 = actual_len
   - src_start = start - 1  (włączając opening quote)
   - src_end = r12 + 1      (za closing quote jeśli jeszcze nie przesunięty)
8. Przesuń r12 za '"'
9. Zwróć node
```

**json_parse_object:**
```
1. Zapisz src_start = r12 - 1  (pozycja '{')
2. expect_char('{')
3. skip_whitespace
4. if peek_char == '}': pusty obiekt → przeskocz, zwróć node z count=0
5. Tymczasowa tablica kv-pairs (na stosie LUB w arenie z nadmiarowym rozmiarem):
   - Alokuj tablicę json_kv[32] (max 32 par per object; rozszerzalna w razie potrzeby)
   count = 0
6. Pętla:
   a. skip_whitespace
   b. json_parse_string → key_node
   c. skip_whitespace, expect_char(':')
   d. skip_whitespace
   e. json_parse_value → val_node    (REKURENCJA)
   f. kv_array[count] = { key_node.data1, key_node.data2, val_node_ptr }
   g. count++
   h. skip_whitespace
   i. peek_char:
      - ',': consume, kontynuuj pętlę
      - '}': consume, break
      - inne: błąd składniowy
7. Zaalokuj finalną tablicę kv w arenie: arena_alloc(count * sizeof json_kv)
   Skopiuj z tymczasowej
8. Zaalokuj json_node:
   - type = JSON_OBJECT
   - data1 = kv_array_ptr
   - data2 = count
   - src_start = zapisany
   - src_end = r12  (za '}')
9. Zwróć node
```

**json_parse_array** — analogicznie, zamiast kv-pairs mamy tablicę json_node*.

**json_parse_number:**
```
1. Zapisz start = r12
2. Jeśli '-': przesuń r12
3. Skanuj cyfry (0-9)
4. Jeśli '.': skanuj dalej cyfry (frakcja)
5. Jeśli 'e' lub 'E': skanuj opcjonalny sign, potem cyfry (eksponenta)
6. raw = (start, r12 - start)
7. Zaalokuj json_node:
   - type = JSON_NUMBER
   - data1 = ptr do raw tekstu (wskazuje bezpośrednio do input bufora)
   - data2 = długość
   - src_start = start
   - src_end = r12
8. Zwróć node
```

**Uwaga o głębokości rekurencji:**
Deeply nested JSON ({{{...}}}) zużywa stos (każde wywołanie ~32-64 bajtów ramki).
Przy domyślnych 8MB stosu, limit to ~100K poziomów — w praktyce nieosiągalne
dla normalnych odpowiedzi API. Mimo to, warto dodać licznik głębokości
(max 64) jako zabezpieczenie przed malformed input.

### 6.9 json_builder.asm — Builder JSON

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `jb_init` | (buf, max_len) → void | Inicjalizacja buildera |
| `jb_append_raw` | (str, len) → 0/ERR | Dopisanie surowego tekstu |
| `jb_append_str` | (str, len) → 0/ERR | Dopisanie JSON stringa z escapowaniem i cudzysłowami |
| `jb_append_int` | (value) → 0/ERR | Dopisanie liczby |
| `jb_obj_open` | () → 0/ERR | Dopisanie `{` |
| `jb_obj_close` | () → 0/ERR | Dopisanie `}` |
| `jb_arr_open` | () → 0/ERR | Dopisanie `[` |
| `jb_arr_close` | () → 0/ERR | Dopisanie `]` |
| `jb_key` | (key, len) → 0/ERR | Dopisanie `"key":` |
| `jb_comma` | () → 0/ERR | Dopisanie `,` |
| `jb_null` | () → 0/ERR | Dopisanie `null` |
| `jb_get_result` | () → (ptr, len) | Pobranie zbudowanego JSON |

**Stan buildera** — w zmiennych statycznych (.bss):
```nasm
jb_buf:     resq 1     ; wskaźnik do bufora
jb_pos:     resq 1     ; bieżąca pozycja (offset)
jb_max:     resq 1     ; max rozmiar bufora
```

Każda funkcja `jb_*` sprawdza `jb_pos + append_len < jb_max` przed zapisem
(**bounds checking** — ochrona przed buffer overflow).

**Budowanie request body — algorytm:**
```nasm
build_openai_request:
    ; jb_init(request_buf, REQUEST_BUF_SIZE)
    ; jb_obj_open()                             →  {
    ; jb_key("model", 5)                        →  "model":
    ; jb_append_str(model_name, model_len)      →  "gpt-4o"
    ; jb_comma()                                →  ,
    ; jb_key("messages", 8)                     →  "messages":
    ; jb_arr_open()                             →  [
    ;
    ; ; System message (statyczny)
    ; jb_append_raw(system_msg_json, ...)       →  {"role":"system","content":"..."}
    ;
    ; ; Iteracja po historii
    ; for i = 0 to msg_count-1:
    ;   jb_comma()
    ;   jb_append_raw(messages[i].json, messages[i].json_len)
    ;
    ; jb_arr_close()                            →  ]
    ; jb_comma()
    ; jb_key("tools", 5)                        →  "tools":
    ; jb_arr_open()
    ; jb_append_raw(tool_definition, tool_def_len) → {...tool def...}
    ; jb_arr_close()
    ; jb_obj_close()                            →  }
```

### 6.10 json_access.asm — Nawigacja po DOM

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `json_obj_get` | (node*, key, key_len) → json_node* lub NULL | Pobierz wartość po kluczu |
| `json_arr_get` | (node*, index) → json_node* lub NULL | Pobierz element po indeksie |
| `json_arr_len` | (node*) → count | Rozmiar tablicy |
| `json_get_str` | (node*) → (ptr, len) | Wyciągnij string (data1, data2) |
| `json_get_int` | (node*) → int64 | Parsuj number node na int (dla prostych przypadków) |
| `json_get_bool` | (node*) → 0/1 | Wyciągnij wartość boolean |
| `json_is_null` | (node*) → 0/1 | Sprawdź czy null |
| `json_source` | (node*) → (src_start, src_end) | Wskaźniki do surowego JSON |

**json_obj_get** — iteracja liniowa po tablicy json_kv:
```nasm
; rdi = json_node* (musi być JSON_OBJECT)
; rsi = key_ptr
; rdx = key_len
; Zwraca: rax = json_node* wartości lub NULL
json_obj_get:
    cmp byte [rdi + json_node.type], JSON_OBJECT
    jne .ret_null
    mov rcx, [rdi + json_node.data2]      ; count
    mov r8,  [rdi + json_node.data1]      ; kv_array_ptr
    test rcx, rcx
    jz .ret_null
.loop:
    ; Porównaj klucz
    cmp [r8 + json_kv.key_len], rdx
    jne .next
    push rdi rsi rdx rcx r8
    mov rdi, [r8 + json_kv.key_ptr]
    ; rsi = key_ptr (already set)
    ; rdx = key_len (already set)
    call str_cmp_len                       ; porównaj z jawną długością
    pop r8 rcx rdx rsi rdi
    test eax, eax
    jnz .next
    ; Found!
    mov rax, [r8 + json_kv.val_ptr]
    ret
.next:
    add r8, json_kv_size
    dec rcx
    jnz .loop
.ret_null:
    xor eax, eax
    ret
```

### 6.11 history.asm — Zarządzanie historią konwersacji

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `history_init` | () → void | Inicjalizacja (zerowanie msg_count) |
| `history_add_user` | (input, len) → 0/ERR | Dodaj wiadomość użytkownika |
| `history_add_raw_assistant` | (raw_json, len) → 0/ERR | Dodaj surowy JSON assistant message |
| `history_add_tool` | (tc_id, tc_id_len, result, result_len) → 0/ERR | Dodaj wynik narzędzia |
| `history_clear` | () → void | Wyczyść historię |
| `history_get_count` | () → count | Liczba wiadomości |
| `history_get_entry` | (index) → msg_entry* | Pobranie wpisu po indeksie |

**Dane (.bss):**
```nasm
msg_entries: resb MAX_MESSAGES * msg_entry_size
msg_count:   resq 1
```

**history_add_user** — buduje JSON fragment w arenie:
```
1. Oblicz potrzebny rozmiar:
   overhead = len('{"role":"user","content":""}') = 26
   escaped_len = json_escape(NULL, 0, input, len)   ; dry-run — oblicz rozmiar
   total = overhead + escaped_len
2. buf = arena_alloc(total)
3. Skopiuj prefix: {"role":"user","content":"
4. json_escape(buf + offset, ..., input, len)
5. Skopiuj suffix: "}
6. Zapisz msg_entries[msg_count] = { buf, total }
7. msg_count++
```

**history_add_tool** — analogicznie:
```json
{"role":"tool","tool_call_id":"<id>","content":"<result>"}
```

**history_add_raw_assistant** — prostsze, bo kopiujemy surowy JSON:
```
1. buf = arena_alloc_string(raw_json, len)
2. Ale musimy opakować w obiekt message:
   → Nie! W historii OpenAI wiadomość assistant to obiekt z pól role/content/tool_calls.
   → Surowy JSON z odpowiedzi API to WŁAŚNIE taki obiekt (choices[0].message).
   → Wystarczy skopiować as-is.
3. msg_entries[msg_count] = { buf, len }
4. msg_count++
```

### 6.12 agent.asm — Pętla agentowa

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `agent_init` | () → void | Inicjalizacja (załaduj config, etc.) |
| `agent_handle_input` | (input, len) → void | Obsłuż jedno zapytanie użytkownika (pełna pętla) |
| `tool_dispatch` | (name, name_len, args_json, args_json_len) → (result, result_len) | Dispatch narzędzia |

**Pseudokod agent_handle_input — w pełni rozpisany:**

```nasm
agent_handle_input:
    PROLOGUE
    ; Zachowaj input w callee-saved rejestrach
    mov r12, rdi                    ; input ptr
    mov r13, rsi                    ; input len
    xor r14d, r14d                  ; tool_rounds = 0

    ; Dodaj wiadomość usera do historii
    mov rdi, r12
    mov rsi, r13
    call history_add_user

.agent_loop:
    ; Sprawdź limit rund
    cmp r14, MAX_TOOL_ROUNDS
    jge .too_many_rounds

    ; Zbuduj request body
    call build_openai_request       ; wynik w request_buf

    ; Wyślij do OpenAI
    ; curl_post(endpoint, endpoint_len, auth_header, auth_len,
    ;           request_buf, request_len, response_buf, RESPONSE_BUF_SIZE)
    ; → rax = bytes_read lub < 0 (error)
    ; (argumenty ładowane z konfiguracji i buforów)
    call send_to_openai
    test rax, rax
    js .curl_error
    mov r15, rax                    ; response_len

    ; Parsuj odpowiedź
    call arena_mark
    push rax                        ; zachowaj mark na stosie

    mov rdi, response_buf
    mov rsi, r15
    call json_parse
    test rax, rax
    jz .parse_error
    mov rbx, rax                    ; root node

    ; Sprawdź error w odpowiedzi
    ; ... (patrz pseudokod z sekcji 1.2) ...

    ; Wyciągnij finish_reason
    ; ... nawiguj: choices → [0] → finish_reason ...
    ; Porównaj z "tool_calls" vs "stop"

    ; Jeśli tool_calls:
    ;   → dodaj surowy assistant message do historii
    ;   → parsuj tool_calls, wywołaj tool_dispatch dla każdego
    ;   → dodaj wyniki do historii
    ;   → arena_reset(mark)
    ;   → inc r14
    ;   → jmp .agent_loop

    ; Jeśli stop:
    ;   → wyciągnij content
    ;   → dodaj surowy assistant message do historii
    ;   → wypisz content
    ;   → arena_reset(mark)
    ;   → EPILOGUE

.too_many_rounds:
    ; Wypisz błąd o przekroczeniu limitu tool rounds
    EPILOGUE

.curl_error:
    ; Wypisz błąd o problemie z curl
    EPILOGUE

.parse_error:
    ; Wypisz surową odpowiedź (debug) + błąd parsowania
    pop rax
    call arena_reset
    EPILOGUE
```

### 6.13 weather.asm — Narzędzie get_weather

**Eksportowane symbole:**

| Funkcja | Sygnatura | Opis |
|---|---|---|
| `tool_weather` | (args_json, args_len, result_buf, result_max) → result_len | Pobierz pogodę |

**Algorytm:**
```
1. arena_mark()
2. json_unescape(tmp_buf, ..., args_json, args_len)   ; unescape zagnieżdżony JSON
3. json_parse(tmp_buf, ...) → args_dom
4. city_node = json_obj_get(args_dom, "city")
5. city_str, city_len = json_get_str(city_node)
6. Zbuduj URL: "wttr.in/<city>?format=3"
   - Uwaga: city może zawierać spacje — trzeba je zamienić na '+' lub %20
7. curl_get(url, url_len, result_buf, result_max) → result_len
8. arena_reset(mark)
9. return result_len
```

wttr.in z `?format=3` zwraca np.: `Warsaw: ⛅️  +15°C\n`
To prosty tekstowy wynik idealny do przekazania LLM jako tool result.

### 6.14 main.asm — Entry point

```nasm
global _start

_start:
    ; === 1. Inicjalizacja ===
    call arena_init
    test rax, rax
    jnz .fatal_error

    ; Wczytaj konfigurację
    lea rdi, [config_path]          ; "config" (relatywna ścieżka)
    call config_load
    test rax, rax
    jnz .config_error

    ; Zweryfikuj obecność klucza API
    lea rdi, [str_api_key_name]     ; "OPENAI_API_KEY"
    mov rsi, 14
    call config_get
    test rax, rax
    jz .missing_api_key

    ; Inicjalizuj historię
    call history_init

    ; Wypisz banner powitalny
    lea rdi, [banner_msg]
    mov rsi, banner_msg_len
    call print_str

    ; === 2. Pętla REPL ===
.repl_loop:
    ; Wypisz prompt
    lea rdi, [prompt_str]           ; "> "
    mov rsi, prompt_str_len
    call print_str

    ; Czytaj input
    lea rdi, [input_buf]
    mov rsi, INPUT_BUF_SIZE
    call read_line
    test rax, rax
    jz .eof                         ; EOF (Ctrl+D)
    js .read_error

    mov r12, rax                    ; input_len

    ; Sprawdź komendy specjalne
    lea rdi, [input_buf]
    lea rsi, [cmd_quit]             ; "/quit"
    mov rdx, 5
    call str_ncmp
    test eax, eax
    jz .exit_clean

    lea rdi, [input_buf]
    lea rsi, [cmd_clear]            ; "/clear"
    mov rdx, 6
    call str_ncmp
    test eax, eax
    jz .do_clear

    ; Puste linie — ignoruj
    cmp r12, 0
    je .repl_loop

    ; Obsłuż input przez agenta
    lea rdi, [input_buf]
    mov rsi, r12
    call agent_handle_input

    jmp .repl_loop

.do_clear:
    call history_clear
    ; Wypisz potwierdzenie
    jmp .repl_loop

.eof:
.exit_clean:
    mov rdi, 0
    call sys_exit

.config_error:
    ; "Error: Cannot load config file."
    jmp .fatal_exit

.missing_api_key:
    ; "Error: OPENAI_API_KEY not found in config."
    jmp .fatal_exit

; ...
```

**Sekcje danych (.data):**
```nasm
section .data
    DEFSTR banner_msg, "=== ASM AI Agent ===", 10, "Type /quit to exit, /clear to reset.", 10, 10
    DEFSTR prompt_str, "> "
    DEFSTR config_path, "config", 0
    DEFSTR str_api_key_name, "OPENAI_API_KEY"
    DEFSTR cmd_quit, "/quit"
    DEFSTR cmd_clear, "/clear"

    ; System prompt — OpenAI
    DEFSTR system_prompt, "You are a helpful AI assistant. You have access to the get_weather tool to check current weather conditions for any city."
    ; Pre-built system message JSON
    DEFSTR system_msg_json, '{"role":"system","content":"You are a helpful AI assistant. You have access to the get_weather tool to check current weather conditions for any city."}'

    ; Tool definition — statyczny JSON
    tool_definition: db '{"type":"function","function":{"name":"get_weather",'
                     db '"description":"Get current weather for a city",'
                     db '"parameters":{"type":"object","properties":{'
                     db '"city":{"type":"string","description":"City name"}},'
                     db '"required":["city"]}}}'
    tool_definition_len: equ $ - tool_definition

    ; URL endpoint OpenAI
    DEFSTR default_endpoint, "https://api.openai.com/v1/chat/completions"
    DEFSTR default_model, "gpt-4o"

    ; curl paths i flagi
    DEFSTR curl_path, "/usr/bin/curl", 0
    DEFSTR curl_flag_s, "-s", 0
    DEFSTR curl_flag_X, "-X", 0
    DEFSTR curl_flag_POST, "POST", 0
    DEFSTR curl_flag_GET, "GET", 0
    DEFSTR curl_flag_H, "-H", 0
    DEFSTR curl_flag_d, "-d", 0
    DEFSTR curl_flag_stdin, "@-", 0
    DEFSTR curl_flag_max_time, "--max-time", 0
    DEFSTR curl_flag_timeout, "30", 0
    DEFSTR content_type_hdr, "Content-Type: application/json", 0
    DEFSTR auth_hdr_prefix, "Authorization: Bearer "
```

**Sekcje danych niezainicjalizowanych (.bss):**
```nasm
section .bss
    input_buf:    resb INPUT_BUF_SIZE
    response_buf: resb RESPONSE_BUF_SIZE
    request_buf:  resb REQUEST_BUF_SIZE
    config_buf:   resb CONFIG_BUF_SIZE
    auth_header:  resb 600              ; "Authorization: Bearer " + API key
    auth_header_len: resq 1
```

---

## 7. Kluczowe algorytmy

### 7.1 Budowanie nagłówka Authorization

Na starcie (po config_load):
```
1. Kopiuj "Authorization: Bearer " do auth_header
2. Kopiuj wartość OPENAI_API_KEY za prefixem
3. Dopisz null byte
4. Oblicz i zapisz auth_header_len
```

### 7.2 Obsługa \uXXXX w JSON unescape

```
1. Czytaj 4 hex cyfry → codepoint (uint16)
2. Konwertuj do UTF-8:
   - codepoint <= 0x7F:    1 bajt  [0xxxxxxx]
   - codepoint <= 0x7FF:   2 bajty [110xxxxx 10xxxxxx]
   - codepoint <= 0xFFFF:  3 bajty [1110xxxx 10xxxxxx 10xxxxxx]
3. Surogatki (0xD800-0xDFFF): wymagają pary (\uD800\uDC00).
   Dla PoC: skip — zwróć replacement character (U+FFFD) lub literalnie \uXXXX.
```

### 7.3 URL-encoding nazwy miasta (dla wttr.in)

```
Iteruj po znakach city_str:
  - a-z, A-Z, 0-9, '-', '.', '_', '~': kopiuj as-is
  - spacja: zamień na '+'
  - inne: zamień na %XX (hex)
```

### 7.4 Read loop z pipe (curl_post)

```nasm
; rdi = fd (stdout_pipe read end)
; rsi = buf
; rdx = max_size
; Zwraca: rax = total bytes read
read_all_from_pipe:
    push rbx r12 r13
    mov rbx, rdi            ; fd
    mov r12, rsi            ; buf
    xor r13d, r13d          ; total = 0
.loop:
    mov rdi, rbx
    lea rsi, [r12 + r13]
    mov rdx, RESPONSE_BUF_SIZE
    sub rdx, r13
    jle .done               ; bufor pełny
    call sys_read
    test rax, rax
    jle .done               ; EOF lub error
    add r13, rax
    jmp .loop
.done:
    mov rax, r13
    pop r13 r12 rbx
    ret
```

---

## 8. Fazy implementacji

### Faza 1: Fundament (zielone światło: "Hello World")

**Pliki:** `main.asm`, `constants.inc`, `macros.inc`, `syscalls.asm`, `io.asm`

**Cel:** Program kompiluje się, wypisuje banner, czyta linię, echouje ją z powrotem.

**Kamień milowy:** `make && ./build/agent` wypisuje banner, czeka na input, echouje.

**Szczegóły implementacyjne:**
- `_start` → print banner → pętla: print prompt → read_line → print_line → repeat
- `/quit` — wyjście
- Makefile w pełni funkcjonalny (all, clean, mkdir build)
- .gitignore gotowy

**Szacowany zakres:** ~400 linii (includy + 3 pliki asm)

---

### Faza 2: Stringi i pamięć

**Pliki:** `strings.asm`, `memory.asm`, `structs.inc`

**Cel:** Utility stringowe i arena allocator działają i są przetestowane.

**Kamień milowy:** test_strings linkuje się i przechodzi — weryfikuje strlen, strcmp, memcpy, json_escape, json_unescape, int_to_str.

**Szczegóły implementacyjne:**
- Każda funkcja stringowa z pełnym bounds checking
- Arena: init → alloc kilkaset bajtów → mark → alloc jeszcze → reset → alloc ponownie (weryfikacja że wskaźnik wrócił)
- json_escape/json_unescape: kluczowe dla bezpieczeństwa — muszą poprawnie obsłużyć: `"`, `\`, `\n`, `\t`, `\uXXXX`

**Szacowany zakres:** ~450 linii

---

### Faza 3: Konfiguracja

**Pliki:** `config.asm`

**Cel:** Wczytanie pliku `config`, ekstrakcja klucza API.

**Kamień milowy:** Program wczytuje config i wypisuje "API key loaded (length: N)".

**Szczegóły implementacyjne:**
- Parsowanie linia-po-linii
- Obsługa komentarzy (#), pustych linii, brak wartości, trailing whitespace
- Budowanie auth_header: "Authorization: Bearer " + klucz

**Szacowany zakres:** ~200 linii

---

### Faza 4: curl wrapper

**Pliki:** `curl.asm`

**Cel:** Funkcje curl_get i curl_post działają.

**Kamień milowy #1:** `curl_get("http://httpbin.org/get")` — wynik wypisany na stdout.
**Kamień milowy #2:** `curl_post` z hardcoded JSON body do echo endpoint.

**Szczegóły implementacyjne:**
- Budowanie argv na stosie — kluczowy fragment (łatwo o bug z wyrównaniem i null terminacją)
- 2 pipe'y, fork, dup2 × 2, close × 4 (unused ends), execve
- Read loop, waitpid, sprawdzenie exit code
- Obsługa błędów: fork failed, pipe failed, execve failed, curl non-zero exit

**Szacowany zakres:** ~350 linii

**Uwaga krytyczna:** To najniebezpieczniejszy moduł pod kątem leak'ów deskryptorów plików.
Każda ścieżka błędu MUSI zamknąć wszystkie otwarte deskryptory.

---

### Faza 5: Parser JSON

**Pliki:** `json_parser.asm`, `json_access.asm`

**Cel:** Pełny parser + nawigacja po DOM tree.

**Kamień milowy:** test_json_parser parsuje kilka hardcoded JSON-ów (prosty obiekt, zagnieżdżone obiekty, tablica, stringi z escape'ami, liczby, null, bool) i weryfikuje strukturę DOM.

**Szczegóły implementacyjne:**
- Recursive descent — 7 procedur parsujących + 3 helpery
- Alokacja nodów przez arena_alloc
- Przechowywanie src_start/src_end w każdym nodzie
- Tymczasowe tablice kv/elements — alokowane w arenie z rozsądnym max (lub na stosie)
- json_access: linearne przeszukiwanie kluczy O(n) — wystarczające dla rozmiarów < 100 kluczy

**Szacowany zakres:** ~800 linii (parser) + ~200 linii (access) = ~1000 linii

**Ten moduł wymaga najstaranniejszego testowania.**
Sugerowane test cases:
1. `{}` — pusty obiekt
2. `[]` — pusta tablica
3. `{"key": "value"}` — prosty obiekt
4. `{"a": {"b": {"c": 42}}}` — zagnieżdżone obiekty
5. `[1, "two", true, null, [3]]` — mieszana tablica
6. `{"msg": "hello \"world\"\\n"}` — string z escape'ami
7. `{"x": -3.14e+2}` — liczba z eksponentą
8. Fragment realnej odpowiedzi OpenAI (hardcoded)
9. Fragment z tool_calls
10. Malformed JSON — weryfikacja graceful error

---

### Faza 6: Builder JSON

**Pliki:** `json_builder.asm`

**Cel:** Budowanie poprawnych JSON request bodies.

**Kamień milowy:** build_openai_request z hardcoded historią generuje poprawny JSON (weryfikowany parsowaniem go z powrotem parserem z Fazy 5).

**Szczegóły implementacyjne:**
- Builder z bounds checking na każdej operacji append
- Kluczowe: `jb_append_str` musi poprawnie escapować content użytkownika
  (ochrona przed JSON injection — złośliwy input z `"` lub `\`)

**Szacowany zakres:** ~300 linii

---

### Faza 7: Integracja OpenAI API (MVP — jeden strzał)

**Pliki:** `agent.asm` (częściowo), `history.asm` (częściowo)

**Cel:** Agent wysyła jedno zapytanie do OpenAI i wypisuje odpowiedź.

**Kamień milowy:** Użytkownik wpisuje "Hello!", agent wysyła do API, parsuje odpowiedź, wypisuje content.

**Szczegóły implementacyjne:**
- Budowanie request body z jedną wiadomością user
- curl_post do endpoint z auth header
- Parsowanie odpowiedzi: choices[0].message.content
- Obsługa błędu API (pole "error" w odpowiedzi)
- Na tym etapie BEZ tool_calls i BEZ historii

**Szacowany zakres:** ~200 linii

---

### Faza 8: Historia konwersacji (multi-turn)

**Pliki:** `history.asm` (pełny), rozszerzenie `agent.asm`

**Cel:** Pełny multi-turn — agent pamięta kontekst.

**Kamień milowy:** Rozmowa:
```
> My name is Alice.
Agent: Nice to meet you, Alice!
> What is my name?
Agent: Your name is Alice.
```

**Szczegóły implementacyjne:**
- history_add_user, history_add_raw_assistant
- build_openai_request iteruje po historii
- System message jako pierwszy element messages
- Obsługa /clear (reset historii)

**Szacowany zakres:** ~250 linii (nowa historia + modyfikacje agenta)

---

### Faza 9: Pętla agentowa z tool calling

**Pliki:** `agent.asm` (pełny), `weather.asm`

**Cel:** Agent wykrywa tool_calls, executuje narzędzie, wraca z wynikiem do LLM.

**Kamień milowy:**
```
> What's the weather like in Warsaw?
[Tool call: get_weather(city="Warsaw")]
[Tool result: Warsaw: ⛅  +15°C]
Agent: The current weather in Warsaw is partly cloudy with a temperature of 15°C.
```

**Szczegóły implementacyjne:**
- Detekcja finish_reason == "tool_calls"
- Ekstrakcja tool_calls array: id, function.name, function.arguments
- tool_dispatch: porównanie name z "get_weather"
- Parsowanie zagnieżdżonego JSON w arguments (unescape + parse)
- weather.asm: budowanie URL wttr.in, curl_get, zwrot wyniku
- history_add_tool (z tool_call_id)
- Re-query LLM (pętla) z limitem MAX_TOOL_ROUNDS
- Obsługa wielu tool_calls w jednej odpowiedzi (iteracja po tablicy)

**Szacowany zakres:** ~400 linii

---

### Faza 10: Dopracowanie i dokumentacja

**Cel:** Robustność, UX, dokumentacja.

**Zadania:**
1. **Error messages** — czytelne komunikaty po polsku/angielsku dla wszystkich scenariuszy błędów
2. **Edge cases:**
   - Pusty input (ignoruj)
   - Bardzo długi input (obetnij z ostrzeżeniem)
   - Timeout curl (--max-time)
   - Brak curl w systemie (execve zwraca -1)
   - Odpowiedź API przekraczająca bufor (graceful truncation)
   - Malformed JSON z API (print raw + error)
3. **README.md** — pełna instrukcja:
   - Wymagania: Linux x86_64, NASM, ld, curl
   - Kompilacja: `make`
   - Konfiguracja: skopiuj config.example → config, wpisz klucz API
   - Użycie: `./build/agent`
   - Komendy: `/quit`, `/clear`
   - Architektura (diagram)
4. **Komentarze w kodzie** — każdy moduł z nagłówkiem opisującym cel, każda nietrywialna sekwencja instrukcji z komentarzem
5. **Opcjonalnie**: wyświetlanie usage (token count) z odpowiedzi API

**Szacowany zakres:** ~200 linii kodu + dokumentacja

---

## 9. Strategia testowania

### 9.1 Testy jednostkowe (assembly)

Każdy test to osobny plik .asm kompilowany i linkowany z testowanym modułem.
Framework testowy: minimalistyczny — makra `ASSERT_EQ`, `ASSERT_STR_EQ`, `TEST_PASS`, `TEST_FAIL`.

```nasm
; W macros.inc lub test_macros.inc:
%macro ASSERT_EQ 2
    cmp %1, %2
    je %%pass
    ; print FAIL + test name
    jmp test_failed
%%pass:
%endmacro
```

Plik `tests/run_tests.sh` kompiluje i uruchamia każdy test, raportuje PASS/FAIL.

### 9.2 Testy integracyjne (manualne)

| # | Test | Weryfikacja |
|---|------|-------------|
| 1 | `echo "Hello" \| ./build/agent` | Agent odpowiada sensownie |
| 2 | Zapytanie o pogodę | Tool call wykonany, wynik poprawny |
| 3 | Multi-turn z kontekstem | Agent pamięta poprzednie wiadomości |
| 4 | `/clear` + zapytanie o kontekst | Agent NIE pamięta |
| 5 | `/quit` | Czyste wyjście (exit code 0) |
| 6 | Ctrl+D (EOF) | Czyste wyjście |
| 7 | Brak pliku config | Czytelny komunikat błędu |
| 8 | Nieprawidłowy klucz API | Agent wypisuje błąd API |
| 9 | Brak curl | Komunikat o brakującym curl |
| 10 | Bardzo długi input (>4KB) | Graceful truncation |

### 9.3 Testy parsera JSON

Hardcoded JSON strings w test_json_parser.asm, weryfikacja DOM tree:
- Typ każdego node'a
- Wartości stringów
- Liczba elementów tablic/obiektów
- src_start/src_end — porównanie z oczekiwanym podciągiem

### 9.4 Mockowanie curl (opcjonalnie)

Skrypt shell `tests/mock_curl.sh` zamiast prawdziwego curl — zwraca predefiniowane
odpowiedzi. Ustawiany przez podanie pełnej ścieżki w config lub zmienną env.

---

## 10. Obsługa błędów

### Strategia ogólna

Każdy syscall zwraca wynik w `rax`. Wartość ujemna (`js` / `test rax, rax` + `js`) oznacza błąd.

**3 poziomy obsługi:**
1. **Fatalny** (nie da się kontynuować) — np. arena_init, config_load: wypisz komunikat, `sys_exit(1)`
2. **Krytyczny per-request** — np. curl_failed, parse_error: wypisz komunikat, wróć do REPL
3. **Ostrzeżenie** — np. finish_reason="length": wypisz warning, kontynuuj normalnie

### Tablica błędów

| Moduł | Błąd | Poziom | Reakcja |
|---|---|---|---|
| memory | Arena OOM | Fatalny | "Out of memory. Restart agent." |
| config | File not found | Fatalny | "Cannot open 'config'. Copy config.example to config." |
| config | Missing API key | Fatalny | "OPENAI_API_KEY not set in config." |
| curl | fork() failed | Krytyczny | "System error: fork failed." |
| curl | execve() failed | Krytyczny | "Error: curl not found at /usr/bin/curl." |
| curl | Non-zero exit | Krytyczny | "curl error (exit code N)." |
| json_parser | Syntax error | Krytyczny | "JSON parse error. Raw response: <first 200 bytes>" |
| agent | API error response | Krytyczny | "[API Error] <message from API>" |
| agent | Max tool rounds | Warning | "Tool call limit reached." |
| agent | finish_reason=length | Warning | "Response truncated by token limit." |
| history | Max messages | Warning | "Conversation too long. Use /clear." |
| io | Read error | Krytyczny | "Read error." |
| io | Buffer full | Warning | "Input truncated to N bytes." |

### Cleanup w curl.asm

Każda ścieżka błędu w curl_post/curl_get musi zamknąć otwarte deskryptory.
Pattern: dedykowane etykiety cleanup z jump table:

```nasm
.error_after_fork:
    ; Zamknij 4 pipe fds
    jmp .cleanup_pipes
.error_after_close_unused:
    ; Zamknij 2 remaining pipe fds
    jmp .cleanup_remaining
.cleanup_pipes:
    ; sys_close × 4
.cleanup_remaining:
    ; sys_close × 2
.error_return:
    mov rax, ERR_CURL_FAILED
    ret
```

---

## 11. Bezpieczeństwo i mitigacje

### 11.1 Buffer overflow

| Wektor | Mitigacja |
|---|---|
| Input użytkownika > INPUT_BUF_SIZE | `read_line` przyjmuje max_len, nigdy nie pisze poza bufor |
| Odpowiedź curl > RESPONSE_BUF_SIZE | Read loop sprawdza `total_read < max`, curl z `--max-filesize` (opcjonalnie) |
| Request body > REQUEST_BUF_SIZE | Builder sprawdza bounds na każdym append, zwraca ERR przy overflow |
| JSON parser alokuje za dużo | Arena ma twardy limit (ARENA_SIZE), arena_alloc zwraca NULL |
| Zagnieżdżony JSON (stack overflow) | Licznik głębokości rekurencji (max 64) |

### 11.2 JSON Injection

Jeśli input użytkownika zawiera `"`, `\`, lub znaki kontrolne, a zostanie
wstawiony do JSON bez escapowania → malformed JSON.

**Mitigacja:** `json_escape` wywoływane ZAWSZE przy wstawianiu user content
do request body (w `history_add_user` i `history_add_tool`).

### 11.3 Command injection (curl)

curl wywołany jest przez `execve` z tablicą argv — NIE przez shell.
To eliminuje shellcode injection (brak interpretacji `$()`, `;`, `|` itp.).
URL dla wttr.in jest URL-encoded (weather.asm), co zapobiega injection via city name.

### 11.4 API key exposure

Klucz API jest widoczny w liście procesów (`ps aux`) jako argument curl
(nagłówek Authorization). Jest to akceptowalne ograniczenie dla PoC
(systemy produkcyjne używają kernel keyring lub ograniczają listę procesów).

**Mitigacja opcjonalna:** curl obsługuje `--header @<file>` — można zapisać
header do tymczasowego pliku z `0600` permissions. Poza zakresem PoC.

### 11.5 Deskryptory plików — leaks

Niezamknięte deskryptory w procesie child po failed execve → child process
dziedziczy pipe fds i nie jest terminowany.

**Mitigacja:** child wykonuje `sys_exit(127)` jeśli execve zwróci kontrolę
(execve wraca tylko przy błędzie). Flaga `O_CLOEXEC` na pipe descriptors
(via `sys_pipe2` zamiast `sys_pipe`) mogłaby dodatkowo pomóc, ale wymaga
syscall #293 (pipe2). Do rozważenia.

---

## 12. Znane ograniczenia

| # | Ograniczenie | Wpływ | Ewentualne rozwiązanie |
|---|---|---|---|
| 1 | Brak streaming | Odpowiedź pojawia się w całości po zakończeniu generowania | Implementacja SSE parser (bardzo złożone) |
| 2 | Max request body ~64KB z pipe | Przy długich konwersacjach pipe write blokuje | sys_poll na obu pipe'ach (lub zwiększenie pipe buffer przez fcntl F_SETPIPE_SZ) |
| 3 | Statyczny bufor odpowiedzi 256KB | Ekstremalnie długie odpowiedzi ucięte | Dynamiczna alokacja (mmap/realloc z areny) |
| 4 | Brak retry | Transient network errors terminują zapytanie | Retry loop z backoff (dodatkowa złożoność) |
| 5 | Jedno narzędzie | Tylko get_weather | Architektura dispatch table pozwala łatwe dodawanie |
| 6 | ASCII-centric string ops | Brak pełnej obsługi UTF-8 w string utils | Wystarczające dla JSON (bajt-po-bajcie) |
| 7 | Hardcoded curl path | `/usr/bin/curl` — nie zadziała jeśli curl jest gdzieś indziej | Wyszukanie w PATH (lub konfigurowalność) |
| 8 | Brak obsługi surogatek JSON | `\uD800\uDC00` → replacement char | Pełna implementacja par surogatek → UTF-8 |
| 9 | Liniowe wyszukiwanie kluczy JSON | O(n) per dostęp | Hash map — overkill dla rozmiarów API responses |
| 10 | Arena nigdy nie zwalnia historii | Długie sesje → rosnące zużycie pamięci | Limit wiadomości + ring buffer |

---

## Podsumowanie szacunków

| Moduł | Szacowane linie kodu |
|---|---|
| constants.inc + macros.inc + structs.inc | ~200 |
| syscalls.asm | ~150 |
| strings.asm | ~350 |
| memory.asm | ~100 |
| io.asm | ~120 |
| config.asm | ~200 |
| curl.asm | ~350 |
| json_parser.asm | ~800 |
| json_builder.asm | ~300 |
| json_access.asm | ~200 |
| history.asm | ~250 |
| agent.asm | ~350 |
| weather.asm | ~120 |
| main.asm | ~200 |
| **Testy** | ~400 |
| **RAZEM** | **~3890 linii** |

Kluczowa ścieżka krytyczna:
**Faza 1 → 2 → 3 → 4 → 5 → 6 → 7 → 8 → 9 → 10**

Każda faza buduje na poprzedniej. Największe ryzyko techniczne: **Faza 5 (JSON parser)** —
to najbardziej skomplikowany moduł, wymagający najstaranniejszego testowania.
