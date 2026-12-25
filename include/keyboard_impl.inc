; Keyboard input: X input method (dead keys, Compose, CJK), xterm-compatible
; encodings, and the kitty keyboard protocol's "disambiguate" level.
; References: xterm ctlseqs "PC-Style Function Keys" and
; https://sw.kovidgoyal.net/kitty/keyboard-protocol/

MOD_SHIFT = 1                    ; encoded in reports as 1+bits
MOD_ALT   = 2
MOD_CTRL  = 4
MOD_SUPER = 8
KITTY_FLAGS_SUPPORTED = 1        ; disambiguate escape codes
KITTY_STACK_DEPTH = 8

; Opened on the first key press: the first frame never waits for it.
open_input_method:
  mov byte [xim_tried],1
  lea rdi,[empty]
  ccall XSetLocaleModifiers
  call .open
  test rax,rax
  jnz .opened
  ; XMODIFIERS may name a server that is not running; Compose still works.
  lea rdi,[im_none]
  ccall XSetLocaleModifiers
  call .open
  test rax,rax
  jz .done
.opened:
  mov [xim],rax
  mov rdi,rax
  lea rsi,[im_destroy_name]
  lea rdx,[im_destroy_callback]
  xor ecx,ecx
  xor eax,eax
  ccall XSetIMValues
  mov rdi,[xim]
  lea rsi,[ic_style_name]
  mov edx,408h                   ; XIMPreeditNothing + XIMStatusNothing
  lea rcx,[ic_client_name]
  mov r8,[win]
  lea r9,[ic_focus_name]
  mov [stack_save],rsp
  and rsp,-16
  sub rsp,16
  mov [rsp],r8
  mov qword [rsp+8],0
  xor eax,eax
  call XCreateIC
  mov rsp,[stack_save]
  mov [xic],rax
  test rax,rax
  jz .done
  mov rdi,rax
  ccall XSetICFocus
.done:
  ret
.open:
  mov rdi,[dpy]
  xor esi,esi
  xor edx,edx
  xor ecx,ecx
  ccall XOpenIM
  ret

; The input method server went away: Xlib has already freed both handles.
input_method_destroyed:
  mov qword [xim],0
  mov qword [xic],0
  mov byte [xim_tried],0
  ret

; XLookupString yields Latin-1, and nothing for Unicode keysyms; the PTY
; expects UTF-8. ebx = byte count in keybuf, updated on return.
key_text_utf8:
  cmp ebx,1
  jg .done
  je .latin1
  mov edi,dword [keysym]
  sub edi,1000100h              ; keysym = 01000000h + codepoint (>= 100h)
  cmp edi,10ffffh-100h
  ja .done
  add edi,100h
  jmp .encode
.latin1:
  movzx edi,byte [keybuf]
  cmp edi,80h
  jb .done
.encode:
  push r15
  lea r15,[keybuf]
  call utf8_append
  lea rax,[keybuf]
  sub r15,rax
  mov ebx,r15d
  pop r15
.done:
  ret

handle_key:
  mov qword [keysym],0
  cmp qword [xic],0
  je .plain_lookup
  mov rdi,[xic]
  lea rsi,[event]
  lea rdx,[keybuf]
  mov ecx,128
  lea r8,[keysym]
  lea r9,[key_status]
  ccall Xutf8LookupString
  mov ebx,eax
  mov eax,[key_status]
  cmp eax,2                     ; XLookupChars: text only
  je .no_keysym
  cmp eax,3                     ; XLookupKeySym: no text
  je .no_text
  cmp eax,4                     ; XLookupBoth
  je .looked_up
  ret                           ; nothing, or more text than any key yields
.no_keysym:
  mov qword [keysym],0
  jmp .looked_up
.no_text:
  xor ebx,ebx
  jmp .looked_up
.plain_lookup:
  lea rdi,[event]
  lea rsi,[keybuf]
  mov edx,128
  lea rcx,[keysym]
  xor r8d,r8d
  ccall XLookupString
  mov ebx,eax
  call key_text_utf8
.looked_up:
  mov ecx,dword [event+XKey.state]
  mov [key_state],ecx
  xor eax,eax
  test ecx,ShiftMask
  jz .no_shift
  or eax,MOD_SHIFT
.no_shift:
  test ecx,Mod1Mask
  jz .no_alt
  or eax,MOD_ALT
.no_alt:
  test ecx,ControlMask
  jz .no_ctrl
  or eax,MOD_CTRL
.no_ctrl:
  call kitty_flags
  test edx,edx
  jz .mods_ready                ; legacy encodings have no Super
  test ecx,Mod4Mask
  jz .mods_ready
  or eax,MOD_SUPER
