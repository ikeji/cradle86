; BENCH.COM - Unix `time`-like command timer for cradle86 / MS-DOS 2.11 (pure 8086).
;
; Usage: BENCH [/10 | /100] command [args...]
;
; Options:
;   /10   Run command 10 times and print total & average time (0.001s).
;   /100  Run command 100 times and print total & average time (0.0001s).
;
; Resolves `command` as .COM/.EXE (current directory, then PATH) and runs it
; directly via INT 21h/4Bh for minimal RAM and zero shell overhead. If not found
; (e.g. internal commands like DIR, or .BAT files), falls back to COMSPEC /C.
; Prints wall-clock elapsed time to STDERR (handle 2) and exits with the child's
; return code.
;
; Build: nasm -f bin -o BENCH.COM bench.asm

        cpu     8086
        org     100h

%define CR      13
%define LF      10
%define STDERR  2

start:
        ; Switch SP to our own stack and shrink our memory block so EXEC
        ; has maximum free RAM for the child process.
        mov     sp, stack_top
        mov     bx, (prog_end - $$ + 100h + 15) >> 4
        mov     ah, 4Ah
        int     21h
        jnc     .mem_ok
        mov     dx, s_err_mem
        call    print_stderr_z
        mov     ax, 4C01h
        int     21h

.mem_ok:
        ; Copy and NUL-terminate PSP command tail (80h=len, 81h..=bytes)
        mov     cl, [80h]
        xor     ch, ch
        cmp     cx, 127
        jbe     .len_ok
        mov     cx, 127
.len_ok:
        mov     si, 81h
        mov     di, raw_tail
        jcxz    .tail_done
.copy_tail:
        lodsb
        cmp     al, CR
        je      .tail_done
        stosb
        loop    .copy_tail
.tail_done:
        mov     byte [di], 0

        ; Skip leading spaces/tabs
        mov     word [repeat_count], 1
        mov     si, raw_tail
        call    skip_ws

        ; Optional /10 or /100 switch before the command
        cmp     byte [si], '/'
        jne     .got_cmd
        inc     si
        cmp     byte [si], '1'
        jne     .bad_opt
        cmp     byte [si + 1], '0'
        jne     .bad_opt
        mov     al, [si + 2]
        cmp     al, '0'
        je      .opt_100
        call    is_delim
        jne     .bad_opt
        mov     word [repeat_count], 10
        add     si, 2
        jmp     short .after_opt
.opt_100:
        mov     al, [si + 3]
        call    is_delim
        jne     .bad_opt
        mov     word [repeat_count], 100
        add     si, 3
.after_opt:
        call    skip_ws
        jmp     short .got_cmd

.bad_opt:
        mov     dx, s_usage
        call    print_stderr_z
        mov     ax, 4C01h
        int     21h

.got_cmd:
        cmp     byte [si], 0
        jne     .have_cmd
        mov     dx, s_usage
        call    print_stderr_z
        mov     ax, 4C01h
        int     21h

.have_cmd:
        mov     [full_cmd_ptr], si

        ; Extract command token into cmd_name (stop at space, tab, '/', NUL)
        mov     di, cmd_name
        xor     cx, cx
        mov     byte [has_path], 0
        mov     byte [has_ext], 0
.scan_cmd:
        mov     al, [si]
        or      al, al
        jz      .cmd_end
        cmp     al, ' '
        je      .cmd_end
        cmp     al, 9
        je      .cmd_end
        cmp     al, '/'
        je      .cmd_end
        cmp     cx, 63
        jae     .scan_skip
        stosb
        inc     cx
        cmp     al, '\'
        je      .mark_path
        cmp     al, ':'
        je      .mark_path
        cmp     al, '.'
        jne     .scan_skip
        mov     byte [has_ext], 1
        mov     [ext_ptr], di           ; points right after '.'
        jmp     short .scan_skip
.mark_path:
        mov     byte [has_path], 1
        mov     byte [has_ext], 0       ; dot before '\' or ':' is not an ext
.scan_skip:
        inc     si
        jmp     short .scan_cmd

.cmd_end:
        mov     byte [di], 0
        mov     [args_ptr], si          ; remaining args (starts with space, '/', or NUL)

        ; Try to resolve as a direct .COM/.EXE executable
        call    resolve_direct
        jc      .use_comspec

        ; Direct EXEC: build child_tail from [args_ptr]
        mov     si, [args_ptr]
        mov     di, child_tail + 1
        xor     cx, cx
