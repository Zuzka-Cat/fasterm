; Replies to the queries current programs send, plus OSC colors/clipboard.
; Each reply is built at r15 in reply_buf and written in one piece.

reply_begin:                      ; ESC [
  lea r15,[reply_buf]
  mov word [r15],5b1bh
  add r15,2
  ret
reply_send:
  lea rsi,[reply_buf]
  mov rdx,r15
  sub rdx,rsi
  jmp pty_write
; al=separator, edx=value
reply_param:
  mov [r15],al
  inc r15
  mov eax,edx
  jmp append_dec

report_cursor:                    ; CSI 6 n, CSI ? 6 n
  call reply_begin
  cmp byte [csi_private],0
  je .row
  mov byte [r15],'?'
  inc r15
.row:
  mov eax,[cursor_y]
  inc eax
  call append_dec
  mov edx,[cursor_x]
  inc edx
  mov al,';'
  call reply_param
  mov byte [r15],'R'
  inc r15
  jmp reply_send

; CSI 14/16/18 t: text area and cell size, used to scale images.
report_size:
  mov eax,[csi_args]
  mov ecx,[rows]
  mov edx,[cols]
  mov edi,8
  cmp eax,18
  je .send
  mov edi,4
  imul ecx,[cell_h]
  imul edx,[cell_w]
  cmp eax,14
  je .send
  mov edi,6
  mov ecx,[cell_h]
  mov edx,[cell_w]
  cmp eax,16
  jne .done
.send:
  push rdx
  push rcx
  call reply_begin
  mov eax,edi
  call append_dec
  pop rdx
  mov al,';'
  call reply_param
  pop rdx
  mov al,';'
  call reply_param
  mov byte [r15],'t'
  inc r15
  jmp reply_send
.done:
  ret

report_kitty_flags:
  call reply_begin
  mov byte [r15],'?'
  inc r15
  call kitty_flags
  mov eax,edx
  call append_dec
  mov byte [r15],'u'
  inc r15
  jmp reply_send

; DECRQM: 1=set, 2=reset, 0=not recognized.
report_mode:
  mov eax,[csi_args]
  xor r8d,r8d
  cmp byte [csi_private],0
  jne .private
  cmp eax,4
  jne .reply
  mov r8d,2
  cmp byte [insert_mode],0
  je .reply
  mov r8d,1
  jmp .reply
.private:
  lea rsi,[mode_table]
.find:
  mov ecx,[rsi]
  test ecx,ecx
  jz .reply
  cmp ecx,eax
  je .found
  add rsi,16
  jmp .find
.found:
  mov rdx,[rsi+8]
  mov r8d,2
  mov cl,[rdx]
  cmp cl,[rsi+4]
  jne .reply
  mov r8d,1
.reply:
  push r8
  call reply_begin
  cmp byte [csi_private],0
  je .number
  mov byte [r15],'?'
  inc r15
.number:
  mov eax,[csi_args]
  call append_dec
  pop rdx
  mov al,';'
  call reply_param
  mov word [r15],'$y'
  add r15,2
  jmp reply_send

; CSI with an intermediate byte.
csi_intermediate:
  mov ah,[csi_inter]
  cmp ax,'q '
  je .cursor_style
  cmp ax,'p!'
  je soft_reset
  cmp ax,'p$'
  je report_mode
if defined SCREEN_CHECKSUM
  cmp ax,'y*'
  je report_checksum
end if
  ret
.cursor_style:
  cmp byte [csi_private],0
  jne .done
  mov eax,[csi_args]              ; 0-2 block, 3-4 underline, 5-6 bar
  cmp eax,6
  ja .done
  xor ecx,ecx
  cmp eax,3
  jb .set
  inc ecx
  cmp eax,5
  jb .set
  inc ecx
.set:
  mov [cursor_style],cl
  mov eax,[cursor_y]
  jmp force_row
.done:
  ret

if defined SCREEN_CHECKSUM
; DECRQCRA for one cell. It lets any program read the screen, so it exists
; only in the build that tests/run_esctest.py uses.
report_checksum:
  mov eax,[csi_args+8]
  dec eax
  call rowaddr
  mov edx,[csi_args+12]
  mov edi,[rax+rdx*CELL_BYTES-CELL_BYTES+Cell.codepoint]
  test edi,edi
  jnz .value
  mov edi,' '
.value:
  push rdi
  lea r15,[reply_buf]
  mov word [r15],501bh            ; ESC P
  add r15,2
  mov eax,[csi_args]
  call append_dec
  mov word [r15],'!~'
  add r15,2
  pop rdi
  mov eax,edi
  shr eax,8
  call append_hex
  mov eax,edi
  call append_hex
  mov word [r15],5c1bh
  add r15,2
  jmp reply_send
end if

soft_reset:
  mov dword [cursor_show],1
  mov byte [insert_mode],0
  mov byte [app_cursor],0
  mov byte [dec_graphics],0
  mov dword [wrap_enable],1
  mov dword [curattr],STYLE_DEFAULT
  mov dword [top],0
  mov eax,[rows]
  dec eax
  mov [bottom],eax
  call reset_saved_cursor
  mov eax,[cursor_y]
  jmp force_row

reset_saved_cursor:
  mov dword [saved_x],0
  mov dword [saved_y],0
  mov dword [saved_attr],STYLE_DEFAULT
  mov byte [saved_graphics],0
  ret

save_cursor:
  mov eax,[cursor_x]
  mov [saved_x],eax
  mov eax,[cursor_y]
  mov [saved_y],eax
  mov eax,[curattr]
  mov [saved_attr],eax
  mov al,[dec_graphics]
  mov [saved_graphics],al
  ret

restore_cursor:
  mov eax,[saved_x]
  mov [cursor_x],eax
  mov eax,[saved_y]
  mov [cursor_y],eax
  mov eax,[saved_attr]
  mov [curattr],eax
  mov al,[saved_graphics]
  mov [dec_graphics],al
  jmp clamp_cursor                ; the window may have shrunk since the save

reset_tabs:
  xor ecx,ecx
.loop:
  test ecx,7
  setz [tab_stops+rcx]
  inc ecx
  cmp ecx,MAXCOL
  jb .loop
  ret

; Move eax tab stops forward / backward.
tab_forward:
  mov edx,[cursor_x]
  mov ecx,[cols]
  dec ecx
.next:
  cmp edx,ecx
  jge .done
  inc edx
  cmp byte [tab_stops+rdx],0
  je .next
  dec eax
  jnz .next
.done:
  mov [cursor_x],edx
  ret
tab_backward:
  mov edx,[cursor_x]
.next:
  test edx,edx
  jle .done
  dec edx
  cmp byte [tab_stops+rdx],0
  je .next
  dec eax
  jnz .next
.done:
  mov [cursor_x],edx
  mov byte [wrap_next],0
  ret

; al -> two hex digits at r15
append_hex:
  mov edx,eax
  shr al,4
  and dl,15
  cmp al,10
  jb .high
  add al,'a'-'0'-10
.high:
  add al,'0'
  mov [r15],al
  cmp dl,10
  jb .low
  add dl,'a'-'0'-10
.low:
  add dl,'0'
  mov [r15+1],dl
  add r15,2
  ret

; A complete OSC string is in osc_buffer, NUL terminated. bl is the byte that
; ended it (BEL or '\'); replies use the same terminator.
osc_execute:
  lea rsi,[osc_buffer]
  xor eax,eax
.number:
  movzx ecx,byte [rsi]
  sub ecx,'0'
  cmp ecx,9
  ja .numbered
  imul eax,10
  add eax,ecx
  inc rsi
  cmp eax,1000
  jb .number
.numbered:
  cmp byte [rsi],';'
  jne .done
  inc rsi
  cmp eax,2
  je .title
  test eax,eax
  jz .title
  cmp eax,52
  je osc_clipboard
  mov edi,STYLE_DEFAULT
  cmp eax,10                      ; foreground
  je .color
  xor edi,edi
  cmp eax,11                      ; background
  je .color
  mov edi,15
  cmp eax,12                      ; cursor
  je .color
  cmp eax,4
  jne .done
  ; 4 ; index ; ?
  xor edi,edi
.index:
  movzx ecx,byte [rsi]
  sub ecx,'0'
  cmp ecx,9
  ja .indexed
  imul edi,10
  add edi,ecx
  inc rsi
  cmp edi,255
  jbe .index
  ret
.indexed:
  cmp byte [rsi],';'
  jne .done
  inc rsi
.color:
  ; Queries only: programs use them to detect a dark background.
  cmp word [rsi],'?'
  jne .done
  lea r15,[reply_buf]
  mov word [r15],5d1bh            ; ESC ]
  add r15,2
  push rdi
  call append_dec
  pop rdi
  cmp word [osc_buffer],'4;'
  jne .spec
  push rdi
  mov edx,edi
  mov al,';'
  call reply_param
  pop rdi
.spec:
  mov dword [r15],';rgb'
  add r15,4
  call color_rgb
  mov r8d,eax
  mov r9d,3
  mov cl,':'
.component:
  mov [r15],cl
  inc r15
  mov eax,r8d
  shr eax,16
  call append_hex
  mov eax,r8d
  shr eax,16
  call append_hex
  shl r8d,8
  mov cl,'/'
  dec r9d
  jnz .component
  cmp bl,7
  je .bell
  mov word [r15],5c1bh
  add r15,2
  jmp reply_send
.bell:
  mov byte [r15],7
  inc r15
  jmp reply_send
.title:
  mov rdi,[dpy]
  mov rsi,[win]
  lea rdx,[title]
  ccall XStoreName
.done:
  ret

; OSC 52 ; selection ; base64: copy, e.g. from vim or tmux over ssh.
; Reading the clipboard back is deliberately not offered.
osc_clipboard:
  cmp dword [osc_len],OSC_CAP
  jae .done                       ; truncated
.selection:
  mov al,[rsi]
  inc rsi
  test al,al
  jz .done
  cmp al,';'
  jne .selection
  lea rdi,[clip_buffer]
  lea r10,[clip_buffer+CLIPCAP]
  xor edx,edx                     ; bit accumulator
  xor ecx,ecx                     ; bits held
.char:
  movzx eax,byte [rsi]
  inc rsi
  test eax,eax
  jz .decoded
  cmp eax,'='
  je .decoded
  mov r8d,62
  cmp eax,'+'
  je .sextet
  inc r8d
  cmp eax,'/'
  je .sextet
  lea r8d,[rax-'0'+52]
  cmp eax,'0'
  jb .done
  cmp eax,'9'
  jbe .sextet
  lea r8d,[rax-'A']
  cmp eax,'A'
  jb .done
  cmp eax,'Z'
  jbe .sextet
  lea r8d,[rax-'a'+26]
  cmp eax,'a'
  jb .done
  cmp eax,'z'
  ja .done                        ; invalid (or a '?' query): no change
.sextet:
  shl edx,6
  or edx,r8d
  add ecx,6
  cmp ecx,8
  jb .char
  sub ecx,8
  cmp rdi,r10
  jae .done
  mov eax,edx
  shr eax,cl
  mov [rdi],al
  inc rdi
  jmp .char
.decoded:
  lea rax,[clip_buffer]
  sub rdi,rax
  jz .done
  mov [clip_len],edi
  xor ecx,ecx                     ; CurrentTime
  jmp publish_clipboard
.done:
  ret
