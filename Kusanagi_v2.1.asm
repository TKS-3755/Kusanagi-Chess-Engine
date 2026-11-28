; ============================================================================
; Kusanagi.asm - v2.0 - The Ghost in the Machine
; Authored by: Tonmoy KS (original design)
;
; UCI chess engine in pure x86-64 NASM for Linux (no libc, raw syscalls).
;
;   nasm -f elf64 -g Kusanagi.asm -o Kusanagi.o
;   ld Kusanagi.o -o Kusanagi
;   ./Kusanagi
;
; Board: 0x88 mailbox, a1 = 0x00 ... h8 = 0x77.  Pieces: 1..6 = white P N B R Q K,
;        9..14 = black P N B R Q K, 0 = empty.  Side to move: 0 = white, 8 = black.
; Move : dword  from | to<<8 | promoPiece<<16 | flags (F_CAP, F_EP, F_DP, F_CASTLE)
; Calling convention (System V like): args rdi rsi rdx rcx r8 r9, result rax.
;   rbx rbp r12-r15 are preserved by every routine; everything else may be clobbered.
; ============================================================================

; --- Linux syscall numbers (x86_64) ---
SYS_READ          equ 0
SYS_WRITE         equ 1
SYS_OPEN          equ 2
SYS_CLOSE         equ 3
SYS_POLL          equ 7
SYS_EXIT          equ 60
SYS_CLOCK_GETTIME equ 228

; --- Pieces / colours ---
W_PAWN   equ 1
W_KNIGHT equ 2
W_BISHOP equ 3
W_ROOK   equ 4
W_QUEEN  equ 5
W_KING   equ 6
B_PAWN   equ 9
B_KNIGHT equ 10
B_BISHOP equ 11
B_ROOK   equ 12
B_QUEEN  equ 13
B_KING   equ 14

; --- Move flags ---
F_CAP    equ 0x100000
F_EP     equ 0x200000
F_DP     equ 0x400000
F_CASTLE equ 0x800000
PROMO_Q  equ 5<<16
PROMO_R  equ 4<<16
PROMO_B  equ 3<<16
PROMO_N  equ 2<<16

; --- Search constants ---
INF         equ 32000
MATE        equ 31000
MATE_BOUND  equ 30800
MAX_PLY     equ 100
MAX_DEPTH   equ 64
TT_ENTRIES  equ 1<<21
TT_MASK     equ TT_ENTRIES-1
TT_CMASK    equ TT_ENTRIES/2-1       ; 2-entry clusters (32 bytes)
TT_EXACT    equ 1
TT_LOWER    equ 2
TT_UPPER    equ 3

; --- Memory layout ---
PLY_STRIDE  equ 1024                  ; bytes of move list per ply (256 moves)
MOVES_BYTES equ 128*PLY_STRIDE
SCORE_OFF   equ MOVES_BYTES           ; score of move at [p] lives at [p+SCORE_OFF]
UNDO_ENTRIES equ 2048
OUTBUF_SIZE equ 65536
INBUF_SIZE  equ 65536
LINE_MAX    equ 16384
BOOK_BYTES  equ 1<<20

ZOB_CASTLE  equ 2048*8
ZOB_EP      equ ZOB_CASTLE+16*8
ZOB_SIDE    equ ZOB_EP+8*8

section .data

; ---- piece values (index = piece type, king = 20000 for SEE) ----
piece_val: dw 0, 100, 320, 330, 500, 900, 20000
mat_val:   dw 0, 100, 320, 330, 500, 900, 0
phase_w:   db 0, 0, 1, 1, 2, 4, 0
passed_bonus: db 0, 10, 30, 50, 75, 100, 150, 0

; ---- direction tables (0x88 offsets) ----
; king_dirs: first four are rook directions, last four bishop directions
king_dirs:   db 1, -1, 16, -16, 15, -15, 17, -17
knight_dirs: db 14, -14, 18, -18, 31, -31, 33, -33

; ---- piece-square tables, a8-first layout (row 0 = rank 8) ----
; white indexes with (r*8+f)^56, black with r*8+f.  Order: P N B R Q K(mg) K(eg)
pst_all:
    ; pawn
    db   0,   0,   0,   0,   0,   0,   0,   0
    db  50,  50,  50,  50,  50,  50,  50,  50
    db  10,  10,  20,  30,  30,  20,  10,  10
    db   5,   5,  10,  25,  25,  10,   5,   5
    db   0,   0,   0,  20,  20,   0,   0,   0
    db   5,  -5, -10,   0,   0, -10,  -5,   5
    db   5,  10,  10, -20, -20,  10,  10,   5
    db   0,   0,   0,   0,   0,   0,   0,   0
    ; knight
    db -50, -40, -30, -30, -30, -30, -40, -50
    db -40, -20,   0,   0,   0,   0, -20, -40
    db -30,   0,  10,  15,  15,  10,   0, -30
    db -30,   5,  15,  20,  20,  15,   5, -30
    db -30,   0,  15,  20,  20,  15,   0, -30
    db -30,   5,  10,  15,  15,  10,   5, -30
    db -40, -20,   0,   5,   5,   0, -20, -40
    db -50, -40, -30, -30, -30, -30, -40, -50
    ; bishop
    db -20, -10, -10, -10, -10, -10, -10, -20
    db -10,   0,   0,   0,   0,   0,   0, -10
    db -10,   0,   5,  10,  10,   5,   0, -10
    db -10,   5,   5,  10,  10,   5,   5, -10
    db -10,   0,  10,  10,  10,  10,   0, -10
    db -10,  10,  10,  10,  10,  10,  10, -10
    db -10,   5,   0,   0,   0,   0,   5, -10
    db -20, -10, -10, -10, -10, -10, -10, -20
    ; rook
    db   0,   0,   0,   0,   0,   0,   0,   0
    db   5,  10,  10,  10,  10,  10,  10,   5
    db  -5,   0,   0,   0,   0,   0,   0,  -5
    db  -5,   0,   0,   0,   0,   0,   0,  -5
    db  -5,   0,   0,   0,   0,   0,   0,  -5
    db  -5,   0,   0,   0,   0,   0,   0,  -5
    db  -5,   0,   0,   0,   0,   0,   0,  -5
    db   0,   0,   0,   5,   5,   0,   0,   0
    ; queen
    db -20, -10, -10,  -5,  -5, -10, -10, -20
    db -10,   0,   0,   0,   0,   0,   0, -10
    db -10,   0,   5,   5,   5,   5,   0, -10
    db  -5,   0,   5,   5,   5,   5,   0,  -5
    db   0,   0,   5,   5,   5,   5,   0,  -5
    db -10,   5,   5,   5,   5,   5,   0, -10
    db -10,   0,   5,   0,   0,   0,   0, -10
    db -20, -10, -10,  -5,  -5, -10, -10, -20
    ; king middlegame
    db -30, -40, -40, -50, -50, -40, -40, -30
    db -30, -40, -40, -50, -50, -40, -40, -30
    db -30, -40, -40, -50, -50, -40, -40, -30
    db -30, -40, -40, -50, -50, -40, -40, -30
    db -20, -30, -30, -40, -40, -30, -30, -20
    db -10, -20, -20, -20, -20, -20, -20, -10
    db  20,  20,   0,   0,   0,   0,  20,  20
    db  20,  30,  10,   0,   0,  10,  30,  20
    ; king endgame
    db -50, -40, -30, -20, -20, -30, -40, -50
    db -30, -20, -10,   0,   0, -10, -20, -30
    db -30, -10,  20,  30,  30,  20, -10, -30
    db -30, -10,  30,  40,  40,  30, -10, -30
    db -30, -10,  30,  40,  40,  30, -10, -30
    db -30, -10,  20,  30,  30,  20, -10, -30
    db -30, -30,   0,   0,   0,   0, -30, -30
    db -50, -30, -30, -30, -30, -30, -30, -50

; ---- natural log * 100 (for the LMR table) ----
ln_table:
    dw 0, 0, 69, 110, 139, 161, 179, 195, 208, 220, 230, 240, 248, 256, 264, 271
    dw 277, 283, 289, 294, 300, 304, 309, 314, 318, 322, 326, 330, 333, 337, 340, 343
    dw 347, 350, 353, 356, 358, 361, 364, 366, 369, 371, 374, 376, 378, 381, 383, 385
    dw 387, 389, 391, 393, 395, 397, 399, 401, 403, 404, 406, 408, 409, 411, 413, 414

promo_chars: db 0, 0, 'n', 'b', 'r', 'q'
fen_chars:   db "?PNBRQK??pnbrqk"
startpos_fen: db "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1", 0
hexdigits:   db "0123456789abcdef"

rng_state: dq 0x2545F4914F6CDD1D

; ---- UCI strings ----
str_uci:        db "uci", 0
str_isready:    db "isready", 0
str_ucinewgame: db "ucinewgame", 0
str_position:   db "position", 0
str_startpos:   db "startpos", 0
str_fen:        db "fen", 0
str_moves:      db "moves", 0
str_go:         db "go", 0
str_stop:       db "stop", 0
str_quit:       db "quit", 0
str_ponderhit:  db "ponderhit", 0
str_setoption:  db "setoption", 0
str_depth:      db "depth", 0
str_movetime:   db "movetime", 0
str_wtime:      db "wtime", 0
str_btime:      db "btime", 0
str_winc:       db "winc", 0
str_binc:       db "binc", 0
str_movestogo:  db "movestogo", 0
str_infinite:   db "infinite", 0
str_nodes:      db "nodes", 0
str_perft:      db "perft", 0
str_d:          db "d", 0
str_eval:       db "eval", 0
str_hashcheck:  db "hashcheck", 0
str_bookname:   db "book.bin", 0

r_idname:   db "id name Kusanagi v2.0", 10, 0
r_idauthor: db "id author Tonmoy KS", 10, 0
r_uciok:    db "uciok", 10, 0
r_readyok:  db "readyok", 10, 0
r_bestmove: db "bestmove ", 0
r_info:     db "info depth ", 0
r_score_cp: db " score cp ", 0
r_score_mt: db " score mate ", 0
r_nodes:    db " nodes ", 0
r_nps:      db " nps ", 0
r_time:     db " time ", 0
r_pv:       db " pv", 0
r_nullmove: db "0000", 0
r_hashbad:  db "HASH MISMATCH", 10, 0
r_nodesrch: db "Nodes searched: ", 0
r_key:      db "Key: ", 0
r_evalcp:   db "eval cp ", 0
r_board_hdr: db "  +-----------------+", 10, 0
r_board_ftr: db "    a b c d e f g h", 10, 0

section .bss

; ---- position ----
board:      resb 128
stm:        resd 1
castle:     resd 1
ep:         resd 1
halfmove:   resd 1
hply:       resd 1
hash:       resq 1
kingsq:     resd 2
castle_mask: resb 128
piece_list:  resb 64         ; [color*32 + slot] = square, 0xFF = empty (slots 16..31 stay 0xFF sentinels)
piece_count: resd 2
piece_index: resb 128        ; square -> slot in its colour's list
undo:       resb 16*UNDO_ENTRIES
zob:        resq 2073

; ---- evaluation scratch ----
ev_cnt:     resd 20
ev_wmin:    resd 10
ev_bmax:    resd 10
ev_bish:    resd 2
ev_pawns:   resd 1

; ---- search state ----
moves:      resb 2*MOVES_BYTES
quiets:     resd 128*64
killers:    resd 128*2
history:    resd 16*128
countermoves: resd 16*128
curmove:    resd 128
badcaps:    resd 128*128
excluded:   resd 128
chstack:    resd 132            ; chstack[ply+2] = (piece<<6 | sq64) of the move made at ply
ch1:        resb 1024*1024*2    ; 1-ply continuation history [prev(10b)][cur(10b)] int16
ch2:        resb 1024*1024*2    ; 2-ply continuation history
evalstack:  resd 128
pv_table:   resd 128*128
pv_len:     resd 128
lmr_table:  resb 64*64
tt:         resb TT_ENTRIES*16

nodes:        resq 1
node_limit:   resq 1
start_time:   resq 1
soft_limit:   resq 1
hard_limit:   resq 1
stop:         resd 1
tt_age:       resd 1
quitflag:     resd 1
can_stop:     resd 1
poll_enabled: resd 1
max_depth:    resd 1
best_move:    resd 1
best_score:   resd 1
id_alpha:     resd 1
id_beta:      resd 1
go_infinite:  resd 1
dbg_hashcheck: resd 1

; ---- opening book ----
book:       resb BOOK_BYTES
book_size:  resq 1

; ---- I/O ----
outbuf:     resb OUTBUF_SIZE
outlen:     resq 1
inbuf:      resb INBUF_SIZE
in_len:     resq 1
in_pos:     resq 1
line:       resb LINE_MAX
pending:    resb LINE_MAX
pending_flag: resd 1
fenbuf:     resb 128
tok_ptr:    resq 1
pollfd:     resq 1

section .text
global _start

; ============================================================================
; Time
; ============================================================================
; now_ms() -> rax : monotonic milliseconds
now_ms:
    sub rsp, 16
    mov eax, SYS_CLOCK_GETTIME
    mov edi, 1                        ; CLOCK_MONOTONIC
    mov rsi, rsp
    syscall
    mov rax, [rsp+8]                  ; nanoseconds
    xor edx, edx
    mov ecx, 1000000
    div rcx                           ; rax = ms part
    mov rcx, [rsp]                    ; seconds
    imul rcx, rcx, 1000
    add rax, rcx
    add rsp, 16
    ret

; ============================================================================
; Output (buffered)
; ============================================================================
flush:
    mov rdx, [outlen]
    test rdx, rdx
    jz .done
    mov eax, SYS_WRITE
    mov edi, 1
    lea rsi, [outbuf]
    syscall
    mov qword [outlen], 0
.done:
    ret

; out_char(dil)
out_char:
    mov rax, [outlen]
    mov [outbuf+rax], dil
    inc rax
    mov [outlen], rax
    cmp rax, OUTBUF_SIZE-16
    jb .ok
    call flush
.ok:
    ret

; out_str(rdi = zero terminated string)
out_str:
    push rbx
    mov rbx, rdi
.loop:
    movzx edi, byte [rbx]
    test edi, edi
    jz .done
    call out_char
    inc rbx
    jmp .loop
.done:
    pop rbx
    ret

; out_num(rdi = signed 64 bit)
out_num:
    push rbx
    push r12
    sub rsp, 32
    mov r12, rdi
    mov rax, rdi
    test rax, rax
    jns .abs
    neg rax
.abs:
    lea rbx, [rsp+32]
    mov ecx, 10
.dig:
    xor edx, edx
    div rcx
    add dl, '0'
    dec rbx
    mov [rbx], dl
    test rax, rax
    jnz .dig
    test r12, r12
    jns .print
    mov edi, '-'
    call out_char
.print:
    lea rax, [rsp+32]
    cmp rbx, rax
    jae .done
    movzx edi, byte [rbx]
    call out_char
    inc rbx
    jmp .print
.done:
    add rsp, 32
    pop r12
    pop rbx
    ret

; out_hex(rdi = 64 bit) prints 16 hex digits
out_hex:
    push rbx
    push r12
    mov r12, rdi
    mov ebx, 60
.loop:
    mov rax, r12
    mov ecx, ebx
    shr rax, cl
    and eax, 15
    movzx edi, byte [hexdigits+rax]
    call out_char
    sub ebx, 4
    jns .loop
    pop r12
    pop rbx
    ret

; out_sq(edi = 0x88 square)
out_sq:
    push rbx
    mov ebx, edi
    and edi, 7
    add edi, 'a'
    call out_char
    mov edi, ebx
    shr edi, 4
    and edi, 7
    add edi, '1'
    call out_char
    pop rbx
    ret

; out_move(edi = move)  e.g. e2e4, e7e8q ; 0 prints 0000
out_move:
    push rbx
    mov ebx, edi
    test ebx, ebx
    jnz .real
    lea rdi, [r_nullmove]
    call out_str
    jmp .done
.real:
    movzx edi, bl
    call out_sq
    mov edi, ebx
    shr edi, 8
    and edi, 0xFF
    call out_sq
    mov eax, ebx
    shr eax, 16
    and eax, 15
    jz .done
    movzx edi, byte [promo_chars+rax]
    call out_char
.done:
    pop rbx
    ret

; ============================================================================
; Input (buffered line reader + tokenizer)
; ============================================================================
; read_line() -> eax = 1 (line in `line`), 0 on EOF
read_line:
    push rbx
.retry:
    mov rbx, [in_pos]
    mov rcx, [in_len]