.copy_args:
        lodsb
        or      al, al
        jz      .args_done
        cmp     cx, 126
        jae     .args_done
        stosb
        inc     cx
        jmp     short .copy_args
.args_done:
        mov     byte [di], CR
        mov     [child_tail], cl

        ; Parse FCB1 and FCB2 from child_tail + 1 for DOS 2.x utilities
        call    parse_fcbs

        mov     dx, path_buf
        jmp     short .do_exec

.use_comspec:
        ; Locate COMSPEC in environment, fallback to A:\COMMAND.COM
        call    find_comspec

        ; Build child_tail = " /C " + [full_cmd_ptr] + CR
        mov     di, child_tail + 1
        mov     si, s_slash_c
        mov     cx, 4
        rep     movsb
        mov     si, [full_cmd_ptr]
        mov     cx, 4
.copy_full:
        lodsb
        or      al, al
        jz      .full_done
        cmp     cx, 126
        jae     .full_done
        stosb
        inc     cx
        jmp     short .copy_full
.full_done:
        mov     byte [di], CR
        mov     [child_tail], cl

        call    clear_fcbs
        mov     dx, path_buf

.do_exec:
        ; Populate EXEC parameter block
        mov     word [epb_env], 0               ; inherit parent environment
        mov     word [epb_tail_off], child_tail
        mov     [epb_tail_seg], cs
        mov     word [epb_fcb1_off], fcb1
        mov     [epb_fcb1_seg], cs
        mov     word [epb_fcb2_off], fcb2
        mov     [epb_fcb2_seg], cs

        ; Save program path and record start time once before the loop
        mov     [exec_path], dx
        call    get_csec
        mov     [t0_lo], ax
        mov     [t0_hi], dx

        mov     ax, [repeat_count]
        mov     [iter_left], ax

.exec_loop:
        ; Save SS:SP because MS-DOS 2.x INT 21h/4Bh clobbers all regs incl. SS:SP
        mov     [saved_sp], sp
        mov     [saved_ss], ss

        mov     dx, [exec_path]
        mov     bx, epb
        mov     ax, 4B00h
        int     21h

        cli
        mov     ss, [cs:saved_ss]
        mov     sp, [cs:saved_sp]
        sti
        push    cs
        pop     ds
        push    cs
        pop     es
        jc      .exec_err

        dec     word [iter_left]
        jnz     .exec_loop
        jmp     short .exec_ok

.exec_err:
        ; EXEC failed: AX = DOS error code
        push    ax
        mov     dx, s_err_exec
        call    print_stderr_z
        pop     ax
        call    format_u16_to_err
        mov     dx, s_err_close
        call    print_stderr_z
        mov     ax, 4C01h
        int     21h

.exec_ok:
        ; Capture end time immediately
        call    get_csec
        sub     ax, [t0_lo]
        sbb     dx, [t0_hi]
        jnc     .no_wrap
        ; Wrapped past midnight (+8,640,000 csec = 0x0083D600)
        add     ax, 0D600h
        adc     dx, 0083h
.no_wrap:
        mov     [elapsed_lo], ax
        mov     [elapsed_hi], dx

        ; Fetch last child exit code
        mov     ah, 4Dh
        int     21h
        mov     [child_rc], al

        ; Format output into out_buf
        mov     di, out_buf
        cmp     word [repeat_count], 1
        jne     .fmt_multi

        ; Single run: "\r\nreal\t<m>m<s>.<cc>s\r\n"
        mov     si, s_real_pfx
        call    strcpy
        mov     ax, [elapsed_lo]
        mov     dx, [elapsed_hi]
        call    append_time_csec
        mov     al, CR
        stosb
        mov     al, LF
        stosb
        jmp     .write_out

