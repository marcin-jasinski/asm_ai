; =============================================================================
; constants.inc — Global constants for asm_ai
;
; Contains: syscall numbers, file descriptors, open() flags, buffer sizes,
;           arena limits, agent limits, JSON type codes, message type codes,
;           and error codes.
;
; Rules: NO executable code, NO data definitions. Constants only.
; =============================================================================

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
INPUT_BUF_SIZE      equ 4096        ; 4 KB  — user input
RESPONSE_BUF_SIZE   equ 262144      ; 256 KB — curl response
REQUEST_BUF_SIZE    equ 524288      ; 512 KB — JSON request body
CONFIG_BUF_SIZE     equ 4096        ; 4 KB  — config file

; === Arena allocator ===
ARENA_SIZE          equ 2097152     ; 2 MB

; === Agent limits ===
MAX_MESSAGES        equ 100         ; max messages in history
MAX_TOOL_ROUNDS     equ 5           ; max tool-calling rounds per query
MAX_CONFIG_ENTRIES  equ 16          ; max entries in config file
MAX_CONFIG_KEY_LEN  equ 64
MAX_CONFIG_VAL_LEN  equ 512

; === JSON node types ===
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