.scan:
    cmp rbx, rcx
    jae .more
    cmp byte [inbuf+rbx], 10
    je .found
    inc rbx
    jmp .scan
.found:
    mov rsi, [in_pos]
    mov rcx, rbx
    sub rcx, rsi                      ; length of line
    cmp rcx, LINE_MAX-2
    jbe .lenok
    mov rcx, LINE_MAX-2
.lenok:
    lea rsi, [inbuf+rsi]
    lea rdi, [line]
    mov rdx, rcx
    rep movsb
    mov byte [rdi], 0
    test rdx, rdx
    jz .nocr
    cmp byte [rdi-1], 13
    jne .nocr
    mov byte [rdi-1], 0
.nocr:
    lea rax, [rbx+1]
    mov [in_pos], rax
    mov eax, 1
    pop rbx
    ret
.more:
    mov rsi, [in_pos]
    mov rbx, [in_len]
    sub rbx, rsi                      ; rbx = bytes remaining
    test rsi, rsi
    jz .nocompact
    lea rsi, [inbuf+rsi]
    lea rdi, [inbuf]
    mov rcx, rbx
    rep movsb
.nocompact:
    mov qword [in_pos], 0
    mov [in_len], rbx
    cmp rbx, INBUF_SIZE-2
    jb .read
    mov qword [in_len], 0             ; overlong garbage: drop it
    xor ebx, ebx
.read:
    mov edx, INBUF_SIZE
    sub rdx, rbx
    lea rsi, [inbuf+rbx]
    xor edi, edi
    mov eax, SYS_READ
    syscall
    test rax, rax
    jle .eof
    add [in_len], rax
    jmp .retry
.eof:
    mov rcx, [in_len]
    test rcx, rcx
    jz .ret0
    mov byte [inbuf+rcx], 10          ; unterminated last line
    inc qword [in_len]
    jmp .retry
.ret0:
    xor eax, eax
    pop rbx
    ret

; streq(rdi, rsi) -> eax = 1 if equal
streq:
.loop:
    movzx eax, byte [rdi]
    movzx ecx, byte [rsi]
    cmp eax, ecx
    jne .no
    test eax, eax
    jz .yes
    inc rdi
    inc rsi
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; next_token() -> rax = pointer to next whitespace separated token (NUL-terminated in place) or 0
next_token:
    mov rax, [tok_ptr]
.skip:
    movzx ecx, byte [rax]
    cmp ecx, ' '
    je .sp
    cmp ecx, 9
    je .sp
    jmp .chk
.sp:
    inc rax
    jmp .skip
.chk:
    test ecx, ecx
    jnz .tok
    mov [tok_ptr], rax
    xor eax, eax
    ret
.tok:
    mov rdx, rax
.scan:
    movzx ecx, byte [rdx]
    test ecx, ecx
    jz .end
    cmp ecx, ' '
    je .endsp
    cmp ecx, 9
    je .endsp
    inc rdx
    jmp .scan
.endsp:
    mov byte [rdx], 0
    inc rdx
.end:
    mov [tok_ptr], rdx
    ret

; parse_int(rdi = string) -> rax
parse_int:
    xor eax, eax
.loop:
    movzx ecx, byte [rdi]
    sub ecx, '0'
    cmp ecx, 9
    ja .done
    imul rax, rax, 10
    add rax, rcx
    inc rdi
    jmp .loop
.done:
    ret

; ============================================================================
; Zobrist hashing
; ============================================================================
; rand64() -> rax   (splitmix64)
rand64:
    mov rax, [rng_state]
    mov rcx, 0x9E3779B97F4A7C15
    add rax, rcx
    mov [rng_state], rax
    mov rcx, rax
    shr rcx, 30
    xor rax, rcx
    mov rcx, 0xBF58476D1CE4E5B9
    imul rax, rcx
    mov rcx, rax
    shr rcx, 27
    xor rax, rcx
    mov rcx, 0x94D049BB133111EB
    imul rax, rcx
    mov rcx, rax
    shr rcx, 31
    xor rax, rcx
    ret

init_zobrist:
    lea rdi, [zob]
    mov r8d, 2073
.loop:
    call rand64
    mov [rdi], rax
    add rdi, 8
    dec r8d
    jnz .loop
    ret

; compute_hash(): recompute [hash] from scratch
compute_hash:
    xor edx, edx
    xor esi, esi
.sq:
    test sil, 0x88
    jnz .skip
    movzx eax, byte [board+rsi]
    test eax, eax
    jz .skip
    shl eax, 7
    add eax, esi
    xor rdx, [zob+rax*8]
.skip:
    inc esi
    cmp esi, 128
    jb .sq
    cmp dword [stm], 0
    je .white
    xor rdx, [zob+ZOB_SIDE]
.white:
    mov eax, [castle]
    xor rdx, [zob+ZOB_CASTLE+rax*8]
    mov eax, [ep]
    cmp eax, -1
    je .noep
    and eax, 7
    xor rdx, [zob+ZOB_EP+rax*8]
.noep:
    mov [hash], rdx
    ret

; ============================================================================
; One-time table initialisation
; ============================================================================
init_tables:
    ; castle rights mask per square
    lea rdi, [castle_mask]
    mov ecx, 128
    mov al, 15
    rep stosb
    mov byte [castle_mask+0x00], 13
    mov byte [castle_mask+0x07], 14
    mov byte [castle_mask+0x04], 12
    mov byte [castle_mask+0x70], 7
    mov byte [castle_mask+0x77], 11
    mov byte [castle_mask+0x74], 3
    ; LMR table: round(ln(d)*ln(m)/2.25)
    xor esi, esi
.d:
    xor edi, edi
.m:
    movzx eax, word [ln_table+rsi*2]
    movzx ecx, word [ln_table+rdi*2]
    imul eax, ecx
    add eax, 11250
    xor edx, edx
    mov ecx, 22500
    div ecx
    mov ecx, esi
    shl ecx, 6
    add ecx, edi
    mov [lmr_table+rcx], al
    inc edi
    cmp edi, 64
    jb .m
    inc esi
    cmp esi, 64
    jb .d
    call init_zobrist
    ret

; ============================================================================
; attacked(edi = square, esi = attacker colour 0/8) -> eax = 1 if attacked
; clobbers rax rcx rdx r8-r11
; ============================================================================
attacked:
    test esi, esi
    jnz .bpawn
    lea eax, [rdi-15]
    test al, 0x88
    jnz .w2
    cmp byte [board+rax], W_PAWN
    je .yes
.w2:
    lea eax, [rdi-17]
    test al, 0x88
    jnz .knights
    cmp byte [board+rax], W_PAWN
    je .yes
    jmp .knights
.bpawn:
    lea eax, [rdi+15]
    test al, 0x88
    jnz .b2
    cmp byte [board+rax], B_PAWN
    je .yes
.b2:
    lea eax, [rdi+17]
    test al, 0x88
    jnz .knights
    cmp byte [board+rax], B_PAWN
    je .yes
.knights:
    mov r8d, esi                      ; attacker colour
    mov r10d, esi
    or r10d, W_KNIGHT                 ; knight code
    xor ecx, ecx
.kn:
    movsx edx, byte [knight_dirs+rcx]
    lea eax, [rdi+rdx]
    test al, 0x88
    jnz .kn_next
    cmp byte [board+rax], r10b
    je .yes
.kn_next:
    inc ecx
    cmp ecx, 8
    jb .kn
    ; sliders
    xor ecx, ecx
.sl_dir:
    movsx edx, byte [king_dirs+rcx]
    mov r11d, edi
.sl_walk:
    add r11d, edx
    test r11b, 0x88
    jnz .sl_next
    movzx eax, byte [board+r11]
    test eax, eax
    jz .sl_walk
    mov r10d, eax
    and r10d, 8
    cmp r10d, r8d
    jne .sl_next
    and eax, 7
    cmp eax, W_QUEEN
    je .yes
    cmp ecx, 4
    jae .bish
    cmp eax, W_ROOK
    je .yes
    jmp .sl_next
.bish:
    cmp eax, W_BISHOP
    je .yes
.sl_next:
    inc ecx
    cmp ecx, 8
    jb .sl_dir
    ; king
    mov r10d, r8d
    or r10d, W_KING
    xor ecx, ecx
.kg:
    movsx edx, byte [king_dirs+rcx]
    lea eax, [rdi+rdx]
    test al, 0x88
    jnz .kg_next
    cmp byte [board+rax], r10b
    je .yes
.kg_next:
    inc ecx
    cmp ecx, 8
    jb .kg
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; in_check() -> eax : is the side to move in check?
in_check:
    mov eax, [stm]
    shr eax, 3
    mov edi, [kingsq+rax*4]
    mov esi, [stm]
    xor esi, 8
    jmp attacked

; ============================================================================
; Move generation
; gen_moves(rdi = output pointer, esi = mode 0 all / 1 tactical) -> rax = end pointer
; Pseudo-legal; legality is verified by make_move.
; ============================================================================
gen_moves:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    mov rbx, rdi
    mov r14d, esi
    mov r15d, [stm]
    lea rbp, [piece_list]
    mov eax, r15d
    shl eax, 2
    add rbp, rax
.sqloop:
    movzx r12d, byte [rbp]
    cmp r12b, 0xFF
    je .finish
    movzx r13d, byte [board+r12]
    mov eax, r13d
    and eax, 7
    cmp eax, 1
    je .pawn
    cmp eax, W_KNIGHT
    je .knight
    cmp eax, W_BISHOP
    je .bishop
    cmp eax, W_ROOK
    je .rook
    cmp eax, W_QUEEN
    je .queen
    ; king
    lea r8, [king_dirs]
    mov r9d, 8
    xor r10d, r10d
    jmp .steps
.knight:
    lea r8, [knight_dirs]
    mov r9d, 8
    xor r10d, r10d
    jmp .steps
.bishop:
    lea r8, [king_dirs+4]
    mov r9d, 4
    mov r10d, 1
    jmp .steps
.rook:
    lea r8, [king_dirs]
    mov r9d, 4
    mov r10d, 1
    jmp .steps
.queen:
    lea r8, [king_dirs]
    mov r9d, 8
    mov r10d, 1
.steps:
    xor ecx, ecx
.dir:
    movsx edx, byte [r8+rcx]
    mov esi, r12d
.walk:
    add esi, edx
    test sil, 0x88
    jnz .dnext
    movzx eax, byte [board+rsi]
    test eax, eax
    jnz .occ
    cmp r14d, 1
    je .chk_slide
    mov eax, esi
    shl eax, 8
    or eax, r12d
    mov [rbx], eax
    add rbx, 4
.chk_slide:
    test r10d, r10d
    jnz .walk
    jmp .dnext
.occ:
    and eax, 8
    cmp eax, r15d
    je .dnext
    cmp r14d, 2
    je .dnext
    mov eax, esi
    shl eax, 8
    or eax, r12d
    or eax, F_CAP
    mov [rbx], eax
    add rbx, 4
.dnext:
    inc ecx
    cmp ecx, r9d
    jb .dir
    ; castling (king only, quiet mode only)
    mov eax, r13d
    and eax, 7
    cmp eax, W_KING
    jne .nextsq
    cmp r14d, 1
    je .nextsq
    test r15d, r15d
    jnz .castle_black
    cmp r12d, 0x04
    jne .nextsq
    mov eax, [castle]
    test eax, 1
    jz .wq
    cmp byte [board+5], 0
    jne .wq
    cmp byte [board+6], 0
    jne .wq
    mov edi, 0x04
    mov esi, 8
    call attacked
    test eax, eax
    jnz .wq
    mov edi, 0x05
    mov esi, 8
    call attacked
    test eax, eax
    jnz .wq
    mov dword [rbx], 0x04 | (0x06<<8) | F_CASTLE
    add rbx, 4
.wq:
    mov eax, [castle]
    test eax, 2
    jz .nextsq
    cmp byte [board+3], 0
    jne .nextsq
    cmp byte [board+2], 0
    jne .nextsq
    cmp byte [board+1], 0
    jne .nextsq
    mov edi, 0x04
    mov esi, 8
    call attacked
    test eax, eax
    jnz .nextsq
    mov edi, 0x03
    mov esi, 8
    call attacked
    test eax, eax
    jnz .nextsq
    mov dword [rbx], 0x04 | (0x02<<8) | F_CASTLE
    add rbx, 4
    jmp .nextsq
.castle_black:
    cmp r12d, 0x74
    jne .nextsq
    mov eax, [castle]
    test eax, 4
    jz .bq
    cmp byte [board+0x75], 0
    jne .bq
    cmp byte [board+0x76], 0
    jne .bq
    mov edi, 0x74
    xor esi, esi
    call attacked
    test eax, eax
    jnz .bq
    mov edi, 0x75
    xor esi, esi
    call attacked
    test eax, eax
    jnz .bq
    mov dword [rbx], 0x74 | (0x76<<8) | F_CASTLE
    add rbx, 4
.bq:
    mov eax, [castle]
    test eax, 8
    jz .nextsq
    cmp byte [board+0x73], 0
    jne .nextsq
    cmp byte [board+0x72], 0
    jne .nextsq
    cmp byte [board+0x71], 0
    jne .nextsq
    mov edi, 0x74
    xor esi, esi
    call attacked
    test eax, eax
    jnz .nextsq
    mov edi, 0x73
    xor esi, esi
    call attacked
    test eax, eax
    jnz .nextsq
    mov dword [rbx], 0x74 | (0x72<<8) | F_CASTLE
    add rbx, 4
    jmp .nextsq

; ---- pawns: r8 = push direction, r9 = start rank base, r10 = promotion rank base
.pawn:
    mov r8d, 16
    mov r9d, 0x10
    mov r10d, 0x70
    test r15d, r15d
    jz .pw_set
    mov r8d, -16
    mov r9d, 0x60
    xor r10d, r10d
.pw_set:
    lea esi, [r12+r8]                 ; single push target
    movzx eax, byte [board+rsi]
    test eax, eax
    jnz .pw_caps
    mov eax, esi
    and eax, 0xF0
    cmp eax, r10d
    je .pw_promo_push
    cmp r14d, 1
    je .pw_caps                       ; tactical mode: no quiet pushes
    mov eax, esi
    shl eax, 8
    or eax, r12d
    mov [rbx], eax
    add rbx, 4
    mov eax, r12d
    and eax, 0xF0
    cmp eax, r9d
    jne .pw_caps
    lea edx, [rsi+r8]
    movzx eax, byte [board+rdx]
    test eax, eax
    jnz .pw_caps
    mov eax, edx
    shl eax, 8
    or eax, r12d
    or eax, F_DP
    mov [rbx], eax
    add rbx, 4
    jmp .pw_caps
.pw_promo_push:
    cmp r14d, 2
    je .pw_caps
    mov edx, esi
    shl edx, 8
    or edx, r12d
    call .emit_promos
.pw_caps:
    cmp r14d, 2
    je .nextsq
    xor ecx, ecx
.pw_cap_loop:
    lea esi, [r12+r8]
    lea esi, [rsi+rcx*2-1]            ; diagonal: dir-1 (ecx=0) or dir+1 (ecx=1)
    test sil, 0x88
    jnz .pw_cap_next
    movzx eax, byte [board+rsi]
    test eax, eax
    jz .pw_ep
    and eax, 8
    cmp eax, r15d
    je .pw_cap_next
    mov edx, esi
    shl edx, 8
    or edx, r12d
    or edx, F_CAP
    mov eax, esi
    and eax, 0xF0
    cmp eax, r10d
    je .pw_cap_promo
    mov [rbx], edx
    add rbx, 4
    jmp .pw_cap_next
.pw_cap_promo:
    call .emit_promos
    jmp .pw_cap_next
.pw_ep:
    cmp esi, [ep]
    jne .pw_cap_next
    mov edx, esi
    shl edx, 8
    or edx, r12d
    or edx, F_CAP | F_EP
    mov [rbx], edx
    add rbx, 4
.pw_cap_next:
    inc ecx
    cmp ecx, 2
    jb .pw_cap_loop

.nextsq:
    inc rbp
    jmp .sqloop
.finish:
    mov rax, rbx
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edx = base move; appends Q R B N promotions (uses eax, rbx)
.emit_promos:
    mov eax, edx
    or eax, PROMO_Q
    mov [rbx], eax
    mov eax, edx
    or eax, PROMO_R
    mov [rbx+4], eax
    mov eax, edx
    or eax, PROMO_B
    mov [rbx+8], eax
    mov eax, edx
    or eax, PROMO_N
    mov [rbx+12], eax
    add rbx, 16
    ret