.fmt_multi:
        ; Multi-run:
        ; "\r\ntotal\t<m>m<s>.<cc>s (<N> runs)\r\navg\t<m>m<s>.<frac>s\r\n"
        mov     si, s_total_pfx
        call    strcpy
        mov     ax, [elapsed_lo]
        mov     dx, [elapsed_hi]
        call    append_time_csec
        mov     si, s_runs_open
        call    strcpy
        mov     ax, [repeat_count]
        call    append_u16
        mov     si, s_runs_close
        call    strcpy

        ; Average line
        mov     si, s_avg_pfx
        call    strcpy
        mov     ax, [elapsed_lo]
        mov     dx, [elapsed_hi]
        cmp     word [repeat_count], 10
        je      .avg_10

        ; /100: DX:AX centiseconds / 100 = DX:AX in 0.0001s units (max 863.9999s)
        mov     bx, 10000
        div     bx                      ; AX = total_sec (0..863), DX = frac4 (0..9999)
        push    dx
        xor     dx, dx
        mov     bx, 60
        div     bx                      ; AX = min (0..14), DX = sec (0..59)
        push    dx
        call    append_u16
        mov     al, 'm'
        stosb
        pop     ax
        call    append_u16
        mov     al, '.'
        stosb
        pop     ax                      ; frac4 (0..9999)
        mov     cx, 4
        call    append_u16_pad
        jmp     short .avg_end

.avg_10:
        ; /10: DX:AX centiseconds / 10 = DX:AX in 0.001s units (max 143m59.999s)
        mov     bx, 60000
        div     bx                      ; AX = min (0..143), DX = rem_ms (0..59999)
        push    ax
        mov     ax, dx
        xor     dx, dx
        mov     bx, 1000
        div     bx                      ; AX = sec (0..59), DX = msec (0..999)
        push    dx
        push    ax
        pop     bx                      ; sec
        pop     cx                      ; msec
        pop     ax                      ; min
        push    cx
        push    bx
        call    append_u16
        mov     al, 'm'
        stosb
        pop     ax
        call    append_u16
        mov     al, '.'
        stosb
        pop     ax                      ; msec (0..999)
        mov     cx, 3
        call    append_u16_pad

.avg_end:
        mov     al, 's'
        stosb
        mov     al, CR
        stosb
        mov     al, LF
        stosb

.write_out:
        ; Write out_buf to STDERR
        mov     cx, di
        sub     cx, out_buf
        mov     dx, out_buf
        mov     bx, STDERR
        mov     ah, 40h
        int     21h

        ; Exit with child's return code
        mov     al, [child_rc]
        mov     ah, 4Ch
        int     21h

; ---------------------------------------------------------------- Subroutines

; skip_ws: advances SI past spaces and tabs.
skip_ws:
        mov     al, [si]
        cmp     al, ' '
        je      .next
        cmp     al, 9
        je      .next
        ret
.next:
        inc     si
        jmp     short skip_ws

; is_delim: returns ZF=1 if AL is space, tab, or NUL.
is_delim:
        or      al, al
        jz      .yes
        cmp     al, ' '
        je      .yes
        cmp     al, 9
.yes:
        ret

; append_time_csec: formats DX:AX (0..8,639,999 csec) as "<m>m<s>.<cc>s" at ES:DI.
append_time_csec:
        mov     bx, 6000
        div     bx                      ; AX = min (0..1439), DX = rem (0..5999)
        push    ax
        mov     ax, dx
        xor     dx, dx
        mov     bx, 100
        div     bx                      ; AX = sec (0..59), DX = csec (0..99)
        push    dx
        push    ax
        pop     bx                      ; sec
        pop     cx                      ; csec
        pop     ax                      ; min
        push    cx
        push    bx
        call    append_u16
        mov     al, 'm'
        stosb
        pop     ax
        call    append_u16
        mov     al, '.'
        stosb
        pop     ax
        mov     cx, 2
        call    append_u16_pad
        mov     al, 's'
        stosb
        ret

; append_u16_pad: appends AX as exactly CX zero-padded decimal digits to ES:DI.
append_u16_pad:
        mov     bx, 10
        mov     si, cx
.div:
        xor     dx, dx
        div     bx
        push    dx
        loop    .div
        mov     cx, si
.out:
        pop     ax
        add     al, '0'
        stosb
        loop    .out
        ret

; resolve_direct:
; Tries to locate cmd_name as a .COM or .EXE file.
; On success: CF=0 and path_buf holds the NUL-terminated path.
; On failure: CF=1 (caller should fall back to COMSPEC /C).
resolve_direct:
        cmp     byte [has_ext], 0
        je      .no_ext

        ; Explicit extension: only allow .COM or .EXE (never EXEC .BAT directly!)
        mov     si, [ext_ptr]
        mov     di, s_ext_com + 1       ; "COM"
        call    stricmp
        je      .ext_ok
        mov     si, [ext_ptr]
        mov     di, s_ext_exe + 1       ; "EXE"
        call    stricmp
        jne     .fail

