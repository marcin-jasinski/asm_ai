; =============================================================================
; syscalls.asm — Thin Linux x86_64 syscall wrappers
;
; Exported symbols:
;   sys_read    (fd, buf, count) → bytes_read
;   sys_write   (fd, buf, count) → bytes_written
;   sys_open    (path, flags, mode) → fd
;   sys_close   (fd) → 0
;   sys_brk     (addr) → new_brk
;   sys_pipe    (pipefd_ptr) → 0
;   sys_dup2    (oldfd, newfd) → newfd
;   sys_fork    () → pid (0 in child, >0 in parent)
;   sys_execve  (path, argv, envp) → does not return on success
;   sys_exit    (code) → does not return
;   sys_wait4   (pid, status_ptr, options, rusage) → pid
;
; All wrappers: set rax to the syscall number, issue syscall, return rax.
; Error checking (rax < 0) is the caller's responsibility.
; =============================================================================

%include "constants.inc"

section .text

; sys_read(rdi=fd, rsi=buf, rdx=count)
; Returns: rax = bytes read (negative on error)
global sys_read
sys_read:
    mov rax, SYS_READ
    syscall
    ret

; sys_write(rdi=fd, rsi=buf, rdx=count)
; Returns: rax = bytes written (negative on error)
global sys_write
sys_write:
    mov rax, SYS_WRITE
    syscall
    ret

; sys_open(rdi=path, rsi=flags, rdx=mode)
; Returns: rax = file descriptor (negative on error)
global sys_open
sys_open:
    mov rax, SYS_OPEN
    syscall
    ret

; sys_close(rdi=fd)
; Returns: rax = 0 (negative on error)
global sys_close
sys_close:
    mov rax, SYS_CLOSE
    syscall
    ret

; sys_brk(rdi=addr)
; Returns: rax = new program break
global sys_brk
sys_brk:
    mov rax, SYS_BRK
    syscall
    ret

; sys_pipe(rdi=pipefd_ptr)
; pipefd_ptr points to int[2]: [0]=read_end, [1]=write_end
; Returns: rax = 0 (negative on error)
global sys_pipe
sys_pipe:
    mov rax, SYS_PIPE
    syscall
    ret

; sys_dup2(rdi=oldfd, rsi=newfd)
; Returns: rax = newfd (negative on error)
global sys_dup2
sys_dup2:
    mov rax, SYS_DUP2
    syscall
    ret

; sys_fork()
; Returns: rax = 0 in child, child PID in parent (negative on error)
global sys_fork
sys_fork:
    mov rax, SYS_FORK
    syscall
    ret

; sys_execve(rdi=path, rsi=argv, rdx=envp)
; Does not return on success. Returns negative on error.
global sys_execve
sys_execve:
    mov rax, SYS_EXECVE
    syscall
    ret

; sys_exit(rdi=code)
; Does not return.
global sys_exit
sys_exit:
    mov rax, SYS_EXIT
    syscall
    ; unreachable

; sys_wait4(rdi=pid, rsi=status_ptr, rdx=options, rcx=rusage)
; Returns: rax = pid of waited child (negative on error)
global sys_wait4
sys_wait4:
    mov rax, SYS_WAIT4
    ; rusage is the 4th arg — ABI uses r10 for 4th syscall arg, but wait4
    ; uses rcx in C. We follow the kernel ABI: move rcx → r10.
    mov r10, rcx
    syscall
    ret