; ---- piece-list helpers (clobber rax rcx rdx r10 r11) ----
build_piece_lists:
    lea rdi, [piece_list]
    mov ecx, 64
    mov al, 0xFF
    rep stosb
    mov dword [piece_count], 0
    mov dword [piece_count+4], 0
    xor r10d, r10d
.l:
    test r10b, 0x88
    jnz .n
    movzx eax, byte [board+r10]
    test eax, eax
    jz .n
    shr eax, 3
    and eax, 1
    mov esi, eax
    mov edi, r10d
    call pl_add
.n:
    inc r10d
    cmp r10d, 128
    jb .l
    ret
; pl_move(edi = from, esi = to, edx = colour 0/1)
pl_move:
    movzx eax, byte [piece_index+rdi]
    mov ecx, edx
    shl ecx, 5
    add ecx, eax
    mov [piece_list+rcx], sil
    mov [piece_index+rsi], al
    ret
; pl_remove(edi = square, esi = colour): swap-remove
pl_remove:
    movzx eax, byte [piece_index+rdi]
    mov edx, [piece_count+rsi*4]
    dec edx
    mov [piece_count+rsi*4], edx
    mov ecx, esi
    shl ecx, 5
    lea r10, [piece_list+rcx]
    movzx r11d, byte [r10+rdx]
    mov [r10+rax], r11b
    mov [piece_index+r11], al
    mov byte [r10+rdx], 0xFF
    ret
; pl_add(edi = square, esi = colour)
pl_add:
    mov edx, [piece_count+rsi*4]
    mov ecx, esi
    shl ecx, 5
    add ecx, edx
    mov [piece_list+rcx], dil
    mov [piece_index+rdi], dl
    inc edx
    mov [piece_count+rsi*4], edx
    ret

; ============================================================================
; make_move(edi = move) -> eax = 1 if legal (move made), 0 if illegal (position unchanged)
; ============================================================================
make_move:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    mov ebx, edi
    movzx r12d, bl                    ; from
    mov r13d, ebx
    shr r13d, 8
    and r13d, 0xFF                    ; to
    mov eax, [hply]
    shl eax, 4
    lea rbp, [undo+rax]               ; undo record
    mov r9, [hash]
    mov [rbp], r9
    mov [rbp+8], ebx
    movzx r14d, byte [board+r12]      ; moving piece
    movzx r15d, byte [board+r13]      ; captured piece (0 if none)
    test ebx, F_EP
    jz .not_ep
    mov eax, r13d
    cmp dword [stm], 0
    jne .ep_b
    sub eax, 16
    jmp .ep_do
.ep_b:
    add eax, 16
.ep_do:
    movzx r15d, byte [board+rax]      ; the captured pawn
    mov byte [board+rax], 0
    mov ecx, r15d
    shl ecx, 7
    add ecx, eax
    xor r9, [zob+rcx*8]
    mov edi, eax
    mov esi, [stm]
    xor esi, 8
    shr esi, 3
    call pl_remove
    jmp .cap_saved
.not_ep:
    test r15d, r15d
    jz .cap_saved
    mov ecx, r15d
    shl ecx, 7
    add ecx, r13d
    xor r9, [zob+rcx*8]
    mov edi, r13d
    mov esi, [stm]
    xor esi, 8
    shr esi, 3
    call pl_remove
.cap_saved:
    mov [rbp+12], r15b
    mov eax, [castle]
    mov [rbp+13], al
    mov eax, [ep]
    mov [rbp+14], al
    mov eax, [halfmove]
    cmp eax, 255
    jbe .hm_ok
    mov eax, 255
.hm_ok:
    mov [rbp+15], al
    ; clear old ep from hash
    mov eax, [ep]
    cmp eax, -1
    je .noep_hash
    and eax, 7
    xor r9, [zob+ZOB_EP+rax*8]
.noep_hash:
    mov dword [ep], -1
    mov eax, [castle]
    xor r9, [zob+ZOB_CASTLE+rax*8]
    ; lift the piece
    mov ecx, r14d
    shl ecx, 7
    add ecx, r12d
    xor r9, [zob+rcx*8]
    mov byte [board+r12], 0
    mov edi, r12d
    mov esi, r13d
    mov edx, r14d
    shr edx, 3
    call pl_move
    ; place (maybe promoted) piece
    mov eax, r14d
    mov ecx, ebx
    shr ecx, 16
    and ecx, 15
    jz .nopromo
    mov eax, r14d
    and eax, 8
    or eax, ecx
.nopromo:
    mov [board+r13], al
    mov ecx, eax
    shl ecx, 7
    add ecx, r13d
    xor r9, [zob+rcx*8]
    ; castling: move the rook
    test ebx, F_CASTLE
    jz .no_castle
    cmp r13d, 0x06
    je .c_wk
    cmp r13d, 0x02
    je .c_wq
    cmp r13d, 0x76
    je .c_bk
    mov esi, 0x70
    mov edi, 0x73
    mov edx, B_ROOK
    jmp .c_do
.c_wk:
    mov esi, 0x07
    mov edi, 0x05
    mov edx, W_ROOK
    jmp .c_do
.c_wq:
    mov esi, 0x00
    mov edi, 0x03
    mov edx, W_ROOK
    jmp .c_do
.c_bk:
    mov esi, 0x77
    mov edi, 0x75
    mov edx, B_ROOK
.c_do:
    mov byte [board+rsi], 0
    mov [board+rdi], dl
    push rdx
    push rsi
    push rdi
    xchg edi, esi
    shr edx, 3
    call pl_move
    pop rdi
    pop rsi
    pop rdx
    mov ecx, edx
    shl ecx, 7
    add ecx, esi
    xor r9, [zob+rcx*8]
    mov ecx, edx
    shl ecx, 7
    add ecx, edi
    xor r9, [zob+rcx*8]
.no_castle:
    ; king square
    mov eax, r14d
    and eax, 7
    cmp eax, W_KING
    jne .nk
    mov eax, r14d
    shr eax, 3
    mov [kingsq+rax*4], r13d
.nk:
    ; castling rights
    movzx eax, byte [castle_mask+r12]
    movzx ecx, byte [castle_mask+r13]
    and eax, ecx
    and [castle], eax
    mov eax, [castle]
    xor r9, [zob+ZOB_CASTLE+rax*8]
    ; double push -> ep square
    test ebx, F_DP
    jz .no_dp
    lea eax, [r12+r13]
    shr eax, 1
    mov [ep], eax
    and eax, 7
    xor r9, [zob+ZOB_EP+rax*8]
.no_dp:
    ; halfmove clock
    mov eax, [halfmove]
    inc eax
    mov ecx, r14d
    and ecx, 7
    cmp ecx, W_PAWN
    je .reset_half
    test r15d, r15d
    jnz .reset_half
    jmp .half_set
.reset_half:
    xor eax, eax
.half_set:
    mov [halfmove], eax
    ; side to move
    xor dword [stm], 8
    xor r9, [zob+ZOB_SIDE]
    mov [hash], r9
    inc dword [hply]
    ; legality: mover's king must not be attacked
    mov eax, r14d
    and eax, 8
    mov ecx, eax
    shr ecx, 3
    mov edi, [kingsq+rcx*4]
    xor eax, 8
    mov esi, eax
    call attacked
    test eax, eax
    jnz .illegal
    mov eax, 1
    jmp .done
.illegal:
    call unmake_move
    xor eax, eax
.done:
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; unmake_move(): undo the last make_move
unmake_move:
    push rbx
    push r12
    push r13
    push r14
    dec dword [hply]
    mov eax, [hply]
    shl eax, 4
    lea rsi, [undo+rax]
    mov rax, [rsi]
    mov [hash], rax
    mov ebx, [rsi+8]
    movzx eax, byte [rsi+13]
    mov [castle], eax
    movsx eax, byte [rsi+14]
    mov [ep], eax
    movzx eax, byte [rsi+15]
    mov [halfmove], eax
    movzx r14d, byte [rsi+12]         ; captured piece
    xor dword [stm], 8                ; stm is now the mover again
    movzx r12d, bl                    ; from
    mov r13d, ebx
    shr r13d, 8
    and r13d, 0xFF                    ; to
    movzx eax, byte [board+r13]
    mov ecx, ebx
    shr ecx, 16
    and ecx, 15
    jz .nopromo
    mov eax, [stm]
    or eax, W_PAWN
.nopromo:
    mov [board+r12], al
    mov edx, eax
    and edx, 7
    cmp edx, W_KING
    jne .nk
    mov edx, eax
    shr edx, 3
    mov [kingsq+rdx*4], r12d
.nk:
    mov edi, r13d
    mov esi, r12d
    mov edx, [stm]
    shr edx, 3
    call pl_move
    test ebx, F_EP
    jnz .ep
    mov [board+r13], r14b
    test r14d, r14d
    jz .castle
    mov edi, r13d
    mov esi, [stm]
    xor esi, 8
    shr esi, 3
    call pl_add
    jmp .castle
.ep:
    mov byte [board+r13], 0
    mov edx, r13d
    cmp dword [stm], 0
    jne .epb
    sub edx, 16
    jmp .epset
.epb:
    add edx, 16
.epset:
    mov [board+rdx], r14b
    mov edi, edx
    mov esi, [stm]
    xor esi, 8
    shr esi, 3
    call pl_add
.castle:
    test ebx, F_CASTLE
    jz .done
    cmp r13d, 0x06
    je .u_wk
    cmp r13d, 0x02
    je .u_wq
    cmp r13d, 0x76
    je .u_bk
    mov esi, 0x73
    mov edi, 0x70
    mov edx, B_ROOK
    jmp .u_do
.u_wk:
    mov esi, 0x05
    mov edi, 0x07
    mov edx, W_ROOK
    jmp .u_do
.u_wq:
    mov esi, 0x03
    mov edi, 0x00
    mov edx, W_ROOK
    jmp .u_do
.u_bk:
    mov esi, 0x75
    mov edi, 0x77
    mov edx, B_ROOK
.u_do:
    mov byte [board+rsi], 0
    mov [board+rdi], dl
    xchg edi, esi
    shr edx, 3
    call pl_move
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; make_null(): pass the move
make_null:
    mov eax, [hply]
    shl eax, 4
    lea rsi, [undo+rax]
    mov rdx, [hash]
    mov [rsi], rdx
    mov dword [rsi+8], 0
    mov byte [rsi+12], 0
    mov eax, [castle]
    mov [rsi+13], al
    mov eax, [ep]
    mov [rsi+14], al
    mov eax, [halfmove]
    cmp eax, 255
    jbe .hm
    mov eax, 255
.hm:
    mov [rsi+15], al
    mov eax, [ep]
    cmp eax, -1
    je .noep
    and eax, 7
    xor rdx, [zob+ZOB_EP+rax*8]
.noep:
    mov dword [ep], -1
    xor rdx, [zob+ZOB_SIDE]
    mov [hash], rdx
    xor dword [stm], 8
    inc dword [halfmove]
    inc dword [hply]
    ret

unmake_null:
    dec dword [hply]
    mov eax, [hply]
    shl eax, 4
    lea rsi, [undo+rax]
    mov rax, [rsi]
    mov [hash], rax
    movsx eax, byte [rsi+14]
    mov [ep], eax
    movzx eax, byte [rsi+15]
    mov [halfmove], eax
    xor dword [stm], 8
    ret

; is_repetition() -> eax = 1 if the current position occurred before (within the halfmove window)
is_repetition:
    mov ecx, [hply]
    mov eax, ecx
    sub eax, [halfmove]
    jns .ok
    xor eax, eax
.ok:
    mov r8d, eax                      ; lowest record index worth checking
    sub ecx, 2
    mov rsi, [hash]
.loop:
    cmp ecx, r8d
    jl .no
    mov eax, ecx
    shl eax, 4
    cmp [undo+rax], rsi
    je .yes
    sub ecx, 2
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; ============================================================================
; Static exchange evaluation
; ============================================================================
; see_lva(edi = square, esi = colour) -> eax = square of least valuable attacker, or -1
; clobbers rax rcx rdx rsi r8-r11
see_lva:
    mov r8d, esi
    test esi, esi
    jnz .bp
    lea eax, [rdi-15]
    test al, 0x88
    jnz .w2
    cmp byte [board+rax], W_PAWN
    je .ret
.w2:
    lea eax, [rdi-17]
    test al, 0x88
    jnz .kn
    cmp byte [board+rax], W_PAWN
    je .ret
    jmp .kn
.bp:
    lea eax, [rdi+15]
    test al, 0x88
    jnz .b2
    cmp byte [board+rax], B_PAWN
    je .ret
.b2:
    lea eax, [rdi+17]
    test al, 0x88
    jnz .kn
    cmp byte [board+rax], B_PAWN
    je .ret
.kn:
    mov r10d, r8d
    or r10d, W_KNIGHT
    xor ecx, ecx
.kn_l:
    movsx edx, byte [knight_dirs+rcx]
    lea eax, [rdi+rdx]
    test al, 0x88
    jnz .kn_n
    cmp byte [board+rax], r10b
    je .ret
.kn_n:
    inc ecx
    cmp ecx, 8
    jb .kn_l
    mov r9d, 99                       ; best slider type so far
    xor ecx, ecx
.sl_dir:
    movsx edx, byte [king_dirs+rcx]
    mov r11d, edi
.sl_walk:
    add r11d, edx
    test r11b, 0x88
    jnz .sl_next
    movzx eax, byte [board+r11]
    test eax, eax
    jz .sl_walk
    mov esi, eax
    and esi, 8
    cmp esi, r8d
    jne .sl_next
    and eax, 7
    cmp eax, W_QUEEN
    je .cand
    cmp ecx, 4
    jae .bish
    cmp eax, W_ROOK
    je .cand
    jmp .sl_next
.bish:
    cmp eax, W_BISHOP
    jne .sl_next
.cand:
    cmp eax, r9d
    jae .sl_next
    mov r9d, eax
    mov r10d, r11d
.sl_next:
    inc ecx
    cmp ecx, 8
    jb .sl_dir
    cmp r9d, 99
    je .king
    mov eax, r10d
    ret
.king:
    mov r10d, r8d
    or r10d, W_KING
    xor ecx, ecx
.kg:
    movsx edx, byte [king_dirs+rcx]
    lea eax, [rdi+rdx]
    test al, 0x88
    jnz .kg_n
    cmp byte [board+rax], r10b
    je .ret
.kg_n:
    inc ecx
    cmp ecx, 8
    jb .kg
    mov eax, -1
.ret:
    ret

; see(edi = move) -> eax = static exchange value for the mover (centipawns)
see:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 256
    mov ebx, edi
    movzx r12d, bl                    ; from
    mov r13d, ebx
    shr r13d, 8
    and r13d, 0xFF                    ; to
    movzx r14d, byte [board+r12]      ; moving piece
    movzx eax, byte [board+r13]
    and eax, 7
    movzx eax, word [piece_val+rax*2]
    test ebx, F_EP
    jz .nep
    mov eax, 100
.nep:
    mov ecx, r14d
    and ecx, 7
    movzx r15d, word [piece_val+rcx*2]   ; value of the piece now on `to`
    mov edx, ebx
    shr edx, 16
    and edx, 15
    jz .nopromo
    movzx ecx, word [piece_val+rdx*2]
    add eax, ecx
    sub eax, 100
    mov r15d, ecx
.nopromo:
    mov [rsp], eax                    ; gain[0]
    mov byte [board+r12], 0           ; lift the attacker
    mov ebx, r14d
    and ebx, 8
    xor ebx, 8                        ; side that recaptures next
    xor ebp, ebp                      ; d
.loop:
    inc ebp
    mov eax, r15d
    sub eax, [rsp+rbp*4-4]
    mov [rsp+rbp*4], eax              ; speculative gain[d]
    cmp ebp, 30
    jae .end
    mov edi, r13d
    mov esi, ebx
    call see_lva
    cmp eax, -1
    je .end
    movzx ecx, byte [board+rax]
    mov byte [board+rax], 0
    mov esi, ecx
    shl esi, 8
    or esi, eax
    mov [rsp+128+rbp*4-4], esi        ; remember removed piece
    and ecx, 7
    movzx r15d, word [piece_val+rcx*2]
    xor ebx, 8
    jmp .loop
.end:
    mov ecx, ebp
    dec ecx                           ; number of removed pieces
.rest:
    test ecx, ecx
    jz .rest_done
    dec ecx
    mov esi, [rsp+128+rcx*4]
    mov eax, esi
    and eax, 0xFF
    shr esi, 8
    mov [board+rax], sil
    jmp .rest
.rest_done:
    mov [board+r12], r14b
    dec ebp