.ext_ok:
        ; Check as-is (current dir or explicit path)
        mov     si, cmd_name
        mov     di, path_buf
        call    strcpy
        call    file_exists
        jnc     .ok

        ; If no path separator, also search PATH
        cmp     byte [has_path], 0
        jne     .fail
        call    search_path_ext
        ret

.no_ext:
        ; Check current dir (or explicit path) with .COM then .EXE
        mov     si, s_ext_com
        call    try_cmd_with_ext
        jnc     .ok
        mov     si, s_ext_exe
        call    try_cmd_with_ext
        jnc     .ok

        ; If explicit path was given, don't search PATH
        cmp     byte [has_path], 0
        jne     .fail

        ; Search PATH for .COM then .EXE in each directory
        call    search_path_noext
        ret

.ok:
        clc
        ret
.fail:
        stc
        ret

; try_cmd_with_ext:
; Builds path_buf = cmd_name + [SI] and checks file_exists.
try_cmd_with_ext:
        push    si
        mov     si, cmd_name
        mov     di, path_buf
        call    strcpy
        pop     si
        call    strcpy                  ; appends extension at DI
        call    file_exists
        ret

; search_path_ext:
; Searches PATH entries for <dir>\<cmd_name> (cmd_name already has ext).
search_path_ext:
        mov     si, s_env_path
        call    find_env
        jc      .fail
        ; ES:DI points to PATH value
.next_dir:
        cmp     byte [es:di], 0
        je      .fail
        call    build_path_prefix       ; advances ES:DI past ';', returns BX=end in path_buf
        jc      .next_dir               ; empty entry
        push    es
        push    di
        push    cs
        pop     es
        mov     di, bx
        mov     si, cmd_name
        call    strcpy_bounded
        jc      .skip_entry
        call    file_exists
        jnc     .found
.skip_entry:
        pop     di
        pop     es
        jmp     short .next_dir
.found:
        pop     di
        pop     es
        push    cs
        pop     es
        clc
        ret
.fail:
        push    cs
        pop     es
        stc
        ret

; search_path_noext:
; Searches PATH entries for <dir>\<cmd_name>.COM then <dir>\<cmd_name>.EXE.
search_path_noext:
        mov     si, s_env_path
        call    find_env
        jc      .fail
.next_dir:
        cmp     byte [es:di], 0
        je      .fail
        call    build_path_prefix
        jc      .next_dir
        push    es
        push    di
        push    cs
        pop     es
        ; Try .COM
        mov     di, bx
        mov     si, cmd_name
        call    strcpy_bounded
        jc      .skip_entry
        mov     si, s_ext_com
        call    strcpy_bounded
        jc      .skip_entry
        call    file_exists
        jnc     .found
        ; Try .EXE
        mov     di, bx
        mov     si, cmd_name
        call    strcpy_bounded
        jc      .skip_entry
        mov     si, s_ext_exe
        call    strcpy_bounded
        jc      .skip_entry
        call    file_exists
        jnc     .found
.skip_entry:
        pop     di
        pop     es
        jmp     short .next_dir
.found:
        pop     di
        pop     es
        push    cs
        pop     es
        clc
        ret
.fail:
        push    cs
        pop     es
        stc
        ret

; build_path_prefix:
; Copies one ';'-delimited entry from ES:DI into DS:path_buf, appending '\'
; if needed. Advances ES:DI past ';' (or to NUL).
; Returns CF=1 if entry was empty, else CF=0 and BX = pointer to NUL in path_buf.
build_path_prefix:
        mov     bx, path_buf
        xor     cx, cx
.loop:
        mov     al, [es:di]
        or      al, al
        jz      .end_entry
        inc     di
        cmp     al, ';'
        je      .end_entry
        cmp     cx, 90
        jae     .loop
        mov     [bx], al
        inc     bx
        inc     cx
        jmp     short .loop
