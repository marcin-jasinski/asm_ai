; =============================================================================
; macros.inc — NASM macros for asm_ai
;
; Contains: SYSCALL (1-6 args), PROLOGUE/EPILOGUE, DEFSTR
;
; Rules: NO executable code, NO data definitions. Macros only.
; =============================================================================

; --- Syscall macro (1 to 7 arguments: syscall_nr [, rdi [, rsi [, rdx [, r10 [, r8 [, r9]]]]]]) ---
; Usage examples:
;   SYSCALL SYS_EXIT, 0
;   SYSCALL SYS_WRITE, STDOUT, msg, msg_len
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

; --- Function prologue: save frame pointer, establish new frame ---
; Must appear at the very start of every non-trivial function.
%macro PROLOGUE 0
    push rbp
    mov  rbp, rsp
%endmacro

; --- Function epilogue: restore frame pointer and return ---
; Must appear at every exit point of a function that used PROLOGUE.
%macro EPILOGUE 0
    mov  rsp, rbp
    pop  rbp
    ret
%endmacro

; --- String literal with automatic byte length constant ---
; Usage: DEFSTR my_str, "hello"
;        DEFSTR my_str, {"hello", 10}   ; braces required for multi-token db values
; Defines: my_str (label) and my_str_len (equ $ - my_str)
; Note: only a single db argument is accepted. For strings with embedded byte
; literals (e.g. newlines), use braces to group them: DEFSTR s, {"text", 10}.
; Alternatively, declare the label + db manually and set _len with equ.
%macro DEFSTR 2
    %1:     db %2
    %1_len: equ $ - %1
%endmacro