.res:
    test ebp, ebp
    jz .res_done
    mov eax, [rsp+rbp*4-4]
    neg eax
    mov ecx, [rsp+rbp*4]
    cmp eax, ecx
    jge .keep
    mov eax, ecx
.keep:
    neg eax
    mov [rsp+rbp*4-4], eax
    dec ebp
    jmp .res
.res_done:
    mov eax, [rsp]
    add rsp, 256
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================================
; Static evaluation: tapered material + PST, pawn structure, bishop pair,
; rooks on open files / 7th, king shield.  Returns centipawns for side to move.
; ============================================================================
evaluate:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    lea rdi, [ev_cnt]
    mov ecx, 20
    xor eax, eax
    rep stosd
    lea rdi, [ev_wmin]
    mov ecx, 10
    mov eax, 8
    rep stosd
    lea rdi, [ev_bmax]
    mov ecx, 10
    xor eax, eax
    rep stosd
    mov dword [ev_bish], 0
    mov dword [ev_bish+4], 0
    mov dword [ev_pawns], 0
    sub rsp, 16
    xor r12d, r12d                    ; mg
    xor r13d, r13d                    ; eg
    xor r14d, r14d                    ; phase
    mov dword [rsp], 0
.p1:
    mov eax, [rsp]
    movzx r15d, byte [piece_list+rax]
    test r15b, 0x88
    jnz .p1n
    movzx ebx, byte [board+r15]
    mov ebp, ebx
    and ebp, 7                        ; type
    mov ecx, ebx
    and ecx, 8                        ; colour
    mov edx, r15d
    shr edx, 4
    shl edx, 3
    mov eax, r15d
    and eax, 7
    add edx, eax                      ; r*8+f
    test ecx, ecx
    jnz .blk
    xor edx, 56
.blk:
    lea eax, [rbp-1]
    shl eax, 6
    add eax, edx
    movsx esi, byte [pst_all+rax]
    movzx edi, word [mat_val+rbp*2]
    add esi, edi                      ; mg value
    mov r8d, esi                      ; eg value
    cmp ebp, W_KING
    jne .noking
    movsx r8d, byte [pst_all+384+rdx]
.noking:
    test ecx, ecx
    jnz .sub
    add r12d, esi
    add r13d, r8d
    jmp .acc_done
.sub:
    sub r12d, esi
    sub r13d, r8d
.acc_done:
    movzx eax, byte [phase_w+rbp]
    add r14d, eax
    cmp ebp, W_BISHOP
    jne .nb
    mov eax, ecx
    shr eax, 3
    inc dword [ev_bish+rax*4]
.nb:
    cmp ebp, W_PAWN
    jne .p1n
    inc dword [ev_pawns]
    mov esi, r15d
    and esi, 7
    inc esi                           ; file index 1..8
    mov eax, ecx
    shr eax, 3
    imul eax, eax, 10
    add eax, esi
    inc dword [ev_cnt+rax*4]
    mov edi, r15d
    shr edi, 4                        ; rank
    test ecx, ecx
    jnz .bpawn
    cmp edi, [ev_wmin+rsi*4]
    jge .p1n
    mov [ev_wmin+rsi*4], edi
    jmp .p1n
.bpawn:
    cmp edi, [ev_bmax+rsi*4]
    jle .p1n
    mov [ev_bmax+rsi*4], edi
.p1n:
    inc dword [rsp]
    cmp dword [rsp], 16
    jne .p1c
    mov dword [rsp], 32
.p1c:
    cmp dword [rsp], 48
    jb .p1
    ; bare kings / lone minor piece: dead draw
    cmp dword [ev_pawns], 0
    jne .p2setup
    cmp r14d, 1
    jg .p2setup
    xor eax, eax
    jmp .out
.p2setup:
    cmp dword [ev_bish], 2
    jl .bp_b
    add r12d, 30
    add r13d, 50
.bp_b:
    cmp dword [ev_bish+4], 2
    jl .p2go
    sub r12d, 30
    sub r13d, 50
.p2go:
    mov dword [rsp], 0
.p2:
    mov eax, [rsp]
    movzx r15d, byte [piece_list+rax]
    test r15b, 0x88
    jnz .p2n
    movzx ebx, byte [board+r15]
    mov ebp, ebx
    and ebp, 7
    mov ecx, ebx
    and ecx, 8
    cmp ebp, W_PAWN
    je .p2pawn
    cmp ebp, W_ROOK
    je .p2rook
    jmp .p2n
.p2pawn:
    mov esi, r15d
    and esi, 7
    inc esi                           ; file index
    mov eax, ecx
    shr eax, 3
    imul edx, eax, 10                 ; colour block offset
    lea r8d, [rdx+rsi]                ; own count index
    xor r9d, r9d
    xor r10d, r10d
    cmp dword [ev_cnt+r8*4], 1
    jle .nodbl
    sub r9d, 8
    sub r10d, 12
.nodbl:
    cmp dword [ev_cnt+r8*4-4], 0
    jne .notiso
    cmp dword [ev_cnt+r8*4+4], 0
    jne .notiso
    sub r9d, 12
    sub r10d, 18
.notiso:
    mov edi, r15d
    shr edi, 4                        ; rank
    test ecx, ecx
    jnz .bpass
    cmp [ev_bmax+rsi*4-4], edi
    jg .notpass
    cmp [ev_bmax+rsi*4], edi
    jg .notpass
    cmp [ev_bmax+rsi*4+4], edi
    jg .notpass
    movzx eax, byte [passed_bonus+rdi]
    jmp .addpass
.bpass:
    cmp [ev_wmin+rsi*4-4], edi
    jl .notpass
    cmp [ev_wmin+rsi*4], edi
    jl .notpass
    cmp [ev_wmin+rsi*4+4], edi
    jl .notpass
    mov eax, 7
    sub eax, edi
    movzx eax, byte [passed_bonus+rax]
.addpass:
    add r9d, eax
    lea edx, [rax+rax*2]
    shr edx, 1
    add r10d, edx
.notpass:
    test ecx, ecx
    jz .pw_add
    sub r12d, r9d
    sub r13d, r10d
    jmp .p2n
.pw_add:
    add r12d, r9d
    add r13d, r10d
    jmp .p2n
.p2rook:
    mov esi, r15d
    and esi, 7
    inc esi
    mov eax, ecx
    shr eax, 3
    imul edx, eax, 10                 ; own colour block
    mov r8d, 10
    sub r8d, edx
    add r8d, esi                      ; enemy count index
    add edx, esi                      ; own count index
    xor r9d, r9d
    xor r10d, r10d
    cmp dword [ev_cnt+rdx*4], 0
    jne .r7
    cmp dword [ev_cnt+r8*4], 0
    jne .rsemi
    add r9d, 20
    add r10d, 10
    jmp .r7
.rsemi:
    add r9d, 10
    add r10d, 5
.r7:
    mov edi, r15d
    shr edi, 4
    test ecx, ecx
    jnz .r7b
    cmp edi, 6
    jne .rapply
    add r9d, 20
    add r10d, 20
    jmp .rapply
.r7b:
    cmp edi, 1
    jne .rapply
    add r9d, 20
    add r10d, 20
.rapply:
    test ecx, ecx
    jz .r_add
    sub r12d, r9d
    sub r13d, r10d
    jmp .p2n
.r_add:
    add r12d, r9d
    add r13d, r10d
.p2n:
    inc dword [rsp]
    cmp dword [rsp], 16
    jne .p2c
    mov dword [rsp], 32
.p2c:
    cmp dword [rsp], 48
    jb .p2
    ; king shield (middlegame only)
    mov r15d, [kingsq]
    mov r8d, 16
    mov r9d, W_PAWN
    xor r10d, r10d
    mov r11d, 10
    call .ks
    add r12d, eax
    mov r15d, [kingsq+4]
    mov r8d, -16
    mov r9d, B_PAWN
    mov r10d, 10
    xor r11d, r11d
    call .ks
    sub r12d, eax
    ; taper
    cmp r14d, 24
    jle .phok
    mov r14d, 24
.phok:
    mov eax, r12d
    imul eax, r14d
    mov ecx, 24
    sub ecx, r14d
    imul ecx, r13d
    add eax, ecx
    cdq
    mov ecx, 24
    idiv ecx
    cmp dword [stm], 0
    je .white
    neg eax
.white:
    add eax, 10                       ; tempo
.out:
    add rsp, 16
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; king shield helper: r15 = king sq, r8 = pawn direction, r9 = own pawn code,
; r10 = own count block, r11 = enemy count block -> eax
.ks:
    xor eax, eax
    mov ecx, -1
.ks_l:
    lea edx, [r15+r8]
    add edx, ecx
    test dl, 0x88
    jnz .ks_next
    cmp byte [board+rdx], r9b
    jne .ks_nopawn
    add eax, 10
    jmp .ks_next
.ks_nopawn:
    mov esi, edx
    and esi, 7
    inc esi
    lea edi, [r10+rsi]
    cmp dword [ev_cnt+rdi*4], 0
    jne .ks_next
    lea edi, [r11+rsi]
    cmp dword [ev_cnt+rdi*4], 0
    jne .ks_semi
    sub eax, 20
    jmp .ks_next
.ks_semi:
    sub eax, 10
.ks_next:
    inc ecx
    cmp ecx, 2
    jl .ks_l
    ret

; has_npm() -> eax = 1 if the side to move has a knight, bishop, rook or queen
has_npm:
    mov edx, [stm]
    lea rsi, [piece_list]
    shl edx, 2
    add rsi, rdx
.l:
    movzx ecx, byte [rsi]
    cmp cl, 0xFF
    je .none
    movzx eax, byte [board+rcx]
    and eax, 7
    cmp eax, W_KNIGHT
    jb .n
    cmp eax, W_KING
    je .n
    mov eax, 1
    ret
.n:
    inc rsi
    jmp .l
.none:
    xor eax, eax
    ret

; ============================================================================
; Move ordering
; ============================================================================
PROMO_MASK equ 0xF0000

; score_moves(rdi = start, rsi = end, edx = ply, ecx = tt move)
score_moves:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    mov r15d, ecx
    xor ebp, ebp                      ; counter move for this node
    test r14d, r14d
    jz .next
    mov eax, [curmove+r14*4-4]
    test eax, eax
    jz .next
    shr eax, 8
    and eax, 0xFF
    movzx ecx, byte [board+rax]
    shl ecx, 7
    add ecx, eax
    mov ebp, [countermoves+rcx*4]
.next:
    cmp r12, r13
    jae .done
    mov ebx, [r12]
    cmp ebx, r15d
    jne .nott
    mov eax, 2000000
    jmp .store
.nott:
    mov ecx, ebx
    shr ecx, 16
    and ecx, 15
    jz .nopromo
    cmp ecx, 5
    jne .underpromo
    mov eax, 1900000
    jmp .store
.underpromo:
    mov eax, 20000
    jmp .store
.nopromo:
    test ebx, F_CAP
    jz .quiet
    mov ecx, ebx
    shr ecx, 8
    and ecx, 0xFF
    movzx ecx, byte [board+rcx]
    and ecx, 7
    test ebx, F_EP
    jz .vic
    mov ecx, 1
.vic:
    movzx edx, bl
    movzx edx, byte [board+rdx]
    and edx, 7
    shl ecx, 4
    sub ecx, edx
    lea eax, [rcx+1000000]
    jmp .store
.badcap:
    lea eax, [rax-200000]
    jmp .store
.quiet:
    mov eax, r14d
    shl eax, 1
    cmp ebx, [killers+rax*4]
    jne .k2
    mov eax, 900000
    jmp .store
.k2:
    cmp ebx, [killers+rax*4+4]
    jne .cm
    mov eax, 800000
    jmp .store
.cm:
    cmp ebx, ebp
    jne .hist
    mov eax, 700000
    jmp .store
.hist:
    movzx ecx, bl
    movzx ecx, byte [board+rcx]
    shl ecx, 7
    mov eax, ebx
    shr eax, 8
    and eax, 0xFF
    add ecx, eax
    mov eax, [history+rcx*4]
.store:
    mov [r12+SCORE_OFF], eax
    add r12, 4
    jmp .next
.done:
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; pick_move(rdi = ptr to current slot, rsi = end) -> eax = best remaining move, swapped into [rdi]
pick_move:
    mov rax, rdi
    mov ecx, [rdi+SCORE_OFF]
    lea rdx, [rdi+4]
.l:
    cmp rdx, rsi
    jae .d
    mov r8d, [rdx+SCORE_OFF]
    cmp r8d, ecx
    jle .n
    mov ecx, r8d
    mov rax, rdx
.n:
    add rdx, 4
    jmp .l
.d:
    mov r8d, [rax]
    mov r9d, [rdi]
    mov [rax], r9d
    mov [rdi], r8d
    mov r8d, [rax+SCORE_OFF]
    mov r9d, [rdi+SCORE_OFF]
    mov [rax+SCORE_OFF], r9d
    mov [rdi+SCORE_OFF], r8d
    mov eax, [rdi]
    ret


; ----------------------------------------------------------------------------
; is_pseudo_legal(edi = move) -> eax = 1 if the move is a pseudo-legal, exactly-encoded
; move in the current position (castling is never accepted here; the generator finds it).
; Clobbers rax rcx rdx rsi rdi r8-r11.
; ----------------------------------------------------------------------------
is_pseudo_legal:
    mov r8d, edi
    movzx ecx, dil
    mov edx, r8d
    shr edx, 8
    and edx, 0xFF
    test r8d, F_CASTLE
    jnz .no
    test cl, 0x88
    jnz .no
    test dl, 0x88
    jnz .no
    movzx esi, byte [board+rcx]
    test esi, esi
    jz .no
    mov eax, esi
    and eax, 8
    cmp eax, [stm]
    jne .no
    movzx r9d, byte [board+rdx]
    test r9d, r9d
    jz .empty
    mov eax, r9d
    and eax, 8
    cmp eax, [stm]
    je .no
    test r8d, F_CAP
    jz .no
    test r8d, F_EP
    jnz .no
    jmp .geom
.empty:
    test r8d, F_CAP
    jz .geom
    test r8d, F_EP
    jz .no
.geom:
    mov eax, esi
    and eax, 7
    cmp eax, W_PAWN
    je .pawn
    test r8d, 0xF0000 | F_EP | F_DP
    jnz .no
    cmp eax, W_KNIGHT
    je .knight
    cmp eax, W_KING
    je .king
    cmp eax, W_BISHOP
    je .bishop
    xor r10d, r10d                    ; rook / queen start
    mov r11d, 4
    cmp eax, W_ROOK
    je .slide
    mov r11d, 8
    jmp .slide
.bishop:
    mov r10d, 4
    mov r11d, 8
.slide:
    movsx edi, byte [king_dirs+r10]
    mov eax, ecx
.walk:
    add eax, edi
    test al, 0x88
    jnz .snext
    cmp al, dl
    je .yes
    cmp byte [board+rax], 0
    je .walk
.snext:
    inc r10d
    cmp r10d, r11d
    jb .slide
    jmp .no
.knight:
    lea r10, [knight_dirs]
    jmp .step
.king:
    lea r10, [king_dirs]
.step:
    xor edi, edi
.stl:
    movsx eax, byte [r10+rdi]
    add eax, ecx
    cmp al, dl
    je .yes
    inc edi
    cmp edi, 8
    jb .stl
    jmp .no
.pawn:
    mov r10d, 16
    mov r11d, 0x70
    mov edi, 0x10
    cmp dword [stm], 0
    je .pset
    mov r10d, -16
    xor r11d, r11d
    mov edi, 0x60
.pset:
    test r8d, F_CAP
    jnz .pcap
    test r8d, F_EP
    jnz .no
    lea eax, [rcx+r10]
    cmp al, dl
    jne .pdouble
    test r9d, r9d
    jnz .no
    test r8d, F_DP
    jnz .no
    jmp .pchk
.pdouble:
    test r8d, F_DP
    jz .no
    test r9d, r9d
    jnz .no
    mov eax, ecx
    and eax, 0xF0
    cmp eax, edi
    jne .no
    lea eax, [rcx+r10]
    cmp byte [board+rax], 0
    jne .no
    add eax, r10d
    cmp al, dl
    jne .no
    test r8d, 0xF0000
    jnz .no
    jmp .yes
.pcap:
    test r8d, F_DP
    jnz .no
    lea eax, [rcx+r10-1]
    cmp al, dl
    je .pcok
    lea eax, [rcx+r10+1]
    cmp al, dl
    jne .no
.pcok:
    test r8d, F_EP
    jz .pchk
    cmp edx, [ep]
    jne .no
    test r8d, 0xF0000
    jnz .no
    jmp .yes
.pchk:
    mov eax, edx
    and eax, 0xF0
    cmp eax, r11d
    jne .nopromo
    mov eax, r8d
    shr eax, 16
    and eax, 15
    sub eax, 2
    cmp eax, 3
    ja .no
    jmp .yes
.nopromo:
    test r8d, 0xF0000
    jnz .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; score_caps(rdi = start, rsi = end): MVV-LVA, no SEE (SEE is run lazily by next_move)
score_caps:
.l:
    cmp rdi, rsi
    jae .d
    mov eax, [rdi]
    mov ecx, eax
    shr ecx, 16
    and ecx, 15
    jz .np
    mov edx, 1900000
    cmp ecx, 5
    je .st
    mov edx, 100000
    jmp .st
.np:
    mov ecx, eax
    shr ecx, 8
    and ecx, 0xFF
    movzx ecx, byte [board+rcx]
    and ecx, 7
    test eax, F_EP
    jz .vic
    mov ecx, 1
.vic:
    movzx edx, al
    movzx edx, byte [board+rdx]
    and edx, 7
    shl ecx, 4
    sub ecx, edx
    lea edx, [rcx+1000000]
.st:
    mov [rdi+SCORE_OFF], edx
    add rdi, 4
    jmp .l
.d:
    ret

; score_quiets(rdi = start, rsi = end, edx = ply): history + 1-ply + 2-ply continuation history
score_quiets:
    mov r8d, [chstack+rdx*4+4]        ; previous move (ply-1)
    shl r8d, 10
    mov r9d, [chstack+rdx*4]          ; move two plies ago
    shl r9d, 10
.l:
    cmp rdi, rsi
    jae .d
    mov eax, [rdi]
    movzx ecx, al
    movzx ecx, byte [board+rcx]
    mov r10d, ecx
    shl ecx, 7
    shl r10d, 6                       ; piece<<6
    shr eax, 8
    and eax, 0xFF
    add ecx, eax
    mov r11d, eax
    shr r11d, 4
    shl r11d, 3
    and eax, 7
    add r11d, eax
    add r10d, r11d                    ; cur index
    mov eax, [history+rcx*4]
    lea ecx, [r8+r10]
    movsx ecx, word [ch1+rcx*2]
    add eax, ecx
    lea ecx, [r9+r10]
    movsx ecx, word [ch2+rcx*2]
    add eax, ecx
    mov [rdi+SCORE_OFF], eax
    add rdi, 4
    jmp .l
.d:
    ret

; chist_add(rdi = int16 ptr, esi = bonus): gravity update, clobbers eax r10 r11
chist_add:
    movsx eax, word [rdi]
    mov r10d, esi
    test r10d, r10d
    jns .a
    neg r10d
.a:
    imul r10d, eax
    sar r10d, 14
    mov r11d, esi
    sub r11d, r10d
    add eax, r11d
    mov [rdi], ax
    ret

; chist_update(edi = move, esi = bonus, edx = ply): update both continuation tables (position before the move)
chist_update:
    movzx eax, dil
    movzx eax, byte [board+rax]
    shl eax, 6
    shr edi, 8
    and edi, 0xFF
    mov ecx, edi
    shr ecx, 4
    shl ecx, 3
    and edi, 7
    add ecx, edi
    add eax, ecx
    mov r8d, eax                      ; cur index
    mov eax, [chstack+rdx*4+4]
    test eax, eax
    jz .p2
    shl eax, 10
    add eax, r8d
    lea rdi, [ch1+rax*2]
    mov r9d, edx
    call chist_add
    mov edx, r9d
.p2:
    mov eax, [chstack+rdx*4]
    test eax, eax
    jz .d
    shl eax, 10
    add eax, r8d
    lea rdi, [ch2+rax*2]
    call chist_add
.d:
    ret

; val_quiet(edi = candidate, rbx = search frame) -> eax = candidate if a usable untried quiet, else 0
val_quiet:
    test edi, edi
    jz .no
    cmp edi, [rbx-144]
    je .no
    cmp edi, [rbx-148]
    je .no
    test edi, F_CAP | 0xF0000
    jnz .no
    mov r13d, edi
    call is_pseudo_legal
    test eax, eax
    jz .no
    mov eax, r13d
    ret
.no:
    xor eax, eax
    ret

; ----------------------------------------------------------------------------
; next_move(rdi = search frame pointer (rbp of search)) -> eax = next move or 0
; Frame fields: -16 ply, -24 tt move, -96 start, -104 end, -112 cur, -120 stage,
; -124 killer1, -128 killer2, -132 counter, -136 #bad caps, -140 bad idx,
; -144 tt move actually tried (0 if not), -148 excluded move
; Stages: 0 TT, 1 gen caps, 2 good caps (lazy SEE), 3 K1, 4 K2, 5 counter, 6 gen quiets,
;         7 quiets, 8 bad caps, 9 done, 10 evasions (all moves pre-scored by the caller)
; ----------------------------------------------------------------------------
next_move:
    push rbx
    push r12
    push r13
    mov rbx, rdi
.dispatch:
    mov eax, [rbx-120]
    test eax, eax
    jz .tt
    cmp eax, 1
    je .capgen
    cmp eax, 2
    je .caps
    cmp eax, 3
    je .k1
    cmp eax, 4
    je .k2
    cmp eax, 5
    je .cm
    cmp eax, 6
    je .qgen
    cmp eax, 7
    je .quiets
    cmp eax, 8
    je .bad
    cmp eax, 10
    je .evas
    xor eax, eax
    jmp .ret
.tt:
    mov dword [rbx-120], 1
    mov edi, [rbx-24]
    test edi, edi
    jz .dispatch
    cmp edi, [rbx-148]
    je .dispatch
    call is_pseudo_legal
    test eax, eax
    jz .dispatch
    mov eax, [rbx-24]
    mov [rbx-144], eax
    jmp .ret
.capgen:
    mov dword [rbx-120], 2
    mov eax, [rbx-16]
    shl eax, 10
    lea rdi, [moves+rax]
    mov [rbx-96], rdi
    mov [rbx-112], rdi
    mov esi, 1
    call gen_moves
    mov [rbx-104], rax
    mov rdi, [rbx-112]
    mov rsi, rax
    call score_caps
    mov dword [rbx-136], 0
    mov dword [rbx-140], 0
    jmp .dispatch
.caps:
    mov rdi, [rbx-112]
    mov rsi, [rbx-104]
    cmp rdi, rsi
    jae .caps_end
    call pick_move
    add qword [rbx-112], 4
    mov r12d, eax
    cmp eax, [rbx-144]
    je .caps
    cmp eax, [rbx-148]
    je .caps
    test eax, 0xF0000
    jnz .ret
    mov ecx, eax
    shr ecx, 8
    and ecx, 0xFF
    movzx ecx, byte [board+rcx]
    and ecx, 7
    test eax, F_EP
    jz .nep
    mov ecx, 1
.nep:
    movzx edx, al
    movzx edx, byte [board+rdx]
    and edx, 7
    movzx ecx, word [piece_val+rcx*2]
    movzx edx, word [piece_val+rdx*2]
    cmp ecx, edx
    jge .ret                          ; victim >= attacker: cannot lose material
    mov edi, r12d
    call see
    test eax, eax
    jns .goodcap
    mov eax, [rbx-16]
    shl eax, 7
    add eax, [rbx-136]
    mov [badcaps+rax*4], r12d
    inc dword [rbx-136]
    jmp .caps
.goodcap:
    mov eax, r12d
    jmp .ret
.caps_end:
    mov dword [rbx-120], 3
    jmp .dispatch
.k1:
    mov dword [rbx-120], 4
    mov edi, [rbx-124]
    call val_quiet
    mov [rbx-124], eax
    test eax, eax
    jz .dispatch
    jmp .ret
.k2:
    mov dword [rbx-120], 5
    mov edi, [rbx-128]
    cmp edi, [rbx-124]
    jne .k2v
    xor edi, edi
.k2v:
    call val_quiet
    mov [rbx-128], eax
    test eax, eax
    jz .dispatch
    jmp .ret
.cm:
    mov dword [rbx-120], 6
    mov edi, [rbx-132]
    cmp edi, [rbx-124]
    je .cm0
    cmp edi, [rbx-128]
    jne .cmv
.cm0:
    xor edi, edi
.cmv:
    call val_quiet
    mov [rbx-132], eax
    test eax, eax
    jz .dispatch
    jmp .ret
.qgen:
    mov dword [rbx-120], 7
    mov eax, [rbx-16]
    shl eax, 10
    lea rdi, [moves+rax]
    mov [rbx-96], rdi
    mov [rbx-112], rdi
    mov esi, 2
    call gen_moves
    mov [rbx-104], rax
    mov rdi, [rbx-112]
    mov rsi, rax
    mov edx, [rbx-16]
    call score_quiets
    jmp .dispatch
.quiets:
    mov rdi, [rbx-112]
    mov rsi, [rbx-104]
    cmp rdi, rsi
    jae .q_end
    call pick_move
    add qword [rbx-112], 4
    cmp eax, [rbx-144]
    je .quiets
    cmp eax, [rbx-124]
    je .quiets
    cmp eax, [rbx-128]
    je .quiets
    cmp eax, [rbx-132]
    je .quiets
    cmp eax, [rbx-148]
    je .quiets
    jmp .ret
.q_end:
    mov dword [rbx-120], 8
    jmp .dispatch
.bad:
    mov eax, [rbx-140]
    cmp eax, [rbx-136]
    jae .bad_end
    inc dword [rbx-140]
    mov ecx, [rbx-16]
    shl ecx, 7
    add ecx, eax
    mov eax, [badcaps+rcx*4]
    cmp eax, [rbx-148]
    je .bad
    jmp .ret
.bad_end:
    mov dword [rbx-120], 9
    xor eax, eax
    jmp .ret
.evas:
    mov rdi, [rbx-112]
    mov rsi, [rbx-104]
    cmp rdi, rsi
    jae .ev_end
    call pick_move
    add qword [rbx-112], 4
    cmp eax, [rbx-148]
    je .evas
    jmp .ret
.ev_end:
    mov dword [rbx-120], 9
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; hist_add(eax = index, edx = bonus): history gravity update
hist_add:
    mov r9d, [history+rax*4]
    mov r10d, edx
    test r10d, r10d
    jns .a
    neg r10d
.a:
    imul r10d, r9d
    sar r10d, 14
    mov r11d, edx
    sub r11d, r10d
    add r9d, r11d
    mov [history+rax*4], r9d
    ret

; update_quiet_stats(edi = cutoff move, esi = depth, edx = ply, rcx = quiet list, r8d = count)
update_quiet_stats:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    mov ebx, edi
    mov r12d, esi
    mov r13d, edx
    mov r14, rcx
    mov r15d, r8d
    mov ebp, r12d
    imul ebp, ebp
    cmp ebp, 1500
    jle .b
    mov ebp, 1500
.b:
    mov eax, r13d
    shl eax, 1
    cmp ebx, [killers+rax*4]
    je .k_done
    mov ecx, [killers+rax*4]
    mov [killers+rax*4+4], ecx
    mov [killers+rax*4], ebx
.k_done:
    test r13d, r13d
    jz .no_cm
    mov eax, [curmove+r13*4-4]
    test eax, eax
    jz .no_cm
    shr eax, 8
    and eax, 0xFF
    movzx ecx, byte [board+rax]
    shl ecx, 7
    add ecx, eax
    mov [countermoves+rcx*4], ebx
.no_cm:
    movzx eax, bl
    movzx eax, byte [board+rax]
    shl eax, 7
    mov ecx, ebx
    shr ecx, 8
    and ecx, 0xFF
    add eax, ecx
    mov edx, ebp
    call hist_add
    mov edi, ebx
    mov esi, ebp
    mov edx, r13d
    call chist_update
    xor r12d, r12d
.m:
    cmp r12d, r15d
    jge .done
    mov ebx, [r14+r12*4]
    movzx eax, bl
    movzx eax, byte [board+rax]
    shl eax, 7
    mov ecx, ebx
    shr ecx, 8
    and ecx, 0xFF
    add eax, ecx
    mov edx, ebp
    neg edx
    call hist_add
    mov edi, ebx
    mov esi, ebp
    neg esi
    mov edx, r13d
    call chist_update
    inc r12d
    jmp .m
.done:
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; update_pv(edi = ply, esi = move): triangular PV table
update_pv:
    mov eax, edi
    shl eax, 9
    lea r8, [pv_table+rax]
    mov [r8+rdi*4], esi
    lea ecx, [rdi+1]
    mov r9d, [pv_len+rcx*4]
    mov eax, ecx
    shl eax, 9
    lea r10, [pv_table+rax]
.copy:
    cmp ecx, r9d
    jge .done
    mov eax, [r10+rcx*4]
    mov [r8+rcx*4], eax
    inc ecx
    jmp .copy
.done:
    lea eax, [rdi+1]
    cmp r9d, eax
    jge .ok
    mov r9d, eax
.ok:
    mov [pv_len+rdi*4], r9d
    ret

; tt_store(edi = move, esi = score, edx = depth, ecx = flag)
tt_store:
    mov rax, [hash]
    mov r9d, eax
    and r9d, TT_CMASK
    shl r9, 5
    lea r9, [tt+r9]
    cmp [r9], rax
    je .match
    lea r10, [r9+16]
    cmp [r10], rax
    jne .nomatch
    mov r9, r10
.match:
    test edi, edi
    jnz .have_move
    mov edi, [r9+8]
.have_move:
    cmp ecx, TT_EXACT
    je .write
    movzx r10d, byte [r9+14]
    lea r11d, [rdx+3]
    cmp r11d, r10d
    jl .ret
    jmp .write
.nomatch:
    movzx r10d, byte [r9+15]          ; slot 0 = depth-preferred: replace if stale or not shallower
    shr r10d, 2
    cmp r10d, [tt_age]
    jne .write
    movzx r10d, byte [r9+14]
    cmp edx, r10d
    jge .write
    add r9, 16                        ; slot 1 = always-replace
.write:
    mov [r9], rax
    mov [r9+8], edi
    mov [r9+12], si
    mov [r9+14], dl
    mov r10d, [tt_age]
    shl r10d, 2
    or r10d, ecx
    mov [r9+15], r10b
.ret:
    ret

; ============================================================================
; Stop / time / input polling
; ============================================================================
check_stop:
    cmp dword [can_stop], 0
    je .ret
    mov rax, [hard_limit]
    test rax, rax
    jz .nodl
    call now_ms
    sub rax, [start_time]
    cmp rax, [hard_limit]
    jl .nodl
    mov dword [stop], 1
    ret
.nodl:
    mov rax, [node_limit]
    test rax, rax
    jz .poll
    cmp [nodes], rax
    jb .poll
    mov dword [stop], 1
    ret
.poll:
    cmp dword [poll_enabled], 0
    je .ret
    call poll_stdin
.ret:
    ret

; poll_stdin(): look for stop / quit / isready while searching
poll_stdin:
    cmp dword [pending_flag], 0
    jne .ret
    mov rax, [in_pos]
    cmp rax, [in_len]
    jb .have
    mov dword [pollfd], 0
    mov dword [pollfd+4], 1           ; events = POLLIN, revents = 0
    mov eax, SYS_POLL
    lea rdi, [pollfd]
    mov esi, 1
    xor edx, edx
    syscall
    test eax, eax
    jle .ret
.have:
    call read_line
    test eax, eax
    jnz .got
    mov dword [stop], 1               ; EOF: stdin closed
    mov dword [quitflag], 1
    ret
.got:
    lea rdi, [line]
    lea rsi, [str_stop]
    call streq
    test eax, eax
    jz .notstop
    mov dword [stop], 1
    ret
.notstop:
    lea rdi, [line]
    lea rsi, [str_quit]
    call streq
    test eax, eax
    jz .notquit
    mov dword [stop], 1
    mov dword [quitflag], 1
    ret
.notquit:
    lea rdi, [line]
    lea rsi, [str_isready]
    call streq
    test eax, eax
    jz .notready
    lea rdi, [r_readyok]
    call out_str
    call flush
    ret
.notready:
    lea rdi, [line]
    lea rsi, [str_ponderhit]
    call streq
    test eax, eax
    jnz .ret
    lea rsi, [line]                   ; anything else: keep it for the main loop
    lea rdi, [pending]
    mov ecx, LINE_MAX
    rep movsb
    mov dword [pending_flag], 1
.ret:
    ret

; ============================================================================
; Quiescence search: qsearch(edi = alpha, esi = beta, edx = ply)
; ============================================================================
%define q_alpha dword [rbp-4]
%define q_beta  dword [rbp-8]
%define q_ply   dword [rbp-12]
%define q_best  dword [rbp-16]
%define q_stand dword [rbp-20]
%define q_inchk dword [rbp-24]
%define q_legal dword [rbp-28]
%define q_move  dword [rbp-32]
%define q_score dword [rbp-36]
%define q_cur   qword [rbp-48]
%define q_end   qword [rbp-56]

qsearch:
    push rbp
    mov rbp, rsp
    sub rsp, 64
    mov q_alpha, edi
    mov q_beta, esi
    mov q_ply, edx
    inc qword [nodes]
    mov rax, [nodes]
    test eax, 2047
    jnz .nochk
    call check_stop
.nochk:
    cmp dword [stop], 0
    jne .ret0
    mov eax, q_ply
    cmp eax, MAX_PLY-1
    jge .max_ply
    call in_check
    mov q_inchk, eax
    test eax, eax
    jnz .evasion
    call evaluate
    mov q_stand, eax
    mov q_best, eax
    cmp eax, q_beta
    jge .ret_eax
    cmp eax, q_alpha
    jle .gen_tac
    mov q_alpha, eax
.gen_tac:
    mov esi, 1
    jmp .gen
.evasion:
    mov q_best, -INF
    mov q_stand, -INF
    xor esi, esi
.gen:
    mov eax, q_ply
    shl eax, 10
    lea rdi, [moves+rax]
    mov q_cur, rdi
    call gen_moves
    mov q_end, rax
    mov rdi, q_cur
    mov rsi, rax
    mov edx, q_ply
    xor ecx, ecx
    call score_moves
    mov q_legal, 0
.loop:
    mov rdi, q_cur
    mov rsi, q_end
    cmp rdi, rsi
    jae .done
    call pick_move
    mov q_move, eax
    add q_cur, 4
    cmp q_inchk, 0
    jne .domove
    test eax, PROMO_MASK
    jnz .domove
    mov ecx, eax
    shr ecx, 8
    and ecx, 0xFF
    movzx ecx, byte [board+rcx]
    and ecx, 7
    test eax, F_EP
    jz .nep
    mov ecx, 1
.nep:
    movzx ecx, word [piece_val+rcx*2]
    add ecx, q_stand
    add ecx, 200
    cmp ecx, q_alpha
    jle .loop                         ; delta pruning
    mov edi, q_move
    call see
    test eax, eax
    js .loop                          ; losing capture
.domove:
    mov edi, q_move
    call make_move
    test eax, eax
    jz .loop
    inc q_legal
    mov edi, q_beta
    neg edi
    mov esi, q_alpha
    neg esi
    mov edx, q_ply
    inc edx
    call qsearch
    neg eax
    mov q_score, eax
    call unmake_move
    cmp dword [stop], 0
    jne .ret0
    mov eax, q_score
    cmp eax, q_best
    jle .loop
    mov q_best, eax
    cmp eax, q_alpha
    jle .loop
    mov q_alpha, eax
    cmp eax, q_beta
    jl .loop
.done:
    cmp q_inchk, 0
    je .ret_best
    cmp q_legal, 0
    jne .ret_best
    mov eax, q_ply
    sub eax, MATE
    jmp .ret_eax
.ret_best:
    mov eax, q_best
.ret_eax:
    leave
    ret
.ret0:
    xor eax, eax
    leave
    ret
.max_ply:
    call evaluate
    leave
    ret

; ============================================================================
; Main alpha-beta search
; search(edi = depth, esi = alpha, edx = beta, ecx = ply, r8d = no-null flag)
; Techniques: PVS, TT cutoffs, mate-distance pruning, check extensions, razoring,
; reverse futility, null move, IIR, SEE pruning, late move pruning, futility pruning,
; LMR, killers, countermoves, history with gravity/malus, repetition + 50-move draws.
; ============================================================================
%define s_depth    dword [rbp-4]
%define s_alpha    dword [rbp-8]
%define s_beta     dword [rbp-12]
%define s_ply      dword [rbp-16]
%define s_nonull   dword [rbp-20]
%define s_ttmove   dword [rbp-24]
%define s_best     dword [rbp-28]
%define s_bestmv   dword [rbp-32]
%define s_alpha0   dword [rbp-36]
%define s_incheck  dword [rbp-40]
%define s_eval     dword [rbp-44]
%define s_pv       dword [rbp-48]
%define s_improv   dword [rbp-52]
%define s_legal    dword [rbp-56]
%define s_nquiet   dword [rbp-60]
%define s_move     dword [rbp-64]
%define s_isq      dword [rbp-68]
%define s_gcheck   dword [rbp-72]
%define s_score    dword [rbp-76]
%define s_newdepth dword [rbp-80]
%define s_red      dword [rbp-84]
%define s_start    qword [rbp-96]
%define s_end      qword [rbp-104]
%define s_cur      qword [rbp-112]

search:
    push rbp
    mov rbp, rsp
    sub rsp, 192
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov s_depth, edi
    mov s_alpha, esi
    mov s_beta, edx
    mov s_ply, ecx
    mov s_nonull, r8d
    mov s_bestmv, 0
    mov s_ttmove, 0
    mov eax, [excluded+rcx*4]
    mov [rbp-148], eax
    mov dword [excluded+rcx*4], 0
    mov dword [rbp-152], 0
    mov dword [rbp-156], 0
    mov dword [rbp-160], 0
    mov dword [rbp-164], 0
    mov [pv_len+rcx*4], ecx
    inc qword [nodes]
    mov rax, [nodes]
    test eax, 2047
    jnz .nochk
    call check_stop
.nochk:
    cmp dword [stop], 0
    jne .ret0
    mov eax, s_beta
    sub eax, s_alpha
    cmp eax, 1
    setg al
    movzx eax, al
    mov s_pv, eax
    cmp s_ply, 0
    je .noext_start
    cmp dword [halfmove], 100
    jge .draw
    call is_repetition
    test eax, eax
    jnz .draw
    cmp s_ply, MAX_PLY-1
    jge .maxply
    mov eax, s_ply                    ; mate distance pruning
    sub eax, MATE
    cmp eax, s_alpha
    jle .md1
    mov s_alpha, eax
.md1:
    mov eax, MATE
    sub eax, s_ply
    dec eax
    cmp eax, s_beta
    jge .md2
    mov s_beta, eax
.md2:
    mov eax, s_alpha
    cmp eax, s_beta
    jge .exit
.noext_start:
    call in_check
    mov s_incheck, eax
    test eax, eax
    jz .noext
    inc s_depth                       ; check extension
.noext:
    cmp s_depth, 0
    jg .node
    mov edi, s_alpha
    mov esi, s_beta
    mov edx, s_ply
    call qsearch
    jmp .exit
.node:
    ; ---- transposition table probe ----
    mov rax, [hash]
    mov edx, eax
    and edx, TT_CMASK
    shl rdx, 5
    lea rcx, [tt+rdx]
    cmp [rcx], rax
    je .tt_hit
    add rcx, 16
    cmp [rcx], rax
    jne .tt_done
.tt_hit:
    mov eax, [rcx+8]
    mov s_ttmove, eax
    movzx edx, byte [rcx+14]
    mov [rbp-156], edx
    movzx edx, byte [rcx+15]
    and edx, 3
    mov [rbp-160], edx
    movsx eax, word [rcx+12]
    cmp eax, MATE_BOUND
    jl .tt_m1
    sub eax, s_ply
    jmp .tt_adj
.tt_m1:
    cmp eax, -MATE_BOUND
    jg .tt_adj
    add eax, s_ply
.tt_adj:
    mov [rbp-152], eax
    cmp dword [rbp-148], 0
    jne .tt_done
    mov ecx, [rbp-156]
    cmp ecx, s_depth
    jl .tt_done
    cmp s_pv, 0
    jne .tt_done
    cmp edx, TT_EXACT
    je .exit
    cmp edx, TT_LOWER
    jne .tt_up
    cmp eax, s_beta
    jge .exit
    jmp .tt_done
.tt_up:
    cmp eax, s_alpha
    jle .exit
.tt_done:
    ; ---- static evaluation ----
    cmp s_incheck, 0
    jne .eval_chk
    call evaluate
    mov s_eval, eax
    mov ecx, s_ply
    mov [evalstack+rcx*4], eax
    jmp .ev_done
.eval_chk:
    mov s_eval, -INF
    mov ecx, s_ply
    mov dword [evalstack+rcx*4], -INF
.ev_done:
    mov s_improv, 0
    cmp s_ply, 2
    jl .pruning
    mov ecx, s_ply
    mov edx, [evalstack+rcx*4-8]
    mov eax, s_eval
    cmp eax, edx
    jle .pruning
    mov s_improv, 1
.pruning:
    cmp s_pv, 0
    jne .iir
    cmp s_incheck, 0
    jne .iir
    ; ---- razoring ----
    cmp s_depth, 2
    jg .rfp
    mov eax, s_depth
    imul eax, eax, 100
    add eax, 200
    add eax, s_eval
    cmp eax, s_alpha
    jge .rfp
    mov edi, s_alpha
    lea esi, [rdi+1]
    mov edx, s_ply
    call qsearch
    cmp dword [stop], 0
    jne .ret0
    cmp eax, s_alpha
    jle .exit
.rfp:
    ; ---- reverse futility pruning ----
    cmp s_depth, 8
    jg .nmp
    mov eax, s_depth
    imul eax, eax, 85
    cmp s_improv, 0
    je .rfp_ni
    sub eax, 60
.rfp_ni:
    mov ecx, s_eval
    sub ecx, eax
    cmp ecx, s_beta
    jl .nmp
    cmp s_beta, -MATE_BOUND
    jle .nmp
    cmp s_beta, MATE_BOUND
    jge .nmp
    mov eax, ecx
    jmp .exit
.nmp:
    ; ---- null move pruning ----
    cmp s_nonull, 0
    jne .iir
    cmp dword [rbp-148], 0
    jne .iir
    cmp s_depth, 3
    jl .iir
    mov eax, s_eval
    cmp eax, s_beta
    jl .iir
    call has_npm
    test eax, eax
    jz .iir
    mov eax, s_depth
    shr eax, 2
    add eax, 3
    mov ecx, s_eval
    sub ecx, s_beta
    cmp ecx, 200
    jl .nmp_r
    inc eax
    cmp ecx, 400
    jl .nmp_r
    inc eax
.nmp_r:
    mov s_red, eax
    call make_null
    mov eax, s_ply
    mov dword [curmove+rax*4], 0
    mov dword [chstack+rax*4+8], 0
    mov edi, s_depth
    sub edi, s_red
    dec edi
    mov esi, s_beta
    neg esi
    lea edx, [rsi+1]
    mov ecx, s_ply
    inc ecx
    mov r8d, 1
    call search
    neg eax
    mov s_score, eax
    call unmake_null
    cmp dword [stop], 0
    jne .ret0
    mov eax, s_score
    cmp eax, s_beta
    jl .iir
    cmp eax, MATE_BOUND
    jl .exit
    mov eax, s_beta
    jmp .exit
.iir:
    ; ---- internal iterative reduction ----
    cmp s_depth, 4
    jl .gen
    cmp s_ttmove, 0
    jne .gen
    cmp s_incheck, 0
    jne .gen
    dec s_depth
.gen:
    ; ---- singular extension: is the TT move far better than everything else? ----
    cmp s_ply, 0
    je .se_done
    cmp s_depth, 99
    jl .se_done
    cmp dword [rbp-148], 0
    jne .se_done
    cmp s_incheck, 0
    jne .se_done
    cmp s_ttmove, 0
    je .se_done
    mov eax, [rbp-160]
    test eax, eax
    jz .se_done
    cmp eax, TT_UPPER
    je .se_done
    mov eax, s_depth
    sub eax, 3
    cmp [rbp-156], eax
    jl .se_done
    mov eax, [rbp-152]
    cmp eax, MATE_BOUND
    jge .se_done
    cmp eax, -MATE_BOUND
    jle .se_done
    mov edi, s_ttmove
    call is_pseudo_legal
    test eax, eax
    jz .se_done
    mov eax, [rbp-152]
    mov ecx, s_depth
    add ecx, ecx
    sub eax, ecx
    mov [rbp-168], eax                ; singular beta
    mov ecx, s_ply
    mov edx, s_ttmove
    mov [excluded+rcx*4], edx
    mov edi, s_depth
    dec edi
    shr edi, 1
    lea esi, [rax-1]
    mov edx, eax
    xor r8d, r8d
    call search
    mov [rbp-172], eax
    mov ecx, s_ply
    mov [pv_len+rcx*4], ecx
    cmp dword [stop], 0
    jne .ret0
    mov eax, [rbp-172]
    cmp eax, [rbp-168]
    jge .se_not
    mov dword [rbp-164], 1
    mov ecx, [rbp-168]
    sub ecx, 30
    cmp eax, ecx
    jge .se_done
    cmp s_pv, 0
    jne .se_done
    mov dword [rbp-164], 2            ; double extension on a non-PV node
    jmp .se_done
.se_not:
    mov eax, [rbp-168]
    cmp eax, s_beta
    jge .exit                         ; multi-cut: even without the TT move we beat beta
.se_done:
    mov dword [rbp-144], 0
    cmp s_incheck, 0
    jne .gen_evasion
    mov dword [rbp-120], 0
    mov dword [rbp-136], 0
    mov dword [rbp-140], 0
    mov eax, s_ply
    shl eax, 1
    mov ecx, [killers+rax*4]
    mov [rbp-124], ecx
    mov ecx, [killers+rax*4+4]
    mov [rbp-128], ecx
    mov dword [rbp-132], 0
    cmp s_ply, 0
    je .gen_done
    mov ecx, s_ply
    mov eax, [curmove+rcx*4-4]
    test eax, eax
    jz .gen_done
    shr eax, 8
    and eax, 0xFF
    movzx ecx, byte [board+rax]
    shl ecx, 7
    add ecx, eax
    mov eax, [countermoves+rcx*4]
    mov [rbp-132], eax
    jmp .gen_done
.gen_evasion:
    mov dword [rbp-120], 10
    mov eax, s_ply
    shl eax, 10
    lea rdi, [moves+rax]
    mov s_start, rdi
    mov s_cur, rdi
    xor esi, esi
    call gen_moves
    mov s_end, rax
    mov rdi, s_start
    mov rsi, rax
    mov edx, s_ply
    mov ecx, s_ttmove
    call score_moves
.gen_done:
    mov s_best, -INF
    mov eax, s_alpha
    mov s_alpha0, eax
    mov s_legal, 0
    mov s_nquiet, 0
.loop:
    mov rdi, rbp
    call next_move
    test eax, eax
    jz .moves_done
    mov s_move, eax
    mov ecx, eax
    shr ecx, 16
    and ecx, 15                       ; promotion piece
    xor edx, edx
    test eax, F_CAP
    jnz .q_set
    test ecx, ecx
    jnz .q_set
    mov edx, 1
.q_set:
    mov s_isq, edx
    ; ---- SEE pruning (before making the move) ----
    cmp s_ply, 0
    je .make
    cmp s_incheck, 0
    jne .make
    cmp s_depth, 8
    jg .make
    cmp s_legal, 0
    je .make
    cmp s_best, -MATE_BOUND
    jle .make
    test ecx, ecx
    jnz .make
    mov edi, s_move
    call see
    mov ecx, s_depth
    cmp s_isq, 0
    je .see_cap
    imul ecx, ecx
    imul ecx, ecx, -20
    jmp .see_cmp
.see_cap:
    imul ecx, ecx, -90
.see_cmp:
    cmp eax, ecx
    jl .loop
.make:
    mov edi, s_move
    call make_move
    test eax, eax
    jz .loop
    inc s_legal
    mov eax, s_ply
    mov ecx, s_move
    mov [curmove+rax*4], ecx
    mov edx, ecx
    shr edx, 8
    and edx, 0xFF
    movzx esi, byte [board+rdx]
    shl esi, 6
    mov edi, edx
    shr edi, 4
    shl edi, 3
    and edx, 7
    add edi, edx
    add esi, edi
    mov [chstack+rax*4+8], esi
    mov eax, [stm]                    ; does the move give check?
    shr eax, 3
    mov edi, [kingsq+rax*4]
    mov esi, [stm]
    xor esi, 8
    call attacked
    mov s_gcheck, eax
    ; ---- LMP / futility pruning (quiet, not first, not tactical) ----
    cmp s_ply, 0
    je .search_move
    cmp s_legal, 1
    jle .search_move
    cmp s_isq, 0
    je .search_move
    cmp s_incheck, 0
    jne .search_move
    cmp s_gcheck, 0
    jne .search_move
    cmp s_best, -MATE_BOUND
    jle .search_move
    cmp s_depth, 8
    jg .futil
    mov eax, s_depth
    imul eax, eax
    add eax, 3
    cmp s_improv, 0
    jne .lmp_cmp
    shr eax, 1
.lmp_cmp:
    cmp s_legal, eax
    jg .prune_unmake
.futil:
    cmp s_depth, 7
    jg .search_move
    mov eax, s_depth
    imul eax, eax, 90
    add eax, 110
    add eax, s_eval
    cmp eax, s_alpha
    jle .prune_unmake
    jmp .search_move
.prune_unmake:
    call unmake_move
    jmp .loop
.search_move:
    mov eax, s_depth
    dec eax
    mov ecx, s_move
    cmp ecx, s_ttmove
    jne .no_se
    add eax, [rbp-164]
.no_se:
    mov s_newdepth, eax
    mov s_red, 0
    cmp s_legal, 1
    je .full_pv
    ; ---- late move reductions ----
    cmp s_depth, 3
    jl .nullwin
    cmp s_isq, 0
    je .nullwin
    cmp s_incheck, 0
    jne .nullwin
    cmp s_gcheck, 0
    jne .nullwin
    mov eax, s_depth
    cmp eax, 63
    jle .l1
    mov eax, 63
.l1:
    shl eax, 6
    mov ecx, s_legal
    cmp ecx, 63
    jle .l2
    mov ecx, 63
.l2:
    add eax, ecx
    movzx eax, byte [lmr_table+rax]
    cmp s_pv, 0
    jne .l3
    inc eax
.l3:
    cmp s_improv, 0
    jne .l4
    inc eax
.l4:
    mov ecx, s_ply
    shl ecx, 1
    mov edx, s_move
    cmp edx, [killers+rcx*4]
    je .l_k
    cmp edx, [killers+rcx*4+4]
    jne .l5
.l_k:
    dec eax
.l5:
    mov ecx, s_move
    shr ecx, 8
    and ecx, 0xFF
    movzx edx, byte [board+rcx]
    shl edx, 7
    add edx, ecx
    mov edx, [history+rdx*4]
    mov ecx, s_ply
    mov esi, [chstack+rcx*4+8]
    mov edi, [chstack+rcx*4+4]
    shl edi, 10
    add edi, esi
    movsx edi, word [ch1+rdi*2]
    add edx, edi
    mov edi, [chstack+rcx*4]
    shl edi, 10
    add edi, esi
    movsx edi, word [ch2+rdi*2]
    add edx, edi
    cmp edx, 5000
    jl .l6
    dec eax
    cmp edx, 11000
    jl .l6
    dec eax
.l6:
    cmp edx, -5000
    jg .l7
    inc eax
    cmp edx, -11000
    jg .l7
    inc eax
.l7:
    test eax, eax
    jns .l8
    xor eax, eax
.l8:
    mov ecx, s_newdepth
    dec ecx
    jns .l9
    xor ecx, ecx
.l9:
    cmp eax, ecx
    jle .l10
    mov eax, ecx
.l10:
    mov s_red, eax
.nullwin:
    mov edi, s_newdepth
    sub edi, s_red
    mov esi, s_alpha
    neg esi
    dec esi
    mov edx, s_alpha
    neg edx
    mov ecx, s_ply
    inc ecx
    xor r8d, r8d
    call search
    neg eax
    mov s_score, eax
    cmp dword [stop], 0
    jne .unmake_ret0
    cmp eax, s_alpha
    jle .searched
    cmp s_red, 0
    je .check_pv
    mov edi, s_newdepth               ; reduced search beat alpha: verify at full depth
    mov esi, s_alpha
    neg esi
    dec esi
    mov edx, s_alpha
    neg edx
    mov ecx, s_ply
    inc ecx
    xor r8d, r8d
    call search
    neg eax
    mov s_score, eax
    cmp dword [stop], 0
    jne .unmake_ret0
    cmp eax, s_alpha
    jle .searched
.check_pv:
    cmp s_pv, 0
    je .searched
    mov eax, s_score
    cmp eax, s_beta
    jge .searched
.full_pv:
    mov edi, s_newdepth
    mov esi, s_beta
    neg esi
    mov edx, s_alpha
    neg edx
    mov ecx, s_ply
    inc ecx
    xor r8d, r8d
    call search
    neg eax
    mov s_score, eax
.searched:
    call unmake_move
    cmp dword [stop], 0
    jne .ret0
    mov eax, s_score
    cmp eax, s_best
    jle .after_best
    mov s_best, eax
    mov ecx, s_move
    mov s_bestmv, ecx
    cmp eax, s_alpha
    jle .after_best
    mov s_alpha, eax
    mov edi, s_ply
    mov esi, s_move
    call update_pv
    mov eax, s_score
    cmp eax, s_beta
    jl .after_best
    cmp s_isq, 0                      ; beta cutoff
    je .moves_done
    mov edi, s_move
    mov esi, s_depth
    mov edx, s_ply
    mov eax, edx
    shl eax, 8
    lea rcx, [quiets+rax]
    mov r8d, s_nquiet
    call update_quiet_stats
    jmp .moves_done
.after_best:
    cmp s_isq, 0
    je .loop
    mov eax, s_nquiet
    cmp eax, 63
    jge .loop
    mov ecx, s_ply
    shl ecx, 6
    add ecx, eax
    mov edx, s_move
    mov [quiets+rcx*4], edx
    inc s_nquiet
    jmp .loop
.moves_done:
    cmp dword [rbp-148], 0
    jne .excl_done
    cmp s_legal, 0
    jne .store
    cmp s_incheck, 0
    je .stalemate
    mov eax, s_ply
    sub eax, MATE
    jmp .exit
.stalemate:
    xor eax, eax
    jmp .exit
.excl_done:
    cmp s_legal, 0
    jne .excl_ret
    mov eax, s_alpha
    jmp .exit
.excl_ret:
    mov eax, s_best
    jmp .exit
.store:
    mov eax, s_best
    mov edi, s_bestmv
    cmp eax, s_beta
    jge .f_lower
    cmp eax, s_alpha0
    jg .f_exact
    mov ecx, TT_UPPER
    xor edi, edi
    jmp .f_set
.f_lower:
    mov ecx, TT_LOWER
    jmp .f_set
.f_exact:
    mov ecx, TT_EXACT
.f_set:
    cmp eax, MATE_BOUND
    jl .sc1
    add eax, s_ply
    jmp .sc_done
.sc1:
    cmp eax, -MATE_BOUND
    jg .sc_done
    sub eax, s_ply
.sc_done:
    mov esi, eax
    mov edx, s_depth
    call tt_store
    mov eax, s_best
    jmp .exit
.unmake_ret0:
    call unmake_move
.ret0:
    xor eax, eax
    jmp .exit
.draw:
    xor eax, eax
    jmp .exit
.maxply:
    call evaluate
.exit:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

; ============================================================================
; FEN / position handling
; ============================================================================
; char_to_piece(edi = ascii) -> eax = piece code or 0
char_to_piece:
    lea rsi, [fen_chars]
    mov ecx, 1
.l:
    cmp byte [rsi+rcx], dil
    je .f
    inc ecx
    cmp ecx, 15
    jb .l
    xor eax, eax
    ret
.f:
    mov eax, ecx
    ret

; parse_fen_tokens(): reads FEN fields from the tokenizer; stops before "moves"
parse_fen_tokens:
    push rbx
    push r12
    push r13
    lea rdi, [board]
    mov ecx, 128
    xor eax, eax
    rep stosb
    mov dword [kingsq], 0
    mov dword [kingsq+4], 0
    mov dword [stm], 0
    mov dword [castle], 0
    mov dword [ep], -1
    mov dword [halfmove], 0
    mov dword [hply], 0
    call next_token
    test rax, rax
    jz .fin
    mov rbx, rax
    mov r12d, 7                       ; rank
    xor r13d, r13d                    ; file
.pl:
    movzx eax, byte [rbx]
    test eax, eax
    jz .pl_done
    inc rbx
    cmp eax, '/'
    jne .nslash
    dec r12d
    xor r13d, r13d
    jmp .pl
.nslash:
    lea ecx, [rax-'1']
    cmp ecx, 8
    jae .piece
    lea r13d, [r13+rcx+1]
    jmp .pl
.piece:
    mov edi, eax
    call char_to_piece
    test eax, eax
    jz .pl
    cmp r12d, 7
    ja .pl
    cmp r13d, 7
    ja .pl
    mov ecx, r12d
    shl ecx, 4
    add ecx, r13d
    mov [board+rcx], al
    mov edx, eax
    and edx, 7
    cmp edx, W_KING
    jne .nk
    mov edx, eax
    shr edx, 3
    mov [kingsq+rdx*4], ecx
.nk:
    inc r13d
    jmp .pl
.pl_done:
    call next_token
    test rax, rax
    jz .fin
    cmp byte [rax], 'b'
    jne .sd
    mov dword [stm], 8
.sd:
    call next_token
    test rax, rax
    jz .fin
    mov rbx, rax
.cl:
    movzx eax, byte [rbx]
    test eax, eax
    jz .cl_done
    inc rbx
    cmp eax, 'K'
    jne .c1
    or dword [castle], 1
    jmp .cl
.c1:
    cmp eax, 'Q'
    jne .c2
    or dword [castle], 2
    jmp .cl
.c2:
    cmp eax, 'k'
    jne .c3
    or dword [castle], 4
    jmp .cl
.c3:
    cmp eax, 'q'
    jne .cl
    or dword [castle], 8
    jmp .cl
.cl_done:
    call next_token
    test rax, rax
    jz .fin
    movzx ecx, byte [rax]
    cmp ecx, '-'
    je .epdone
    movzx edx, byte [rax+1]
    sub ecx, 'a'
    sub edx, '1'
    cmp ecx, 7
    ja .epdone
    cmp edx, 7
    ja .epdone
    shl edx, 4
    add edx, ecx
    mov [ep], edx
.epdone:
    mov r13, [tok_ptr]                ; optional halfmove clock
    call next_token
    test rax, rax
    jz .fin
    movzx ecx, byte [rax]
    sub ecx, '0'
    cmp ecx, 9
    ja .restore
    mov rdi, rax
    call parse_int
    cmp eax, 200
    jbe .hm
    mov eax, 200
.hm:
    mov [halfmove], eax
    mov r13, [tok_ptr]                ; optional fullmove number
    call next_token
    test rax, rax
    jz .fin
    movzx ecx, byte [rax]
    sub ecx, '0'
    cmp ecx, 9
    ja .restore
    jmp .fin
.restore:
    mov [tok_ptr], r13
.fin:
    call build_piece_lists
    call compute_hash
    pop r13
    pop r12
    pop rbx
    ret

; set_startpos(): standard initial position (does not disturb the tokenizer)
set_startpos:
    push qword [tok_ptr]
    lea rsi, [startpos_fen]
    lea rdi, [fenbuf]
.cp:
    mov al, [rsi]
    mov [rdi], al
    inc rsi
    inc rdi
    test al, al
    jnz .cp
    lea rax, [fenbuf]
    mov [tok_ptr], rax
    call parse_fen_tokens
    pop qword [tok_ptr]
    ret

; parse_move(rdi = "e2e4"/"e7e8q") -> eax = matching pseudo-legal move or 0
parse_move:
    push rbx
    push r12
    push r13
    movzx eax, byte [rdi]
    sub eax, 'a'
    cmp eax, 7
    ja .bad
    movzx ecx, byte [rdi+1]
    sub ecx, '1'
    cmp ecx, 7
    ja .bad
    shl ecx, 4
    add eax, ecx
    mov r12d, eax                     ; from
    movzx eax, byte [rdi+2]
    sub eax, 'a'
    cmp eax, 7
    ja .bad
    movzx ecx, byte [rdi+3]
    sub ecx, '1'
    cmp ecx, 7
    ja .bad
    shl ecx, 4
    add eax, ecx
    mov r13d, eax                     ; to
    xor ebx, ebx
    movzx eax, byte [rdi+4]
    cmp eax, 'q'
    jne .p1
    mov ebx, 5
    jmp .pd
.p1:
    cmp eax, 'r'
    jne .p2
    mov ebx, 4
    jmp .pd
.p2:
    cmp eax, 'b'
    jne .p3
    mov ebx, 3
    jmp .pd
.p3:
    cmp eax, 'n'
    jne .pd
    mov ebx, 2
.pd:
    shl ebx, 16
    mov eax, r13d
    shl eax, 8
    or ebx, eax
    or ebx, r12d                      ; wanted from|to|promo
    lea rdi, [moves]
    xor esi, esi
    call gen_moves
    lea rsi, [moves]
.loop:
    cmp rsi, rax
    jae .bad
    mov edx, [rsi]
    mov ecx, edx
    and ecx, 0xFFFFF
    cmp ecx, ebx
    je .found
    add rsi, 4
    jmp .loop
.found:
    mov eax, edx
    jmp .done
.bad:
    xor eax, eax
.done:
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================================
; Perft (debug / verification)
; ============================================================================
; perft(edi = depth, esi = ply) -> rax = leaf nodes
perft:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    mov r13d, esi
    mov eax, 1
    test r12d, r12d
    jz .done
    mov eax, r13d
    shl eax, 10
    lea rdi, [moves+rax]
    mov rbx, rdi
    xor esi, esi
    call gen_moves
    mov r14, rax
    xor r15d, r15d
.loop:
    cmp rbx, r14
    jae .ret
    mov edi, [rbx]
    call make_move
    test eax, eax
    jz .next
    cmp dword [dbg_hashcheck], 0
    je .nochk
    push qword [hash]
    call compute_hash
    pop rax
    cmp rax, [hash]
    je .nochk
    lea rdi, [r_hashbad]
    call out_str
    mov [hash], rax
.nochk:
    lea edi, [r12-1]
    lea esi, [r13+1]
    call perft
    add r15, rax
    call unmake_move
.next:
    add rbx, 4
    jmp .loop
.ret:
    mov rax, r15
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; cmd_perft(edi = depth): divide output
cmd_perft:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    mov dword [dbg_hashcheck], 1
    lea rdi, [moves]
    mov rbx, rdi
    xor esi, esi
    call gen_moves
    mov r13, rax
    xor r14d, r14d
.loop:
    cmp rbx, r13
    jae .end
    mov edi, [rbx]
    call make_move
    test eax, eax
    jz .next
    lea edi, [r12-1]
    mov esi, 1
    call perft
    mov r15, rax
    call unmake_move
    add r14, r15
    mov edi, [rbx]
    call out_move
    mov edi, ':'
    call out_char
    mov edi, ' '
    call out_char
    mov rdi, r15
    call out_num
    mov edi, 10
    call out_char
.next:
    add rbx, 4
    jmp .loop
.end:
    lea rdi, [r_nodesrch]
    call out_str
    mov rdi, r14
    call out_num
    mov edi, 10
    call out_char
    mov dword [dbg_hashcheck], 0
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================================
; Iterative deepening driver
; ============================================================================
; print_info(edi = depth, esi = score)
print_info:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12d, esi
    lea rdi, [r_info]
    call out_str
    mov edi, ebx
    call out_num
    mov eax, r12d
    cmp eax, MATE_BOUND
    jge .mate
    cmp eax, -MATE_BOUND
    jle .mate
    lea rdi, [r_score_cp]
    call out_str
    movsxd rdi, r12d
    call out_num
    jmp .rest
.mate:
    lea rdi, [r_score_mt]
    call out_str
    mov eax, r12d
    mov ecx, eax
    sar ecx, 31
    xor eax, ecx
    sub eax, ecx                      ; |score|
    mov edx, MATE
    sub edx, eax
    inc edx
    shr edx, 1                        ; moves to mate
    test r12d, r12d
    jns .mpos
    neg edx
.mpos:
    movsxd rdi, edx
    call out_num
.rest:
    lea rdi, [r_nodes]
    call out_str
    mov rdi, [nodes]
    call out_num
    call now_ms
    sub rax, [start_time]
    mov r13, rax                      ; elapsed ms
    lea rdi, [r_nps]
    call out_str
    mov rax, [nodes]
    imul rax, rax, 1000
    mov rcx, r13
    test rcx, rcx
    jnz .nz
    mov ecx, 1
.nz:
    xor edx, edx
    div rcx
    mov rdi, rax
    call out_num
    lea rdi, [r_time]
    call out_str
    mov rdi, r13
    call out_num
    lea rdi, [r_pv]
    call out_str
    xor ebx, ebx
.pv:
    cmp ebx, [pv_len]
    jge .done
    mov edi, ' '
    call out_char
    mov edi, [pv_table+rbx*4]
    call out_move
    inc ebx
    cmp ebx, 40
    jb .pv
.done:
    mov edi, 10
    call out_char
    call flush
    pop r13
    pop r12
    pop rbx
    ret

; iterative_deepening(): aspiration windows, results in best_move / best_score
iterative_deepening:
    push rbx
    push r12
    push r13
    push r14
    mov eax, [tt_age]
    inc eax
    and eax, 63
    mov [tt_age], eax
    mov dword [best_move], 0
    mov dword [best_score], 0
    mov dword [can_stop], 0
    mov dword [stop], 0
    mov qword [nodes], 0
    lea rdi, [killers]
    mov ecx, 256
    xor eax, eax
    rep stosd
    mov r12d, 1                       ; depth
    xor r13d, r13d                    ; previous score
.depth_loop:
    cmp r12d, [max_depth]
    jg .done
    mov dword [id_alpha], -INF
    mov dword [id_beta], INF
    mov r14d, 25                      ; aspiration delta
    cmp r12d, 5
    jl .search
    lea eax, [r13-25]
    mov [id_alpha], eax
    lea eax, [r13+25]
    mov [id_beta], eax
.search:
    mov edi, r12d
    mov esi, [id_alpha]
    mov edx, [id_beta]
    xor ecx, ecx
    xor r8d, r8d
    call search
    cmp dword [stop], 0
    jne .done
    cmp eax, [id_alpha]
    jle .fail_low
    cmp eax, [id_beta]
    jge .fail_high
    jmp .iter_ok
.fail_low:
    mov edx, [id_alpha]
    add edx, [id_beta]
    sar edx, 1
    mov [id_beta], edx
    mov eax, [id_alpha]
    sub eax, r14d
    cmp eax, -1000
    jg .fl_ok
    mov eax, -INF
.fl_ok:
    mov [id_alpha], eax
    add r14d, r14d
    jmp .search
.fail_high:
    mov eax, [id_beta]
    add eax, r14d
    cmp eax, 1000
    jl .fh_ok
    mov eax, INF
.fh_ok:
    mov [id_beta], eax
    add r14d, r14d
    jmp .search
.iter_ok:
    mov r13d, eax
    mov [best_score], eax
    cmp dword [pv_len], 1
    jl .nobest
    mov eax, [pv_table]
    mov [best_move], eax
.nobest:
    mov dword [can_stop], 1
    mov edi, r12d
    mov esi, r13d
    call print_info
    mov rax, [soft_limit]
    test rax, rax
    jz .nosoft
    call now_ms
    sub rax, [start_time]
    shl rax, 1
    cmp rax, [soft_limit]
    jge .done
.nosoft:
    cmp r13d, MATE_BOUND              ; forced mate already found
    jl .next
    mov eax, MATE
    sub eax, r13d
    cmp eax, r12d
    jle .done
.next:
    inc r12d
    jmp .depth_loop
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================================
; Opening book: 16-byte entries { u64 zobrist key, u16 move (from64 | to64<<8), u16 weight, u32 pad }
; ============================================================================
load_book:
    mov eax, SYS_OPEN
    lea rdi, [str_bookname]
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .none
    mov rdi, rax
    push rdi
    xor eax, eax                      ; SYS_READ
    lea rsi, [book]
    mov edx, BOOK_BYTES
    syscall
    pop rdi
    test rax, rax
    jle .close
    and rax, -16
    mov [book_size], rax
.close:
    mov eax, SYS_CLOSE
    syscall
.none:
    ret

; find_book_move() -> eax = legal move from the book or 0
find_book_move:
    push rbx
    push r12
    push r13
    push r14
    mov r12, [book_size]
    test r12, r12
    jz .none
    mov r13, [hash]
    xor ebx, ebx                      ; total weight
    xor ecx, ecx
.p1:
    cmp rcx, r12
    jae .p1done
    cmp [book+rcx], r13
    jne .p1n
    movzx eax, word [book+rcx+10]
    test eax, eax
    jnz .w1
    mov eax, 1
.w1:
    add ebx, eax
.p1n:
    add rcx, 16
    jmp .p1
.p1done:
    test ebx, ebx
    jz .none
    call rand64
    xor edx, edx
    div rbx                           ; rdx = random in [0,total)
    mov r14, rdx
    xor ecx, ecx
.p2:
    cmp rcx, r12
    jae .none
    cmp [book+rcx], r13
    jne .p2n
    movzx eax, word [book+rcx+10]
    test eax, eax
    jnz .w2
    mov eax, 1
.w2:
    cmp r14, rax
    jb .pick
    sub r14, rax
.p2n:
    add rcx, 16
    jmp .p2
.pick:
    movzx eax, word [book+rcx+8]
    ; convert from64/to64 (a1=0, rank*8+file) to 0x88
    mov edx, eax
    and edx, 0xFF                     ; from64
    mov ecx, edx
    and ecx, 0x38
    shl ecx, 1
    and edx, 7
    or ecx, edx                       ; from88
    mov ebx, ecx
    shr eax, 8                        ; to64
    mov edx, eax
    and edx, 0x38
    shl edx, 1
    and eax, 7
    or edx, eax                       ; to88
    shl edx, 8
    or ebx, edx                       ; from | to<<8
    lea rdi, [moves]
    xor esi, esi
    call gen_moves
    lea rsi, [moves]
.m:
    cmp rsi, rax
    jae .none
    mov edx, [rsi]
    mov ecx, edx
    and ecx, 0xFFFF
    cmp ecx, ebx
    jne .mn
    mov ecx, edx
    shr ecx, 16
    and ecx, 15
    jz .okp
    cmp ecx, 5
    jne .mn
.okp:
    mov r12d, edx
    mov edi, edx
    call make_move
    test eax, eax
    jz .none
    call unmake_move
    mov eax, r12d
    jmp .out
.mn:
    add rsi, 4
    jmp .m
.none:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; first_legal_move() -> eax (0 if none)
first_legal_move:
    push rbx
    push r12
    lea rdi, [moves]
    xor esi, esi
    call gen_moves
    mov r12, rax
    lea rbx, [moves]
.l:
    cmp rbx, r12
    jae .none
    mov edi, [rbx]
    call make_move
    test eax, eax
    jnz .got
    add rbx, 4
    jmp .l
.got:
    call unmake_move
    mov eax, [rbx]
    jmp .out
.none:
    xor eax, eax
.out:
    pop r12
    pop rbx
    ret

; ============================================================================
; UCI commands
; ============================================================================
cmd_position:
    push rbx
    call next_token
    test rax, rax
    jz .done
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [str_startpos]
    call streq
    test eax, eax
    jz .notstart
    call set_startpos
    jmp .moves
.notstart:
    mov rdi, rbx
    lea rsi, [str_fen]
    call streq
    test eax, eax
    jz .done
    call parse_fen_tokens
.moves:
    call next_token
    test rax, rax
    jz .done
    mov rdi, rax
    lea rsi, [str_moves]
    call streq
    test eax, eax
    jz .done
.mloop:
    call next_token
    test rax, rax
    jz .done
    mov rdi, rax
    call parse_move
    test eax, eax
    jz .done
    cmp dword [hply], UNDO_ENTRIES-200
    jge .done
    mov edi, eax
    call make_move
    jmp .mloop
.done:
    pop rbx
    ret

; go parameters
section .bss
go_depth:    resq 1
go_movetime: resq 1
go_wtime:    resq 1
go_btime:    resq 1
go_winc:     resq 1
go_binc:     resq 1
go_mtg:      resq 1
go_nodes:    resq 1
go_perft:    resq 1
section .text

; cmd_go(): parse "go ..." parameters, search, print bestmove
cmd_go:
    push rbx
    push r12
    mov qword [go_depth], 0
    mov qword [go_movetime], 0
    mov qword [go_wtime], 0
    mov qword [go_btime], 0
    mov qword [go_winc], 0
    mov qword [go_binc], 0
    mov qword [go_mtg], 0
    mov qword [go_nodes], 0
    mov qword [go_perft], 0
    mov dword [go_infinite], 0
.parse:
    call next_token
    test rax, rax
    jz .parsed
    mov rbx, rax
    lea rsi, [str_infinite]
    mov rdi, rbx
    call streq
    test eax, eax
    jz .t1
    mov dword [go_infinite], 1
    jmp .parse
.t1:
    lea r12, [go_depth]
    lea rsi, [str_depth]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    lea r12, [go_movetime]
    lea rsi, [str_movetime]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    lea r12, [go_wtime]
    lea rsi, [str_wtime]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    lea r12, [go_btime]
    lea rsi, [str_btime]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    lea r12, [go_winc]
    lea rsi, [str_winc]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    lea r12, [go_binc]
    lea rsi, [str_binc]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    lea r12, [go_mtg]
    lea rsi, [str_movestogo]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    lea r12, [go_nodes]
    lea rsi, [str_nodes]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    lea r12, [go_perft]
    lea rsi, [str_perft]
    mov rdi, rbx
    call streq
    test eax, eax
    jnz .num
    jmp .parse                        ; unknown token (ponder, searchmoves...) ignored
.num:
    call next_token
    test rax, rax
    jz .parsed
    mov rdi, rax
    call parse_int
    mov [r12], rax
    jmp .parse
.parsed:
    mov rax, [go_perft]
    test rax, rax
    jz .search
    mov edi, eax
    call cmd_perft
    jmp .out
.search:
    call now_ms
    mov [start_time], rax
    mov rax, [go_nodes]
    mov [node_limit], rax
    mov qword [soft_limit], 0
    mov qword [hard_limit], 0
    mov dword [max_depth], MAX_DEPTH
    mov rax, [go_depth]
    test rax, rax
    jz .nodepth
    cmp rax, MAX_DEPTH
    jbe .dset
    mov eax, MAX_DEPTH
.dset:
    mov [max_depth], eax
.nodepth:
    ; ---- time management ----
    mov rax, [go_movetime]
    test rax, rax
    jz .clock
    sub rax, 10
    jg .mt_ok
    mov eax, 1
.mt_ok:
    mov [soft_limit], rax
    mov [hard_limit], rax
    jmp .limits_done
.clock:
    mov rax, [go_wtime]
    mov rcx, [go_winc]
    cmp dword [stm], 0
    je .have
    mov rax, [go_btime]
    mov rcx, [go_binc]
.have:
    test rax, rax
    jz .limits_done
    mov r8, rax                       ; remaining time
    mov rbx, [go_mtg]
    test rbx, rbx
    jnz .mtg
    mov ebx, 30
.mtg:
    xor edx, edx
    div rbx                           ; time / movestogo
    imul rcx, rcx, 3
    shr rcx, 2
    add rax, rcx                      ; soft = time/mtg + 3/4 inc
    mov r9, r8
    imul r9, r9, 3
    shr r9, 2                         ; 3/4 of the clock
    lea rdx, [rax*4]                  ; hard = min(4*soft, 3/4 clock)
    cmp rdx, r9
    jbe .h1
    mov rdx, r9
.h1:
    test rdx, rdx
    jnz .h2
    mov edx, 1
.h2:
    cmp rax, rdx
    jbe .s1
    mov rax, rdx
.s1:
    test rax, rax
    jnz .s2
    mov eax, 1
.s2:
    mov [soft_limit], rax
    mov [hard_limit], rdx
.limits_done:
    mov dword [poll_enabled], 0
    cmp dword [go_infinite], 0
    jne .poll_on
    cmp qword [hard_limit], 0
    je .pollset
.poll_on:
    mov dword [poll_enabled], 1
.pollset:
    ; ---- opening book (only for clock / default searches) ----
    mov dword [best_move], 0
    cmp dword [go_infinite], 0
    jne .dosearch
    cmp qword [go_depth], 0
    jne .dosearch
    cmp qword [go_nodes], 0
    jne .dosearch
    call find_book_move
    test eax, eax
    jz .dosearch
    mov [best_move], eax
    jmp .report
.dosearch:
    call iterative_deepening
    ; "go infinite": do not answer before "stop"
    cmp dword [go_infinite], 0
    je .report
.wait:
    cmp dword [stop], 0
    jne .report
    cmp dword [quitflag], 0
    jne .report
    call flush
    call read_line
    test eax, eax
    jz .eofwait
    lea rdi, [line]
    lea rsi, [str_stop]
    call streq
    test eax, eax
    jnz .report
    lea rdi, [line]
    lea rsi, [str_quit]
    call streq
    test eax, eax
    jz .wait
    mov dword [quitflag], 1
    jmp .report
.eofwait:
    mov dword [quitflag], 1
.report:
    mov eax, [best_move]
    test eax, eax
    jnz .have_bm
    call first_legal_move
    mov [best_move], eax
.have_bm:
    lea rdi, [r_bestmove]
    call out_str
    mov edi, [best_move]
    call out_move
    mov edi, 10
    call out_char
.out:
    call flush
    pop r12
    pop rbx
    ret

; cmd_d(): print the board
cmd_d:
    push rbx
    push r12
    mov r12d, 7
.row:
    mov edi, '1'
    add edi, r12d
    call out_char
    mov edi, ' '
    call out_char
    xor ebx, ebx
.col:
    mov eax, r12d
    shl eax, 4
    add eax, ebx
    movzx eax, byte [board+rax]
    movzx edi, byte [fen_chars+rax]
    test eax, eax
    jnz .pc
    mov edi, '.'
.pc:
    call out_char
    mov edi, ' '
    call out_char
    inc ebx
    cmp ebx, 8
    jb .col
    mov edi, 10
    call out_char
    dec r12d
    jns .row
    lea rdi, [r_board_ftr]
    call out_str
    lea rdi, [r_key]
    call out_str
    mov rdi, [hash]
    call out_hex
    mov edi, 10
    call out_char
    pop r12
    pop rbx
    ret

cmd_eval:
    lea rdi, [r_evalcp]
    call out_str
    call evaluate
    movsxd rdi, eax
    call out_num
    mov edi, 10
    call out_char
    ret

cmd_newgame:
    lea rdi, [tt]
    mov ecx, TT_ENTRIES*2
    xor eax, eax
    rep stosq
    lea rdi, [history]
    mov ecx, 16*128
    rep stosd
    lea rdi, [countermoves]
    mov ecx, 16*128
    rep stosd
    lea rdi, [ch1]
    mov ecx, 1024*1024*2/8
    rep stosq
    lea rdi, [ch2]
    mov ecx, 1024*1024*2/8
    rep stosq
    call set_startpos
    ret

; ============================================================================
; Entry point / main loop
; ============================================================================
_start:
    call init_tables
    call set_startpos
    call load_book
    call now_ms
    xor [rng_state], rax
.main:
    call flush
    cmp dword [quitflag], 0
    jne .exit
    cmp dword [pending_flag], 0
    je .read
    lea rsi, [pending]
    lea rdi, [line]
    mov ecx, LINE_MAX
    rep movsb
    mov dword [pending_flag], 0
    jmp .parse
.read:
    call read_line
    test eax, eax
    jz .exit
.parse:
    lea rax, [line]
    mov [tok_ptr], rax
    call next_token
    test rax, rax
    jz .main
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [str_uci]
    call streq
    test eax, eax
    jz .c1
    lea rdi, [r_idname]
    call out_str
    lea rdi, [r_idauthor]
    call out_str
    lea rdi, [r_uciok]
    call out_str
    jmp .main
.c1:
    mov rdi, rbx
    lea rsi, [str_isready]
    call streq
    test eax, eax
    jz .c2
    lea rdi, [r_readyok]
    call out_str
    jmp .main
.c2:
    mov rdi, rbx
    lea rsi, [str_position]
    call streq
    test eax, eax
    jz .c3
    call cmd_position
    jmp .main
.c3:
    mov rdi, rbx
    lea rsi, [str_go]
    call streq
    test eax, eax
    jz .c4
    call cmd_go
    jmp .main
.c4:
    mov rdi, rbx
    lea rsi, [str_ucinewgame]
    call streq
    test eax, eax
    jz .c5
    call cmd_newgame
    jmp .main
.c5:
    mov rdi, rbx
    lea rsi, [str_quit]
    call streq
    test eax, eax
    jnz .exit
    mov rdi, rbx
    lea rsi, [str_d]
    call streq
    test eax, eax
    jz .c6
    call cmd_d
    jmp .main
.c6:
    mov rdi, rbx
    lea rsi, [str_eval]
    call streq
    test eax, eax
    jz .main                          ; stop, setoption, ponderhit, unknown: ignored
    call cmd_eval
    jmp .main
.exit:
    call flush
    mov eax, SYS_EXIT
    xor edi, edi
    syscall