.end_entry:
        jcxz    .empty
        ; Append '\' if last char is not '\' or ':'
        mov     al, [bx - 1]
        cmp     al, '\'
        je      .done
        cmp     al, ':'
        je      .done
        mov     byte [bx], '\'
        inc     bx
.done:
        mov     byte [bx], 0
        clc
        ret
.empty:
        stc
        ret

; find_comspec:
; Copies COMSPEC value from environment into path_buf, or "A:\COMMAND.COM".
find_comspec:
        mov     si, s_env_comspec
        call    find_env
        jc      .default
        mov     bx, path_buf
        xor     cx, cx
.copy:
        mov     al, [es:di]
        or      al, al
        jz      .done
        cmp     cx, 126
        jae     .done
        mov     [bx], al
        inc     di
        inc     bx
        inc     cx
        jmp     short .copy
.done:
        mov     byte [bx], 0
        push    cs
        pop     es
        ret
.default:
        push    cs
        pop     es
        mov     si, s_def_comspec
        mov     di, path_buf
        call    strcpy
        ret

; find_env:
; Searches PSP environment block [2Ch] for NUL-terminated prefix at DS:SI
; (e.g. "PATH="). Case-insensitive on the key.
; On success: CF=0, ES:DI points to value right after '='.
; On failure: CF=1, ES=CS.
find_env:
        mov     ax, [2Ch]
        or      ax, ax
        jz      .not_found
        mov     es, ax
        xor     di, di
.next_var:
        cmp     byte [es:di], 0
        je      .not_found
        push    si
        push    di
.cmp_loop:
        lodsb
        or      al, al
        jz      .matched
        mov     ah, [es:di]
        inc     di
        ; Uppercase AH
        cmp     ah, 'a'
        jb      .no_up
        cmp     ah, 'z'
        ja      .no_up
        sub     ah, 32
.no_up:
        cmp     al, ah
        je      .cmp_loop
        ; Mismatch: skip to next NUL
        pop     di
        pop     si
.skip_var:
        cmp     byte [es:di], 0
        je      .after_nul
        inc     di
        jmp     short .skip_var
.after_nul:
        inc     di
        jmp     short .next_var
.matched:
        add     sp, 4                   ; discard saved SI, DI; ES:DI = value
        clc
        ret
.not_found:
        push    cs
        pop     es
        stc
        ret

; file_exists:
; Checks if DS:path_buf is an existing regular file (not dir/volume).
; Returns CF=0 if exists, CF=1 otherwise.
file_exists:
        mov     dx, path_buf
        mov     ax, 4300h
        int     21h
        jc      .no
        test    cx, 18h                 ; volume label (08h) or directory (10h)
        jnz     .no
        clc
        ret
.no:
        stc
        ret

; parse_fcbs:
; Populates fcb1 and fcb2 from child_tail + 1 using INT 21h/29h.
parse_fcbs:
        call    clear_fcbs
        mov     si, child_tail + 1
        mov     di, fcb1
        mov     ax, 2901h
        int     21h
        mov     di, fcb2
        mov     ax, 2901h
        int     21h
        ret

clear_fcbs:
        mov     di, fcb1
        xor     al, al
        mov     cx, 37 * 2
        rep     stosb
        ret

; strcpy: copies NUL-terminated DS:SI to ES:DI, leaving DI pointing at NUL.
strcpy:
        lodsb
        stosb
        or      al, al
        jnz     strcpy
        dec     di
        ret

; strcpy_bounded: copies DS:SI to ES:DI without exceeding path_buf_end - 1.
; Leaves DI pointing at NUL. Returns CF=1 on overflow.
strcpy_bounded:
.loop:
        cmp     di, path_buf_end - 1
        jae     .overflow
        lodsb
        stosb
        or      al, al
        jnz     .loop
        dec     di
        clc
        ret
.overflow:
        stc
        ret

; stricmp: case-insensitive compare of NUL-terminated DS:SI and DS:DI.
; Returns ZF=1 if equal.
stricmp:
.loop:
        mov     al, [si]
        mov     ah, [di]
        cmp     al, 'a'
        jb      .al_ok
        cmp     al, 'z'
        ja      .al_ok
        sub     al, 32
.al_ok:
        cmp     ah, 'a'
        jb      .ah_ok
        cmp     ah, 'z'
        ja      .ah_ok
        sub     ah, 32