.mods_ready:
  mov [key_mods],eax
  ; Ctrl+Shift+C/V: copy the selection / paste the clipboard.
  cmp eax,MOD_SHIFT+MOD_CTRL
  jne .normal
  mov eax,dword [keysym]
  and eax,0ffffffdfh            ; fold case only: FF56h (Page Down) is not 'V'
  cmp eax,'C'
  je copy_clipboard
  cmp eax,'V'
  je request_paste
.normal:
  mov eax,dword [keysym]
  cmp eax,XK_Escape
  je .escape
  cmp eax,XK_Return
  je .return
  cmp eax,XK_KP_Enter
  je .return
  cmp eax,XK_BackSpace
  je .backspace
  cmp eax,XK_Tab
  je .tab
  cmp eax,XK_ISO_Left_Tab
  je .tab
  lea rsi,[key_table]
.find:
  movzx ecx,word [rsi]
  test ecx,ecx
  jz .text
  cmp ecx,eax
  je .found
  add rsi,4
  jmp .find
.found:
  movzx edi,byte [rsi+2]        ; parameter number
  movzx esi,byte [rsi+3]        ; final byte
  cmp byte [altscreen],0
  jne key_function
  ; The main screen's scrollback uses Page Up/Down and Shift+Home/End.
  cmp edi,5
  je .page_up
  cmp edi,6
  je .page_down
  test dword [key_mods],MOD_SHIFT
  jz key_function
  cmp esi,'H'
  je .oldest
  cmp esi,'F'
  jne key_function
  mov edi,-1000000
  jmp view_scroll
.oldest:
  mov edi,[histcount]
  jmp view_scroll
.page_up:
  test dword [key_mods],MOD_CTRL
  jnz key_function
  mov edi,[rows]
  sub edi,2
  jg view_scroll
  mov edi,1
  jmp view_scroll
.page_down:
  test dword [key_mods],MOD_CTRL
  jnz key_function
  mov edi,2
  sub edi,[rows]
  jl view_scroll
  mov edi,-1
  jmp view_scroll

.escape:
  mov eax,27
  mov edi,27
  call kitty_flags
  test edx,edx
  jnz key_csi_u                 ; never confusable with the start of a sequence
  jmp .control
.return:
  mov eax,13
  mov edi,13
  jmp .control_or_csi_u
.backspace:
  mov eax,127
  mov edi,127
  test dword [key_mods],MOD_CTRL
  jz .control_or_csi_u
  mov eax,8
  jmp .control_or_csi_u
.tab:
  mov eax,9
  mov edi,9
  call kitty_flags
  test edx,edx
  jnz .control_or_csi_u
  test dword [key_mods],MOD_SHIFT
  jz .control
  lea rsi,[seq_backtab]
  mov edx,seq_backtab_len
  jmp key_escape
.control_or_csi_u:
  ; Unmodified Enter, Tab and Backspace stay usable after a crashed program.
  cmp dword [key_mods],0
  je .control
  call kitty_flags
  test edx,edx
  jnz key_csi_u
.control:
  mov [keybuf],al
  mov ebx,1
  jmp .send_text

.text:
  test dword [key_mods],MOD_ALT+MOD_CTRL+MOD_SUPER
  jz .send_plain
  call kitty_flags
  test edx,edx
  jz .legacy_text
  ; Report the key without Shift applied, as its Unicode codepoint.
  mov rdi,[dpy]
  mov esi,dword [event+XKey.keycode]
  mov edx,[key_state]
  shr edx,13                    ; active XKB layout
  and edx,3
  xor ecx,ecx
  ccall XkbKeycodeToKeysym
  mov edi,eax
  cmp eax,1000100h
  jb .latin_key
  sub edi,1000000h
  cmp edi,10ffffh
  jbe key_csi_u
  jmp .legacy_text
.latin_key:
  sub eax,20h
  cmp eax,0ffh-20h
  jbe key_csi_u
.legacy_text:
  ; xterm maps Ctrl+? to DEL.
  cmp ebx,1
  jne .send_text
  cmp byte [keybuf],'?'
  jne .send_text
  test dword [key_mods],MOD_CTRL
  jz .send_text
  mov byte [keybuf],127
.send_text:
  test dword [key_mods],MOD_ALT
  jz .send_plain
  test ebx,ebx
  jle .done
  ; One write, so a reader never sees a lone ESC.
  lea rsi,[keybuf]
  lea rdi,[key_out+1]
  mov byte [rdi-1],27
  mov ecx,ebx
  rep movsb
  lea rsi,[key_out]
  lea edx,[rbx+1]
  jmp key_escape
.send_plain:
  test ebx,ebx
  jle .done
  lea rsi,[keybuf]
  mov edx,ebx
  jmp key_escape
.done:
  ret

; edx = active kitty keyboard flags; every other register is preserved.
kitty_flags:
  movzx edx,byte [kitty_state]
  movzx edx,byte [kitty_state+1+rdx]
  ret

; Report codepoint edi and the modifiers: CSI code ; mods u
key_csi_u:
  mov esi,'u'
  jmp key_function.numbered

; edi=parameter number, esi=final byte ('~' or a letter).
key_function:
  cmp esi,'~'
  je .numbered
  call kitty_flags
  cmp dword [key_mods],0
  jne .modified
  mov eax,esi
  mov byte [key_out],27
  mov byte [key_out+1],'['
  mov [key_out+2],al
  test edx,edx
  jnz .kitty_plain
  cmp eax,'P'                   ; F1..F4 are always SS3
  jae .ss3
  cmp byte [app_cursor],0
  je .send_short
.ss3:
  mov byte [key_out+1],'O'
.send_short:
  lea rsi,[key_out]
  mov edx,3
  jmp key_escape
.modified:
  test edx,edx
  jz .numbered
.kitty_plain:
  ; CSI R is a cursor position report, so the protocol moves F3 to 13~.
  cmp esi,'R'
  jne .kitty_letter
  mov edi,13
  mov esi,'~'
  jmp .numbered
.kitty_letter:
  cmp dword [key_mods],0
  je .send_short
.numbered:
  push r15
  push rsi
  lea r15,[key_out]
  mov word [r15],5b1bh          ; ESC [
  add r15,2
  mov eax,edi
  call append_dec
  mov eax,[key_mods]
  test eax,eax
  jz .final
  mov byte [r15],';'
  inc r15
  inc eax
  call append_dec
.final:
  pop rax
  mov [r15],al
  lea rsi,[key_out]
  lea rdx,[r15+1]
  sub rdx,rsi
  pop r15
  jmp key_escape

; CSI = flags ; mode u / CSI > flags u / CSI < count u
kitty_set:
  mov eax,[csi_args]
  and eax,KITTY_FLAGS_SUPPORTED
  movzx edx,byte [kitty_state]
  mov ecx,[csi_args+4]
  cmp ecx,2
  je .add
  cmp ecx,3
  je .remove
  mov [kitty_state+1+rdx],al
  ret
.add:
  or [kitty_state+1+rdx],al
  ret
.remove:
  not eax
  and [kitty_state+1+rdx],al
  ret
kitty_push:
  mov eax,[csi_args]
  and eax,KITTY_FLAGS_SUPPORTED
  movzx edx,byte [kitty_state]
  cmp edx,KITTY_STACK_DEPTH-1
  jb .store
  ; Full: forget the oldest entry.
  lea rsi,[kitty_state+2]
  lea rdi,[kitty_state+1]
  mov ecx,KITTY_STACK_DEPTH-1
  rep movsb
  dec edx
.store:
  inc edx
  mov [kitty_state],dl
  mov [kitty_state+1+rdx],al
  ret
kitty_pop:
  xor edi,edi
  call param1
  movzx edx,byte [kitty_state]
  sub edx,eax
  jns .store
  xor edx,edx
  mov byte [kitty_state+1],0
.store:
  mov [kitty_state],dl
  ret
; Each screen has its own stack, so a full-screen program cannot leak flags.
kitty_swap_screens:
  movdqu xmm0,dqword [kitty_state]
  movdqu xmm1,dqword [kitty_other]
  movdqu dqword [kitty_state],xmm1
  movdqu dqword [kitty_other],xmm0
  ret

handle_focus:
  ; Grabs (a window manager or fasterm-hotkey shortcut) are not focus changes.
  mov ecx,dword [event+40]      ; XFocusChangeEvent.mode
  cmp ecx,1                     ; NotifyGrab
  je .done
  cmp ecx,2                     ; NotifyUngrab
  je .done
  mov ebx,eax
  mov rdi,[xic]
  test rdi,rdi
  jz .report
  cmp ebx,FocusIn
  jne .unfocus
  ccall XSetICFocus
  jmp .report
.unfocus:
  ccall XUnsetICFocus
.report:
  cmp byte [focus_mode],0
  je .done
  lea rsi,[seq_focus_in]
  cmp ebx,FocusIn
  je .write
  lea rsi,[seq_focus_out]
.write:
  mov edx,3
  jmp pty_write
.done:
  ret
