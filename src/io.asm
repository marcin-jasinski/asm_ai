; =============================================================================
; io.asm — Terminal I/O routines
;
; Exported symbols:
;   print_str   (ptr, len) → void          Write len bytes to stdout
;   print_cstr  (ptr) → void               Write null-terminated string to stdout
;   print_line  (ptr, len) → void          Write len bytes + newline to stdout
;   print_err   (ptr, len) → void          Write len bytes to stderr
;   read_line   (buf, max_len) → bytes_read Read one line from stdin
;
; Calling convention: System V AMD64 ABI.
; Callee-saved registers used: rbx, r12, r13, r14, r15 (saved/restored per function).
; =============================================================================

%include "constants.inc"
%include "macros.inc"

extern sys_write
extern sys_read

section .data
    newline: db 10          ; ASCII line-feed

section .text

; -----------------------------------------------------------------------------
; print_str(rdi=ptr, rsi=len) → void
; Writes exactly len bytes from ptr to stdout.
; -----------------------------------------------------------------------------
global print_str
print_str:
    PROLOGUE
    ; rdi=fd(STDOUT=1), rsi=buf, rdx=count
    mov rdx, rsi            ; count = len
    mov rsi, rdi            ; buf   = ptr
    mov rdi, STDOUT
    call sys_write
    EPILOGUE

; -----------------------------------------------------------------------------
; print_cstr(rdi=ptr) → void
; Writes a null-terminated string to stdout.
; Determines length by scanning for the null terminator.
; -----------------------------------------------------------------------------
global print_cstr
print_cstr:
    PROLOGUE
    push r12
    push rbx                ; alignment pad (keeps rsp 16-byte aligned before call)
    mov r12, rdi            ; save ptr (callee-saved)
    ; Compute length: scan for null byte, capped at INPUT_BUF_SIZE to guard
    ; against callers passing a buffer with no null terminator.
    xor ecx, ecx
.scan_loop:
    cmp ecx, INPUT_BUF_SIZE
    jge .cstr_done          ; safety cap — treat as zero-length if no null found
    cmp byte [r12 + rcx], 0
    je .scan_done
    inc ecx
    jmp .scan_loop
.scan_done:
    ; rcx = length
    test rcx, rcx
    jz .cstr_done           ; nothing to write
    mov rdi, STDOUT
    mov rsi, r12
    mov rdx, rcx
    call sys_write
.cstr_done:
    pop rbx
    pop r12
    EPILOGUE

; -----------------------------------------------------------------------------
; print_line(rdi=ptr, rsi=len) → void
; Writes len bytes from ptr to stdout, then appends a newline character.
; -----------------------------------------------------------------------------
global print_line
print_line:
    PROLOGUE
    push r12
    push r13
    mov r12, rdi            ; save ptr
    mov r13, rsi            ; save len

    ; Write the string itself
    mov rdx, r13
    mov rsi, r12
    mov rdi, STDOUT
    call sys_write

    ; Write newline
    mov rdi, STDOUT
    lea rsi, [rel newline]
    mov rdx, 1
    call sys_write
    pop r13
    pop r12
    EPILOGUE

; -----------------------------------------------------------------------------
; print_err(rdi=ptr, rsi=len) → void
; Writes len bytes from ptr to stderr.
; -----------------------------------------------------------------------------
global print_err
print_err:
    PROLOGUE
    mov rdx, rsi            ; count
    mov rsi, rdi            ; buf
    mov rdi, STDERR
    call sys_write
    EPILOGUE

; -----------------------------------------------------------------------------
; read_line(rdi=buf, rsi=max_len) → rax=bytes_read
;
; Reads bytes one at a time from stdin until:
;   - a newline (\n, 0x0A) is encountered (consumed but not stored), OR
;   - max_len - 1 bytes have been read (leaves room for null terminator), OR
;   - EOF (sys_read returns 0).
;
; The result in buf is NOT null-terminated — the caller receives the count.
; Returns: rax = number of bytes stored (0 on EOF before any data, negative on error).
; -----------------------------------------------------------------------------
global read_line
read_line:
    PROLOGUE
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi            ; buf ptr
    mov r13, rsi            ; max_len
    xor r14d, r14d          ; r14 = bytes read so far (count)

    ; Reserve 8 bytes on stack for single-byte read buffer (keeps rsp 16-aligned)
    sub rsp, 8
    mov r15, rsp            ; r15 = address of single-byte buffer

.read_byte:
    ; Check: have we reached max_len - 1?
    lea rcx, [r14 + 1]
    cmp rcx, r13
    jge .rl_done            ; buffer full — stop reading

    ; sys_read(STDIN, &byte, 1)
    mov rdi, STDIN
    mov rsi, r15
    mov rdx, 1
    call sys_read

    test rax, rax
    jl .rl_error            ; negative → error, propagate
    jz .rl_done             ; 0 → EOF

    ; Read one byte successfully
    movzx eax, byte [r15]
    cmp al, 10              ; newline?
    je .rl_done             ; yes — stop, don't store it

    ; Store byte in buffer
    mov [r12 + r14], al
    inc r14
    jmp .read_byte

.rl_done:
    add rsp, 8              ; restore temp buffer slot
    mov rax, r14            ; return byte count
    pop r15
    pop r14
    pop r13
    pop r12
    EPILOGUE

.rl_error:
    add rsp, 8
    ; rax already holds the negative error code from sys_read
    pop r15
    pop r14
    pop r13
    pop r12
    EPILOGUE