.ah_ok:
        cmp     al, ah
        jne     .done
        or      al, al
        jz      .done
        inc     si
        inc     di
        jmp     short .loop
.done:
        ret

; get_csec: returns current time of day in centiseconds in DX:AX (INT 21h/2Ch).
get_csec:
        mov     ah, 2Ch
        int     21h                     ; CH=hr, CL=min, DH=sec, DL=csec
        push    dx
        mov     al, ch
        mov     ah, 0
        mov     bx, 60
        mul     bx
        mov     bl, cl
        mov     bh, 0
        add     ax, bx                  ; AX = total minutes (0..1439)
        mov     bx, 60
        mul     bx                      ; DX:AX = total seconds (0..86340)
        pop     bx                      ; BH=sec, BL=csec
        push    bx
        mov     bl, bh
        mov     bh, 0
        add     ax, bx
        adc     dx, 0                   ; DX:AX = total seconds
        mov     cx, dx
        mov     bx, 100
        mul     bx                      ; DX:AX = low * 100
        push    ax
        push    dx
        mov     ax, cx
        mul     bx                      ; AX = high * 100
        pop     dx
        add     dx, ax
        pop     ax
        pop     bx
        mov     bh, 0
        add     ax, bx
        adc     dx, 0
        ret

; append_u16: appends unsigned 16-bit AX in decimal to ES:DI.
append_u16:
        mov     bx, 10
        xor     cx, cx
.div:
        xor     dx, dx
        div     bx
        push    dx
        inc     cx
        or      ax, ax
        jnz     .div
.out:
        pop     ax
        add     al, '0'
        stosb
        loop    .out
        ret

; format_u16_to_err: prints unsigned 16-bit AX in decimal to STDERR.
format_u16_to_err:
        mov     di, out_buf
        call    append_u16
        mov     cx, di
        sub     cx, out_buf
        mov     dx, out_buf
        mov     bx, STDERR
        mov     ah, 40h
        int     21h
        ret

; print_stderr_z: prints NUL-terminated string at DS:DX to STDERR (handle 2).
print_stderr_z:
        mov     si, dx
        xor     cx, cx
.len:
        cmp     byte [si], 0
        je      .write
        inc     si
        inc     cx
        jmp     short .len
.write:
        mov     bx, STDERR
        mov     ah, 40h
        int     21h
        ret

; ---------------------------------------------------------------- Data

s_usage         db  "Usage: BENCH [/10 | /100] command [args...]", CR, LF, 0
s_err_mem       db  "BENCH: memory resize failed", CR, LF, 0
s_err_exec      db  "BENCH: exec failed (err ", 0
s_err_close     db  ")", CR, LF, 0
s_real_pfx      db  CR, LF, "real", 9, 0
s_total_pfx     db  CR, LF, "total", 9, 0
s_runs_open     db  " (", 0
s_runs_close    db  " runs)", CR, LF, 0
s_avg_pfx       db  "avg", 9, 0
s_slash_c       db  " /C "
s_ext_com       db  ".COM", 0
s_ext_exe       db  ".EXE", 0
s_env_path      db  "PATH=", 0
s_env_comspec   db  "COMSPEC=", 0
s_def_comspec   db  "A:\COMMAND.COM", 0

; ---------------------------------------------------------------- BSS-like storage

saved_sp        dw  0
saved_ss        dw  0
t0_lo           dw  0
t0_hi           dw  0
elapsed_lo      dw  0
elapsed_hi      dw  0
repeat_count    dw  1
iter_left       dw  0
exec_path       dw  0
full_cmd_ptr    dw  0
args_ptr        dw  0
ext_ptr         dw  0
has_path        db  0
has_ext         db  0
child_rc        db  0

; EXEC Parameter Block (14 bytes)
epb:
epb_env         dw  0
epb_tail_off    dw  0
epb_tail_seg    dw  0
epb_fcb1_off    dw  0
epb_fcb1_seg    dw  0
epb_fcb2_off    dw  0
epb_fcb2_seg    dw  0

raw_tail        times 128 db 0
cmd_name        times 64  db 0
path_buf        times 128 db 0
path_buf_end:
child_tail      times 128 db 0
fcb1            times 37  db 0
fcb2            times 37  db 0
out_buf         times 80  db 0

                align 2
                times 256 db 0
stack_top:
prog_end:
