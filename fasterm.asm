; fasterm -- a compact x86-64 terminal emulator for Linux/X11, Flat Assembler syntax.
; Inspired by st's terminal/pty/X11 architecture; independently implemented.
; Build: make (FASM source, linked with X11/Xft/XRender/XRandR libraries)
;
; Deliberate hot-path design:
;   8 bytes/cell, 512-cell stride, 2048-line ring, O(1) full-screen scroll.
;   SSE4.1 ASCII writer, dirty-row drawing, nonblocking PTY batching.
;
format ELF64
include 'include/protocol.inc'
include 'include/sysv64.inc'
include 'include/x11.inc'
include 'include/xrandr.inc'
include 'include/present.inc'
include 'include/cell.inc'
public main
extrn XOpenDisplay
extrn XDefaultScreen
extrn XRootWindow
extrn XDefaultVisual
extrn XDefaultColormap
extrn XCreateSimpleWindow
extrn XSelectInput
extrn XMapWindow
extrn XStoreName
extrn XInternAtom
extrn XSetWMProtocols
extrn XGetWindowAttributes
extrn XNextEvent
extrn XPending
extrn XEventsQueued
extrn XSetErrorHandler
extrn XSetLocaleModifiers
extrn XOpenIM
extrn XSetIMValues
extrn XCreateIC
extrn XSetICFocus
extrn XUnsetICFocus
extrn XFilterEvent
extrn Xutf8LookupString
extrn XkbKeycodeToKeysym
extrn XRefreshKeyboardMapping
extrn XConnectionNumber
extrn XLookupString
extrn XFlush
extrn XSync
extrn XftDrawPicture
extrn XCreatePixmap
extrn XFreePixmap
extrn XDefaultDepth
extrn XGetEventData
extrn XFreeEventData
extrn dlopen
extrn dlsym
extrn dlclose
extrn XRenderFillRectangles
extrn XRRQueryExtension
extrn XRRQueryVersion
extrn XRRSelectInput
extrn XRRGetScreenResourcesCurrent
extrn XRRGetScreenResources
extrn XRRFreeScreenResources
extrn XRRGetCrtcInfo
extrn XRRFreeCrtcInfo
extrn XTranslateCoordinates
extrn XDestroyWindow
extrn XftFontOpenName
extrn pthread_create
extrn pthread_join
extrn FcInit
extrn socket
extrn bind
extrn listen
extrn connect
extrn accept4
extrn getsockopt
extrn send
extrn recv
extrn pipe2
extrn fork
extrn signal
extrn kill
extrn getuid
extrn getpwuid
extrn geteuid
extrn snprintf
extrn getcwd
extrn chdir
extrn strnlen
extrn environ
extrn prctl
extrn XftFontClose
extrn XftDrawCreate
extrn XftDrawDestroy
extrn XftCharExists
extrn XftDrawString32
extrn XftColorAllocValue
extrn XftDrawRect
extrn XftDrawSetClipRectangles
extrn XftDrawSetClip
extrn XftTextExtents32
extrn XSetSelectionOwner
extrn XConvertSelection
extrn XDeleteProperty
extrn XGetWindowProperty
extrn XChangeProperty
extrn XSendEvent
extrn XFree
extrn forkpty
extrn execvp
extrn getenv
extrn setenv
extrn setlocale
extrn ioctl
extrn fcntl
extrn read
extrn write
extrn poll
extrn ppoll
extrn clock_gettime
extrn close
extrn _exit
extrn strcmp
extrn strlen
extrn memcpy
extrn memset
extrn wcwidth
extrn waitpid
extrn malloc
extrn realloc
extrn free
extrn fprintf
extrn stderr
extrn usleep

; All screen cells are {uint32 codepoint, uint32 style}.
; Style: fg index bits 0..11, bg index bits 12..23, and bold, inverse,
; underline and wide-cell flags in bits 24..27; italic uses bit 28. The palette keeps the 256
; xterm entries alongside up to 3840 exact RGB colors per terminal session.
MAXCOL = 512
MAXROW = 256
DEFAULT_COLS = 80
DEFAULT_ROWS = 24
RBITS  = 12
COLBITS = 9                  ; 512 columns per stored row
RING   = 2048
RMASK  = RING-1
ROWB   = MAXCOL*CELL_BYTES  ; 4096 bytes per row; ring stride is fixed
PTY_READ_BYTES = 32768        ; independent of preconnected packet capacity
OSC_CAP = 175500           ; base64 of a full clipboard buffer
MAXCLUSTER = 4096
CLUSTER_CELL = 80000000h  ; codepoint field holds a cluster index instead
SYNC_TIMEOUT_NS = 150000000
CLIPCAP = 131584          ; X11 selection transfer bound; avoid XChangeProperty BadLength
PAD    = 3
if ROWB <> (1 shl RBITS) | MAXCOL <> (1 shl COLBITS)
  display 'Terminal ring and selection-address stride changed',13,10
  err
end if
O_NONBLOCK = 2048
F_GETFL = 3
F_SETFL = 4
TIOCSWINSZ = 5414h
; Optional preconnected launch service: Linux abstract AF_UNIX, AF_UNIX=1.
SOL_SOCKET = 1
SO_PEERCRED = 17
SIGCHLD = 17
SIGTERM = 15
PR_SET_PDEATHSIG = 1

section '.text' executable

main:
  push rbp
  mov rbp,rsp
  mov [cmd_argc],edi
  mov [cmd_argv],rsi
  cmp edi,2
  jl .normal_start
  mov rdi,[rsi+8]
  lea rsi,[opt_stop_server]
  ccall strcmp
  test eax,eax
  jnz .not_stop_server
  call preload_stop_server
  leave
  ret
.not_stop_server:
  mov rax,[cmd_argv]
  mov rdi,[rax+8]
  lea rsi,[opt_server]
  ccall strcmp
  test eax,eax
  jnz .not_server
  call preload_server
  xor eax,eax
  leave
  ret
.not_server:
  mov rax,[cmd_argv]
  mov rdi,[rax+8]
  lea rsi,[opt_client]
  ccall strcmp
  test eax,eax
  jnz .normal_start
  call preload_client
  xor eax,eax
  leave
  ret
.normal_start:
  ; Initialize locale for wchar width only; visual rendering is UTF-32/Xft.
  xor edi,edi
  lea rsi,[locale_utf8]
  ccall setlocale
  test rax,rax
  jnz .locale_ok
  xor edi,edi
  lea rsi,[empty]
  ccall setlocale
.locale_ok:
  ; Start Fontconfig matching before the blocking X11 connection handshake.
  ; The worker calls only Fontconfig; all Xlib/Xft display operations stay
  ; in the main thread (no XInitThreads needed).
  lea rdi,[font_worker_tid]
  xor esi,esi
  lea rdx,[font_match_worker]
  xor ecx,ecx
  ccall pthread_create
  mov [font_worker_status],eax

  xor edi,edi
  ccall XOpenDisplay
  test rax,rax
  jnz .display_ok
  lea rdi,[error_x]
  call fatal
.display_ok:
  mov [dpy],rax
  lea rdi,[x_error]
  ccall XSetErrorHandler
  mov [x_previous_error],rax
  mov rdi,[dpy]
  ccall XDefaultScreen
  mov [screen],eax
  mov rdi,[dpy]
  mov esi,[screen]
  ccall XRootWindow
  mov [root],rax
  mov rdi,[dpy]
  mov esi,[screen]
  ccall XDefaultVisual
  mov [visual],rax
  mov rdi,[dpy]
  mov esi,[screen]
  ccall XDefaultColormap
  mov [cmap],rax

  ; Fontconfig initialization runs concurrently with the X handshake.
  ; Join before calling the unmodified XftFontOpenName path, preserving
  ; XftDefaultSubstitute's per-display settings (DPI, hinting, antialiasing).
  cmp dword [font_worker_status],0
  jne .font_slow
  mov rdi,[font_worker_tid]
  xor esi,esi
  ccall pthread_join
.font_slow:
  mov rdi,[dpy]
  mov esi,[screen]
  lea rdx,[font_spec]
  ccall XftFontOpenName
  test rax,rax
  jnz .font_ok
  lea rdi,[error_font]
  call fatal
.font_ok:
  mov [font],rax
  ; Use the advance of an ASCII character, not max_advance_width:
  ; the latter includes CJK/double-width glyphs and doubles some grids.
  mov rdi,[dpy]
  mov rsi,[font]
  lea rdx,[width_probe]
  mov ecx,1
  lea r8,[width_metrics]
  ccall XftTextExtents32
  movsx eax,word [width_metrics+XGlyphInfo.xOff]
  test eax,eax
  jg .cw_ok
  mov rdx,[font]
  mov eax,[rdx+XftFont.max_advance_width]
  test eax,eax
  jg .cw_ok
  mov eax,8
.cw_ok:
  mov [cell_w],eax
  mov rax,[font]
  mov ecx,[rax+XftFont.ascent]
  mov [ascent],ecx
  add ecx,[rax+XftFont.descent]
  add ecx,2
  mov [cell_h],ecx

  ; Default 80x24, actual dimensions via ConfigureNotify.
  mov dword [cols],DEFAULT_COLS
  mov dword [rows],DEFAULT_ROWS
  mov eax,[cell_w]
  imul eax,DEFAULT_COLS
  add eax,PAD*2
  mov [width],eax
  mov eax,[cell_h]
  imul eax,DEFAULT_ROWS
  add eax,PAD*2
  mov [height],eax

  ; A preconnected worker creates its unmapped window and all Xft/WM state
  ; before accepting a launch.  This moves window creation, resource IDs and
  ; X11 protocol round trips off the per-launch critical path.
  ; XCreateSimpleWindow(dpy, root, x,y,width,height,border,borderPixel,bgPixel)
  mov rdi,[dpy]
  mov rsi,[root]
  xor edx,edx
  xor ecx,ecx
  mov r8d,[width]
  mov r9d,[height]
  mov rax,rsp
  and rsp,-16
  sub rsp,48
  mov qword [rsp],0
  mov qword [rsp+8],0
  mov qword [rsp+16],0x101216 ; default black
  mov [rsp+40],rax
  call XCreateSimpleWindow
  mov rsp,[rsp+40]
  mov [win],rax

  mov rdi,[dpy]
  mov rsi,[win]
  mov edx,KeyPressMask+ButtonPressMask+ButtonReleaseMask+PointerMotionMask+ExposureMask+StructureNotifyMask+PropertyChangeMask+FocusChangeMask
  ccall XSelectInput
  ; Present is optional and dynamically loaded: no C implementation and
  ; no hard dependency on a new shared library. Without Present, draw
  ; directly to the window rather than doing unsynchronized XCopyArea.
  call present_probe
  call recreate_draw_target

  ; WM_DELETE_WINDOW protocol
  mov rdi,[dpy]
  lea rsi,[wm_del_name]
  xor edx,edx
  ccall XInternAtom
  mov [wm_delete],rax
  mov [atom_one],rax
  mov rdi,[dpy]
  mov rsi,[win]
  lea rdx,[atom_one]
  mov ecx,1
  ccall XSetWMProtocols

  mov rdi,[dpy]
  lea rsi,[clipboard_name]
  xor edx,edx
  ccall XInternAtom
  mov [clipboard],rax
  mov rdi,[dpy]
  lea rsi,[utf8_name]
  xor edx,edx
  ccall XInternAtom
  mov [utf8_atom],rax
  mov rdi,[dpy]
  lea rsi,[paste_name]
  xor edx,edx
  ccall XInternAtom
  mov [paste_atom],rax
  mov rdi,[dpy]
  lea rsi,[targets_name]
  xor edx,edx
  ccall XInternAtom
  mov [targets_atom],rax

  mov rdi,[dpy]
  lea rsi,[incr_name]
  xor edx,edx
  ccall XInternAtom
  mov [incr_atom],rax

  ; Prepare first ANSI palette entries lazily (default fg/bg need these).
  mov edi,0
  call ensure_color
  mov edi,7
  call ensure_color
  mov edi,15
  call ensure_color
  mov dword [curattr],7
  mov dword [saved_attr],7
  mov dword [main_saved_attr],7
  call reset_tabs
  mov dword [cursor_show],1
  mov dword [wrap_enable],1
  mov dword [bottom],23
  call invalidate_all

  mov rdi,[dpy]
  mov rsi,[win]
  lea rdx,[title]
  ccall XStoreName
  ; Workers precreate the unmapped X window and the *pty + child process*
  ; while idle.  The pty child accepts the launch request and then execs it;
  ; the X11 parent simply waits for one-byte handoff and maps the window.
  cmp byte [preload_worker],0
  je .activate_window
  mov rdi,[dpy]
  xor esi,esi
  ccall XSync
  ; Record the X fd before forking. The prepared child closes its duplicate.
  mov rdi,[dpy]
  ccall XConnectionNumber
  mov [xfd],eax
  lea rdi,[preload_ready_pipe]
  mov esi,SOCK_CLOEXEC
  ccall pipe2
  test eax,eax
  js .quit
  call spawn_shell
  cmp dword [ptyfd],0
  jl .quit
  ; Only the pre-forked PTY child needs the listener/refill pipe now.
  mov edi,[preload_ready_pipe+4]
  ccall close
  mov edi,[server_pipe+4]
  ccall close
  mov edi,[server_sock]
  ccall close
  mov edi,[preload_ready_pipe]
  lea rsi,[server_handoff]
  mov edx,1
  ccall read
  cmp eax,1
  jne .quit
  mov edi,[preload_ready_pipe]
  ccall close
  ; The terminal window must survive the supervisor's exit.
  mov edi,PR_SET_PDEATHSIG
  xor esi,esi
  ccall prctl
.activate_window:
  mov rdi,[dpy]
  mov rsi,[win]
  ccall XMapWindow

  cmp byte [preload_worker],0
  jne .pty_ready
  call spawn_shell
.pty_ready:
  cmp dword [ptyfd],0
  jl .quit
  mov edi,[ptyfd]
  mov esi,F_GETFL
  ccall fcntl
  or eax,O_NONBLOCK
  mov edx,eax
  mov edi,[ptyfd]
  mov esi,F_SETFL
  ccall fcntl

  mov rdi,[dpy]
  ccall XConnectionNumber
  mov [xfd],eax
  mov eax,[ptyfd]
  mov dword [pollfds+PollFd.fd],eax
  mov word [pollfds+PollFd.events],POLLIN
  mov eax,[xfd]
  mov dword [pollfds+POLLFD_BYTES+PollFd.fd],eax
  mov word [pollfds+POLLFD_BYTES+PollFd.events],POLLIN

  ; Select XRandR CRTC/output change events on the root window. Refresh
  ; rate comes from the *active monitor's mode*, never a hard-coded 60 Hz.
  mov rdi,[dpy]
  mov rsi,[root]
  call randr_watch
  mov [randr_event_base],eax
  mov byte [refresh_pending],2

.event_loop:
  call drain_x_events
  cmp byte [refresh_pending],0
  je .refresh_done
  movzx r9d,byte [refresh_pending]
  mov byte [refresh_pending],0
  cmp dword [randr_event_base],0
  jl .refresh_done                ; extension absent, no speculative clock
  mov rdi,[dpy]
  mov rsi,[root]
  mov rdx,[win]
  mov ecx,[width]
  mov r8d,[height]
  call randr_refresh_interval_ns
  cmp rax,[frame_interval_ns]
  je .refresh_done
  mov [frame_interval_ns],rax
  mov qword [next_frame_ns],0     ; rate/monitor changed: no stale deadline
.refresh_done:
  ; Enable synchronized presentation only when XRandR reports a physical
  ; scanout clock. A virtual X server may advertise Present but never tick.
  cmp byte [present_available],0
  je .present_ready
  cmp byte [present_active],0
  jne .present_ready
  cmp qword [frame_interval_ns],0
  je .present_ready
  mov byte [present_active],1
  call recreate_draw_target
  cmp byte [present_active],0    ; pixmap allocation can fail
  je .present_ready
  call invalidate_all
.present_ready:
  call check_cursor
  cmp byte [dirty_any],0
  je .no_draw
  ; Synchronized output (mode 2026): show nothing until the program finishes
  ; its frame, but never let a stuck one freeze the window.
  cmp byte [sync_mode],0
  je .sync_done
  call frame_clock
  mov rcx,[sync_deadline]
  sub rcx,rax
  jle .sync_expired
  mov qword [frame_wait],0
  mov [frame_wait+8],rcx
  lea rdx,[frame_wait]
  jmp .wait
.sync_expired:
  mov byte [sync_mode],0
.sync_done:
  ; One pending XPresent at most. Parsing PTY output continues but only the
  ; latest state gets drawn after the server releases the previous pixmap.
  cmp byte [present_active],0
  je .software_pace
  cmp byte [present_busy],0
  je .draw_now
  call frame_clock
  sub rax,[present_started_ns]
  cmp rax,500000000             ; lost/unsupported IdleNotify: recover
  jae .present_stalled
  mov qword [frame_wait],0
  mov qword [frame_wait+8],50000000 ; check stalled request every 50ms
  lea rdx,[frame_wait]
  jmp .wait
.present_stalled:
  call present_disable
  jmp .event_loop
.software_pace:
  cmp qword [frame_interval_ns],0
  je .draw_now                   ; no XRandR clock: never assume 60 Hz
  call frame_clock
  cmp rax,[next_frame_ns]
  jae .frame_due
  mov rcx,[next_frame_ns]
  sub rcx,rax
  mov qword [frame_wait],0
  mov [frame_wait+8],rcx        ; nanosecond ppoll timeout
  lea rdx,[frame_wait]
  jmp .wait
.frame_due:
  mov rcx,[frame_interval_ns]
  add rcx,rax
  mov [next_frame_ns],rcx      ; schedule from *start*, not end of draw
.draw_now:
  call render
.no_draw:
  xor edx,edx                  ; no pending frame: block until input
.wait:
  ; Round trips made since the queue was drained (geometry, RandR, fonts) can
  ; leave events inside Xlib. poll() cannot see those, so never sleep on them.
  cmp byte [resize_pending],0
  jne .event_loop
  mov rbx,rdx
  mov rdi,[dpy]
  xor esi,esi                  ; QueuedAlready: no system call
  ccall XEventsQueued
  test eax,eax
  jg .event_loop
  mov rdx,rbx
  lea rdi,[pollfds]
  mov esi,2
  xor ecx,ecx                  ; no signal-mask replacement
  ccall ppoll
  test eax,eax
  js .event_loop
  ; Resume buffered input whenever the PTY becomes writable.
  test word [pollfds+PollFd.revents],POLLOUT
  jz .no_write
  call pty_flush
.no_write:
  ; POLLIN can arrive together with POLLHUP; drain the data before exit.
  test word [pollfds+PollFd.revents],POLLIN
  jnz .read_pty
  test word [pollfds+PollFd.revents],POLLERR+POLLHUP+POLLNVAL
  jnz .quit
  jmp .event_loop
.read_pty:
  ; Drain the PTY; limit to 4 chunks before handling X / drawing.
  mov ebx,4
.read_more:
  mov edi,[ptyfd]
  lea rsi,[iobuf]
  mov edx,PTY_READ_BYTES
  ccall read
  test rax,rax
  jle .read_done
  mov rdi,rax
  lea rsi,[iobuf]
  call feed_bytes
  dec ebx
  jz .event_loop
  jmp .read_more
.read_done:
  test eax,eax
  jz .quit
  ; EAGAIN/EINTR may be retried, but Linux PTYs often return EIO
  ; on a dead child while POLLHUP is asserted.
  test word [pollfds+PollFd.revents],POLLERR+POLLHUP+POLLNVAL
  jnz .quit
  jmp .event_loop
.quit:
  mov edi,[ptyfd]
  ccall close
  mov rdi,[dpy]
  mov rsi,[win]
  ccall XDestroyWindow
  xor eax,eax
  leave
  ret

; Monotonic nanoseconds; used only while a dirty frame needs pacing.
; The event loop continues parsing PTY/X events while waiting for the next
; scanout opportunity instead of submitting frames that cannot be displayed.
frame_clock:
  mov edi,1                     ; CLOCK_MONOTONIC
  lea rsi,[frame_now]
  ccall clock_gettime
  mov rax,[frame_now]
  imul rax,1000000000
  add rax,[frame_now+8]
  ret

; The XRandR library ABI and helpers are pure FASM.
include 'include/randr_impl.inc'
include 'include/present_impl.inc'
include 'include/keyboard_impl.inc'
include 'include/report_impl.inc'

; Recreate the Xft destination. Under Present, all Xft drawing targets
; the retained pixmap. Otherwise draw directly into the window, avoiding the
; tearing introduced by the earlier unsynchronized XCopyArea presentation.
recreate_draw_target:
  cmp qword [draw],0
  je .free_pixmap
  mov rdi,[draw]
  ccall XftDrawDestroy
  mov qword [draw],0
.free_pixmap:
  mov rsi,[back_pixmap]
  test rsi,rsi
  jz .create
  mov rdi,[dpy]
  ccall XFreePixmap
  mov qword [back_pixmap],0
.create:
  cmp byte [present_active],0
  je .fallback
  mov rdi,[dpy]
  mov esi,[screen]
  ccall XDefaultDepth
  mov r8d,eax
  mov rdi,[dpy]
  mov rsi,[win]
  mov edx,[width]
  mov ecx,[height]
  ccall XCreatePixmap
  test rax,rax
  jz .allocation_failed
  mov [back_pixmap],rax
  mov rdi,[dpy]
  mov rsi,rax
  mov rdx,[visual]
  mov rcx,[cmap]
  ccall XftDrawCreate
  test rax,rax
  jnz .ready
  mov rdi,[dpy]
  mov rsi,[back_pixmap]
  ccall XFreePixmap
  mov qword [back_pixmap],0
.allocation_failed:
  mov byte [present_available],0  ; do not retry every event loop pass
.fallback:
  mov byte [present_active],0
  mov rdi,[dpy]
  mov rsi,[win]
  mov rdx,[visual]
  mov rcx,[cmap]
  ccall XftDrawCreate
.ready:
  mov [draw],rax
  test rax,rax
  jz .no_picture
  mov rdi,rax
  ccall XftDrawPicture
.no_picture:
  mov [draw_picture],rax
  ret

; rdi = XftColor*, rsi = XRectangle*, edx = count.
; Modern Xorg: a single bulk RENDER fill; older X servers without RENDER:
; preserve the original XftDrawRect implementation instead of BadPicture.
fill_rectangles:
  push rbx
  push r12
  push r13
  mov rbx,rdi
  mov r12,rsi
  mov r13d,edx
  cmp qword [draw_picture],0
  je .fallback
  lea rcx,[rbx+XftColor.color]
  mov rdi,[dpy]
  mov esi,1                     ; PictOpSrc
  mov rdx,[draw_picture]
  mov r8,r12
  mov r9d,r13d
  ccall XRenderFillRectangles
  jmp .done
.fallback:
  test r13d,r13d
  jz .done
.loop:
  mov rdi,[draw]
  mov rsi,rbx
  movsx edx,word [r12+XRectangle.x]
  movsx ecx,word [r12+XRectangle.y]
  movzx r8d,word [r12+XRectangle.width]
  movzx r9d,word [r12+XRectangle.height]
  ccall XftDrawRect
  add r12,XRECTANGLE_BYTES
  dec r13d
  jnz .loop
.done:
  pop r13
  pop r12
  pop rbx
  ret

; Xlib error callback: rdi=Display*, rsi=XErrorEvent*. A clipboard requestor may
; close its window before we answer; that must not terminate this terminal.
; Every other error keeps Xlib's default (fatal) behavior.
x_error:
  cmp byte [rsi+32],3           ; XErrorEvent.error_code = BadWindow
  jne .default
  mov rax,[rsi+16]              ; XErrorEvent.resourceid
  cmp rax,[win]
  je .default
  xor eax,eax
  ret
.default:
  jmp qword [x_previous_error]

fatal:
  ; rdi points to a zero-terminated diagnostic string.
  push rdi
  ccall strlen
  mov rdx,rax
  pop rsi
  mov edi,2
  ccall write
  mov edi,1
  ccall _exit

 ; Worker preinitializes the global Fontconfig configuration/cache.
; XftFontOpenName remains the authority for selecting the display font.
font_match_worker:
  ccall FcInit
  xor eax,eax
  ret


; ---------------- optional preconnected mode ----------------
; Service: fasterm --server  (foreground; background with & or systemd user)
; Client:  fasterm --client [-e command args...]
; Every worker creates its OWN Display/XftFont before accept().  No Xlib
; connection is used by more than one live process, even across fork().
; One reply/write from an accepted worker tells the supervisor to refill.
;
; Linux abstract Unix socket keyed by uid + DISPLAY.  This avoids filesystem
; races or stale socket paths; SO_PEERCRED rejects other users.
preload_socket_addr:
  mov word [server_addr+SocketAddr.family],AF_UNIX
  lea rdi,[display_env]
  ccall getenv
  test rax,rax
  jnz .env_ok
  lea rax,[empty]
.env_ok:
  mov [tmp_display],rax
  ccall geteuid
  mov [server_uid],eax
  lea rdi,[server_addr+SocketAddr.name]
  mov esi,SOCKET_NAME_CAP
  lea rdx,[sock_pattern]
  mov ecx,[server_uid]
  mov r8,[tmp_display]
  xor eax,eax
  ccall snprintf
  ; address length is always sizeof(sockaddr_un) to avoid ambiguous lengths
  ret

preload_open_socket:
  mov edi,AF_UNIX
  mov esi,SOCK_SEQPACKET_CLOEXEC
  xor edx,edx
  ccall socket
  ret

; Stop ONLY the listening server process, never any child X11 terminals.
; SO_PEERCRED on a connection to a listening AF_UNIX socket returns the
; credentials at listen() time: the supervisor PID, not the worker which
; happens to accept this connection. This also stops servers from older
; fasterm builds without needing a new protocol or a pidfile.
preload_stop_server:
  call preload_socket_addr
  call preload_open_socket
  test eax,eax
  js .fail
  mov [server_sock],eax
  mov edi,eax
  lea rsi,[server_addr]
  mov edx,SOCKET_ADDR_BYTES
  ccall connect
  test eax,eax
  js .close_fail
  mov dword [server_credlen],UCRED_BYTES
  mov edi,[server_sock]
  mov esi,SOL_SOCKET
  mov edx,SO_PEERCRED
  lea rcx,[server_creds]
  lea r8,[server_credlen]
  ccall getsockopt
  test eax,eax
  jnz .close_fail
  cmp dword [server_credlen],UCRED_BYTES
  jne .close_fail
  mov eax,dword [server_creds+UCred.uid]
  cmp eax,[server_uid]
  jne .close_fail
  mov edi,dword [server_creds+UCred.pid] ; listening server's PID
  test edi,edi
  jle .close_fail
  mov esi,SIGTERM
  ccall kill
  test eax,eax
  jne .close_fail
  mov dword [server_stop_status],0
  jmp .close
.close_fail:
  mov dword [server_stop_status],1
.close:
  mov edi,[server_sock]
  ccall close
  mov eax,[server_stop_status]
  ret
.fail:
  mov eax,1
  ret

preload_client:
  call preload_socket_addr
  call preload_open_socket
  test eax,eax
  js .fail
  mov [server_sock],eax
  mov edi,eax
  lea rsi,[server_addr]
  mov edx,SOCKET_ADDR_BYTES
  ccall connect
  test eax,eax
  js .fail_socket
  ; Bounded variable-length request: header / cwd / NUL-separated argv.
  mov dword [request_buffer+Request.magic],PRELOAD_MAGIC
  mov rax,[cmd_argv]
  mov eax,[cmd_argc]
  sub eax,2
  cmp eax,PRELOAD_MAXARGS
  ja .fail_socket
  mov dword [request_buffer+Request.argc],eax
  lea rdi,[request_buffer+Request.cwd]
  mov esi,PRELOAD_CWD_BYTES
  ccall getcwd
  test rax,rax
  jz .fail_socket
.cwd_ok:
  lea r12,[request_buffer+PRELOAD_FIXED_BYTES]
  lea r13,[request_buffer+PRELOAD_PACKET]
  mov eax,dword [request_buffer+Request.argc]
  test eax,eax
  jz .copy_environment
  mov [server_remaining],eax
  mov rbx,[cmd_argv]
  add rbx,16
.copy_args:
  mov rdi,[rbx]
  mov r14,rdi
  ccall strlen
  inc rax
  lea rcx,[r12+rax]
  cmp rcx,r13
  ja .fail_socket
  mov rdi,r12
  mov rsi,r14
  mov rdx,rax
  ccall memcpy
  mov rdi,r14
  ccall strlen
  lea r12,[r12+rax+1]
  add rbx,8
  dec dword [server_remaining]
  jnz .copy_args
.copy_environment:
  ; Preserve the caller's exact exported environment, not the server's.
  ; The fixed-size packet rejects oversized environments rather than
  ; silently running the user's shell with incorrect settings.
  mov rbx,[environ]
  mov dword [request_buffer+Request.envc],0
.env_loop:
  mov rax,[rbx]
  test rax,rax
  jz .send
  cmp dword [request_buffer+Request.envc],PRELOAD_MAXENVS
  jae .fail_socket
  mov r14,rax
  mov rdi,rax
  ccall strlen
  lea r15,[rax+1]
  lea rcx,[r12+r15]
  cmp rcx,r13
  ja .fail_socket
  mov rdi,r12
  mov rsi,r14
  mov rdx,r15
  ccall memcpy
  add r12,r15
  add rbx,8
  inc dword [request_buffer+Request.envc]
  jmp .env_loop
.send:
  ; Send only the populated bytes (usually 2-8 KiB), not 32 KiB of zeros.
  lea rax,[request_buffer]
  mov r13,r12
  sub r13,rax
  mov dword [request_buffer+Request.length],r13d
  mov r12,rax
.send_loop:
  mov edi,[server_sock]
  mov rsi,r12
  mov edx,r13d
  mov ecx,MSG_NOSIGNAL
  ccall send
  test eax,eax
  jle .fail_socket
  add r12,rax
  sub r13d,eax
  jnz .send_loop
  mov edi,[server_sock]
  ccall close
  ret
.fail_socket:
  mov edi,[server_sock]
  ccall close
.fail:
  lea rdi,[error_server]
  call fatal

preload_server:
  call preload_socket_addr
  call preload_open_socket
  test eax,eax
  js .fail
  mov [server_sock],eax
  mov edi,eax
  lea rsi,[server_addr]
  mov edx,SOCKET_ADDR_BYTES
  ccall bind
  test eax,eax
  js .fail
  mov edi,[server_sock]
  mov esi,PRELOAD_MAXARGS
  ccall listen
  test eax,eax
  js .fail
  lea rdi,[server_pipe]
  mov esi,SOCK_CLOEXEC
  ccall pipe2
  test eax,eax
  js .fail
  ; Parent auto-reaps terminal workers.  Workers restore SIGCHLD=default
  ; before launching any user shells, which must be able to waitpid().
  mov edi,SIGCHLD
  mov esi,1                     ; SIG_IGN
  ccall signal
  call preload_spawn_worker
  call preload_spawn_worker
.loop:
  mov eax,[server_pipe]
  mov dword [server_pollfd+PollFd.fd],eax
  mov word [server_pollfd+PollFd.events],POLLIN
  lea rdi,[server_pollfd]
  mov esi,1
  mov edx,-1
  ccall poll
  test eax,eax
  jle .loop
  test word [server_pollfd+PollFd.revents],POLLIN
  jz .loop
  mov edi,[server_pipe]
  lea rsi,[server_events]
  mov edx,64
  ccall read
  test eax,eax
  jle .loop
  mov ebx,eax
.refill:
  cmp ebx,0
  jle .loop
  call preload_spawn_worker
  dec ebx
  jmp .refill
.fail:
  lea rdi,[error_bind]
  call fatal

preload_spawn_worker:
  ccall fork
  test eax,eax
  jz .worker
  ret
.worker:
  mov edi,[server_pipe]
  ccall close
  ; The idle workers die when server exits.  Once a terminal is accepted,
  ; clear the PDEATHSIG so active terminal windows remain independent.
  mov edi,PR_SET_PDEATHSIG
  mov esi,SIGTERM
  ccall prctl
  mov edi,SIGCHLD
  xor esi,esi                  ; SIG_DFL
  ccall signal
  mov byte [preload_worker],1
  mov edi,1
  lea rsi,[server_dummy_argv]
  call main
  xor edi,edi
  ccall _exit

preload_accept_request:
.wait:
  mov edi,[server_sock]
  xor esi,esi
  xor edx,edx
  mov ecx,SOCK_CLOEXEC
  ccall accept4
  test eax,eax
  js .wait
  mov [server_client_sock],eax
  ; Linux SO_PEERCRED: {pid_t pid, uid_t uid, gid_t gid}.
  mov dword [server_credlen],UCRED_BYTES
  mov edi,eax
  mov esi,SOL_SOCKET
  mov edx,SO_PEERCRED
  lea rcx,[server_creds]
  lea r8,[server_credlen]
  ccall getsockopt
  test eax,eax
  jnz .reject
  mov eax,dword [server_creds+UCred.uid]
  cmp eax,[server_uid]
  jne .reject
  ; SOCK_SEQPACKET delivers the bounded request atomically in ONE recv.
  ; Linux MSG_TRUNC makes recv return the original size for oversized packets.
  mov edi,[server_client_sock]
  lea rsi,[request_buffer]
  mov edx,PRELOAD_PACKET
  mov ecx,MSG_TRUNC           ; return full size of truncated datagram
  ccall recv
  cmp eax,PRELOAD_HEADER_BYTES
  jl .reject
  cmp eax,PRELOAD_PACKET
  jg .reject
  cmp dword [request_buffer+Request.magic],PRELOAD_MAGIC
  jne .reject
  cmp eax,dword [request_buffer+Request.length]
  jne .reject
  ; 16-byte trigger: server's original shell, cwd and environment.
  ; No argument/environment serialization or cwd round trip on this path.
  cmp eax,PRELOAD_HEADER_BYTES
  jne .full_request
  cmp dword [request_buffer+Request.argc],0
  jne .reject
  cmp dword [request_buffer+Request.envc],-1
  jne .reject
  mov dword [cmd_argc],1
  lea rax,[server_dummy_argv]
  mov [cmd_argv],rax
  jmp .accepted
.full_request:
  cmp eax,PRELOAD_FIXED_BYTES
  jl .reject
  mov r14d,dword [request_buffer+Request.argc]
  cmp r14d,PRELOAD_MAXARGS
  ja .reject
  ; Never search outside packet even if same-uid client sends bad input.
  lea rdi,[request_buffer+Request.cwd]
  mov esi,PRELOAD_CWD_BYTES
  ccall strnlen
  cmp eax,PRELOAD_CWD_BYTES
  jae .reject
  mov [server_cwd_len],eax
  ; Validate all NUL-terminated args before accepting the request.
  lea r12,[request_buffer+PRELOAD_FIXED_BYTES]
  mov eax,dword [request_buffer+Request.length]
  lea r13,[request_buffer]
  add r13,rax
  mov r15d,r14d
  lea rax,[server_executable]
  mov [server_argv],rax
  lea rbx,[server_argv+8]
.parse_args:
  test r15d,r15d
  jz .parse_done
  mov rax,r13
  sub rax,r12
  jz .reject
  mov rdi,r12
  mov rsi,rax
  ccall strnlen
  lea rcx,[r12+rax]
  cmp rcx,r13
  jae .reject
  mov [rbx],r12
  add rbx,8
  lea r12,[rcx+1]
  dec r15d
  jmp .parse_args
.parse_done:
  mov qword [rbx],0
  mov r15d,dword [request_buffer+Request.envc]
  cmp r15d,PRELOAD_MAXENVS
  ja .reject
  mov [server_env_count],r15d
  lea rbx,[server_env_argv]
.parse_env:
  test r15d,r15d
  jz .env_done
  mov rax,r13
  sub rax,r12
  jz .reject
  mov rdi,r12
  mov rsi,rax
  ccall strnlen
  lea rcx,[r12+rax]
  cmp rcx,r13
  jae .reject
  mov [rbx],r12
  add rbx,8
  lea r12,[rcx+1]
  dec r15d
  jmp .parse_env
.env_done:
  mov qword [rbx],0
  lea rdi,[request_buffer+Request.cwd]
  cmp byte [rdi],0
  je .no_chdir
  ccall chdir
  test eax,eax
  jnz .reject
.no_chdir:
  cmp dword [server_env_count],0
  je .keep_env
  lea rax,[server_env_argv]
  mov [environ],rax
.keep_env:
  lea rax,[server_argv]
  mov [cmd_argv],rax
  lea eax,[r14+1]
  mov [cmd_argc],eax
.accepted:
  ; Unblock the X11 parent as soon as the request is validated. Cleanup,
  ; supervisor refill and exec can proceed concurrently with XMapWindow.
  mov edi,[preload_ready_pipe+4]
  lea rsi,[server_handoff]
  mov edx,1
  ccall write
  mov edi,[preload_ready_pipe+4]
  ccall close
  mov edi,[server_client_sock]
  ccall close
  ; Tell supervisor to refill immediately, leaving this worker's sole
  ; X11 connection untouched by any other process.
  mov edi,[server_pipe+4]
  lea rsi,[server_handoff]
  mov edx,1
  ccall write
  mov edi,[server_pipe+4]
  ccall close
  mov edi,[server_sock]
  ccall close
  mov edi,PR_SET_PDEATHSIG
  xor esi,esi
  ccall prctl
  ret
.reject:
  mov edi,[server_client_sock]
  ccall close
  jmp .wait

; Programs that draw images derive the cell size from these.
winsize_pixels:
  movzx eax,word [winsize+WinSize.cols]
  imul eax,[cell_w]
  mov word [winsize+WinSize.xpixels],ax
  movzx eax,word [winsize+WinSize.rows]
  imul eax,[cell_h]
  mov word [winsize+WinSize.ypixels],ax
  ret

spawn_shell:
  mov word [winsize+WinSize.rows],DEFAULT_ROWS
  mov word [winsize+WinSize.cols],DEFAULT_COLS
  call winsize_pixels
  lea rdi,[ptyfd]
  xor esi,esi
  xor edx,edx
  lea rcx,[winsize]
  ccall forkpty
  test eax,eax
  jz .child
  jns .started
  mov dword [ptyfd],-1          ; forkpty leaves the descriptor unset on error
.started:
  mov [childpid],eax
  ret
.child:
  cmp byte [preload_worker],0
  je .exec_child
  ; The idle child owns the listener; do not keep an unnecessary X11 fd.
  mov edi,[preload_ready_pipe]
  ccall close
  mov edi,[xfd]
  ccall close
  mov edi,PR_SET_PDEATHSIG
  mov esi,SIGTERM
  ccall prctl
  call preload_accept_request
.exec_child:
  lea rdi,[term_name]
  lea rsi,[term_value]
  mov edx,1
  ccall setenv
  lea rdi,[color_name]
  lea rsi,[color_value]
  mov edx,1
  ccall setenv
  ; Optional: -e <command> [args]. execvp uses existing argv+2 vector.
  mov eax,[cmd_argc]
  cmp eax,3                     ; a bare -e has no command to run
  jl .default
  mov rbx,[cmd_argv]
  mov rdi,[rbx+8]
  lea rsi,[opt_e]
  ccall strcmp
  test eax,eax
  jne .default
  mov rbx,[cmd_argv]
  mov rdi,[rbx+16]
  lea rsi,[rbx+16]
  ccall execvp
.default:
  ; Explicit override only. SHELL is often inherited from a stale systemd
  ; user manager (e.g. bash even after chsh changes the login shell to ash).
  lea rdi,[override_shell_name]
  ccall getenv
  test rax,rax
  jz .login_shell
  cmp byte [rax],0
  jz .login_shell
  mov [shell_ptr],rax
  jmp .exec
.login_shell:
  ; glibc struct passwd on x86-64: pw_shell is the pointer at offset 40.
  ; NSS honors the configured account shell, including chsh and nonlocal users.
  ; This lookup must happen in the PTY child, after receiving the full launch
  ; request, so forwarded stale SHELL values cannot override the login shell.
  ccall getuid
  mov edi,eax
  ccall getpwuid
  test rax,rax
  jz .environment_fallback
  mov rax,qword [rax+Passwd.shell]
  test rax,rax
  jz .environment_fallback
  cmp byte [rax],0
  jz .environment_fallback
  mov [shell_ptr],rax
  jmp .exec
.environment_fallback:
  ; NSS failure: keep conventional fallback behavior, then /bin/sh.
  lea rdi,[shell_name]
  ccall getenv
  test rax,rax
  jz .sh
  cmp byte [rax],0
  jz .sh
  mov [shell_ptr],rax
  jmp .exec
.sh:
  lea rax,[fallback_shell]
  mov [shell_ptr],rax
.exec:
  ; Keep the environment consistent with the shell actually launched.
  lea rdi,[shell_name]
  mov rsi,[shell_ptr]
  mov edx,1
  ccall setenv
  mov rax,[shell_ptr]
  mov [sh_argv],rax
  mov rdi,rax
  lea rsi,[sh_argv]
  ccall execvp
  mov edi,127
  ccall _exit

; eax = 0-based screen row, return rax=&cell[0] for live screen.
rowaddr:
  test byte [altscreen],1
  jnz .alt
  add eax,[head]
  and eax,RMASK
  shl rax,RBITS
  lea r11,[history]
  add rax,r11
  ret
.alt:
  shl rax,RBITS
  lea r11,[alternate]
  add rax,r11
  ret

; eax = visible row, returns line, incorporating main-buffer history view.
visaddr:
  test byte [altscreen],1
  jnz rowaddr
  sub eax,[view]
  jmp rowaddr

; eax=row, wipes MAXCOL cells. zero cell means empty with default bg.
clear_row:
  call clear_row_wrap
  call rowaddr
  mov rdi,rax
  call blank_cell
  mov ecx,MAXCOL
  rep stosq
  ret

; rax = erased cell. Only the background color survives an erase (BCE);
; underline and inverse must not appear on cells that hold no text.
blank_cell:
  mov eax,[curattr]
  and eax,STYLE_BG_MASK
  shl rax,32
  ret

; edx=source row, eax=destination row: soft-wrap state moves with the cells.
copy_row_wrap:
  cmp byte [altscreen],0
  jne .done
  add edx,[head]
  and edx,RMASK
  mov cl,[row_wrap+rdx]
  add eax,[head]
  and eax,RMASK
  mov [row_wrap+rax],cl
.done:
  ret

clear_row_wrap:
  cmp byte [altscreen],0
  jne .done
  push rax
  add eax,[head]
  and eax,RMASK
  mov byte [row_wrap+rax],0
  pop rax
.done:
  ret

mark_soft_wrap:
  cmp byte [altscreen],0
  jne .done
  mov eax,[cursor_y]
  add eax,[head]
  and eax,RMASK
  mov byte [row_wrap+rax],1
.done:
  ret

invalidate_all:
  ; Any expose, resize, or scrolling change must present the full window
  ; once, including margins. Partial Present region is for later frames.
  mov byte [paint_full_frame],1
  mov byte [dirty_any],1
  lea rdi,[dirty]
  mov ecx,MAXROW
  mov al,1
  rep stosb
  ; The last painted snapshots are only valid while the pixmap content is
  ; retained. Full invalidate (including scroll, resize, expose) must redraw.
  lea rdi,[paint_valid]
  mov ecx,MAXROW
  xor eax,eax
  rep stosb
  ret

; eax = row to dirty
mark_row:
  cmp eax,[rows]
  jae .done
  lea rdx,[dirty]
  cmp byte [rdx+rax],2         ; keep a pending forced repaint
  je .queued
  mov byte [rdx+rax],1
.queued:
  mov byte [dirty_any],1
.done:
  ret

; rax = visible row pointer, selection/buffer shared for render and clipboard.
; ecx = the visual row when computing; leave reserved registers alone.

; scroll_up: one line of upward scrolling in active region. full screen O(1).
scroll_up:
  cmp dword [top],0
  jne .region
  mov eax,[rows]
  dec eax
  cmp [bottom],eax
  jne .region
  cmp byte [altscreen],0
  jne .region
  mov eax,[head]
  inc eax
  and eax,RMASK
  mov [head],eax
  mov eax,RING-MAXROW
  cmp [histcount],eax
  jae .hist_full
  inc dword [histcount]
.hist_full:
  mov eax,[rows]
  dec eax
  call clear_row
  cmp dword [view],0
  je .selection_shift
  inc dword [view]
  mov eax,[histcount]
  cmp [view],eax
  jle .selection_shift
  mov [view],eax
.selection_shift:
  ; Selection rows are signed offsets from the live head, not screen Y.
  ; Advance their offsets with the ring head so highlights follow content.
  ; An unfinished drag needs this too, or its anchor drifts off the text.
  mov al,[selection_active]
  or al,[selecting]
  jz .invalid
  dec dword [sel_anchor_y]
  dec dword [sel_end_y]
  ; Once either end of a selection is overwritten, discard the highlight.
  mov eax,[histcount]
  neg eax
  cmp [sel_anchor_y],eax
  jl .selection_expired
  cmp [sel_end_y],eax
  jge .invalid
.selection_expired:
  mov byte [selection_active],0
  mov byte [selecting],0
.invalid:
  call invalidate_all
  ret
.region:
  ; Region scrolling rearranges cells in place, unlike a ring advance.
  mov byte [selection_active],0
  mov r14d,[top]
.copy:
  cmp r14d,[bottom]
  jge .wipe
  mov eax,r14d
  inc eax
  call rowaddr
  mov rsi,rax
  mov eax,r14d
  call rowaddr
  mov rdi,rax
  mov ecx,MAXCOL
  rep movsq
  lea edx,[r14+1]
  mov eax,r14d
  call copy_row_wrap
  inc r14d
  jmp .copy
.wipe:
  mov eax,[bottom]
  call clear_row
  call invalidate_all
  ret

scroll_down:
  ; Reverse-index scrolling mutates in-place rows; stale selections are invalid.
  mov byte [selection_active],0
  mov r14d,[bottom]
.copy:
  cmp r14d,[top]
  jle .wipe
  mov eax,r14d
  dec eax
  call rowaddr
  mov rsi,rax
  mov eax,r14d
  call rowaddr
  mov rdi,rax
  mov ecx,MAXCOL
  rep movsq
  lea edx,[r14-1]
  mov eax,r14d
  call copy_row_wrap
  dec r14d
  jmp .copy
.wipe:
  mov eax,[top]
  call clear_row
  call invalidate_all
  ret

newline:
  mov eax,[cursor_y]
  cmp eax,[bottom]
  jne .normal
  call scroll_up
  jmp .done
.normal:
  mov eax,[rows]
  dec eax
  cmp [cursor_y],eax
  jge .done
  inc dword [cursor_y]
.done:
  ret

; A cell write at column edx, width ecx, in row rax can cut a double-width
; character in half. Blank the half that would be left behind.
; Preserves rax, rcx, rdx.
split_wide:
  test dword [rax+rdx*CELL_BYTES+Cell.style],STYLE_WIDE_TRAIL
  jz .right
  test edx,edx
  jz .right
  mov dword [rax+rdx*CELL_BYTES-CELL_BYTES+Cell.codepoint],0
.right:
  lea r8d,[rdx+rcx]
  cmp r8d,[cols]
  jge .done
  and dword [rax+r8*CELL_BYTES+Cell.style],not STYLE_WIDE_TRAIL
.done:
  ret

; Attach the zero-width mark in edi to the character before the cursor.
; Joiners and variation selectors need text shaping, so they are dropped.
combine_mark:
  cmp edi,300h
  jb .done
  lea eax,[rdi-200bh]
  cmp eax,206fh-200bh
  jbe .done
  lea eax,[rdi-0fe00h]
  cmp eax,15
  jbe .done
  cmp edi,0feffh
  je .done
  mov eax,[cursor_y]
  call rowaddr
  mov edx,[cursor_x]
  cmp byte [wrap_next],0
  jne .column
  dec edx
  js .done
.column:
  test dword [rax+rdx*CELL_BYTES+Cell.style],STYLE_WIDE_TRAIL
  jz .cell
  dec edx
  js .done
.cell:
  lea r10,[rax+rdx*CELL_BYTES]
  mov ecx,[r10+Cell.codepoint]
  test ecx,ecx
  jz .done
  ; Build {count, base, marks...} in cluster_new.
  pxor xmm0,xmm0
  movdqu dqword [cluster_new],xmm0
  movdqu dqword [cluster_new+16],xmm0
  mov dword [cluster_new],1
  mov [cluster_new+4],ecx
  test ecx,ecx
  jns .append
  and ecx,7fffffffh
  shl rcx,5
  movdqu xmm0,dqword [clusters+rcx]
  movdqu xmm1,dqword [clusters+rcx+16]
  movdqu dqword [cluster_new],xmm0
  movdqu dqword [cluster_new+16],xmm1
.append:
  mov ecx,[cluster_new]
  cmp ecx,7
  jae .done
  inc ecx
  mov [cluster_new],ecx
  mov [cluster_new+rcx*4],edi
  ; Reuse an identical cluster; repainted text must not fill the table.
  movdqu xmm0,dqword [cluster_new]
  movdqu xmm1,dqword [cluster_new+16]
  xor ecx,ecx
  lea rdx,[clusters]
.find:
  cmp ecx,[cluster_count]
  jae .insert
  movdqu xmm2,[rdx]
  movdqu xmm3,[rdx+16]
  pxor xmm2,xmm0
  pxor xmm3,xmm1
  por xmm2,xmm3
  ptest xmm2,xmm2
  jz .store
  add rdx,32
  inc ecx
  jmp .find
.insert:
  cmp ecx,MAXCLUSTER
  jae .done
  movdqu [rdx],xmm0
  movdqu [rdx+16],xmm1
  inc dword [cluster_count]
.store:
  or ecx,CLUSTER_CELL
  mov [r10+Cell.codepoint],ecx
  mov eax,[cursor_y]
  jmp mark_row
.done:
  ret

; Put UTF-32 codepoint in edi. Width from wcwidth for non-ASCII.
put_rune:
  push rbx
  mov ebx,edi
  mov dword [glyph_width],1
  mov [last_rune],edi          ; for REP
  cmp ebx,128
  jb .have_width
  ccall wcwidth
  cmp eax,1
  jge .width_good
  test eax,eax
  jnz .not_mark
  mov edi,ebx
  call combine_mark
.not_mark:
  pop rbx
  ret
.width_good:
  cmp eax,2
  jle .width_good2
  mov eax,1
.width_good2:
  mov [glyph_width],eax
.have_width:
  cmp byte [wrap_next],0
  je .no_wrap
  mov byte [wrap_next],0
  cmp dword [wrap_enable],0
  je .no_wrap
  call mark_soft_wrap
  mov dword [cursor_x],0
  call newline
.no_wrap:
  mov eax,[cols]
  sub eax,[glyph_width]
  cmp [cursor_x],eax
  jle .fits
  cmp dword [wrap_enable],0
  jne .wrap_wide
  ; Autowrap off: a wide rune overwrites the last two columns instead.
  test eax,eax
  jns .clamp_wide
  xor eax,eax
.clamp_wide:
  mov [cursor_x],eax
  jmp .fits
.wrap_wide:
  call mark_soft_wrap
  mov dword [cursor_x],0
  call newline
.fits:
  mov eax,[cursor_y]
  call rowaddr
  mov edx,[cursor_x]
  mov ecx,[glyph_width]
  cmp byte [insert_mode],0
  je .split
  xor ecx,ecx
.split:
  call split_wide
  cmp byte [insert_mode],0
  je .no_insert
  ; DECTCEM/IRM insertion: move screen cells right when enabled.
  mov ecx,[cols]
  dec ecx
  mov edx,[glyph_width]
.insert_loop:
  mov edi,ecx
  sub edi,edx
  cmp edi,[cursor_x]
  jl .insert_done
  mov r8,[rax+rdi*CELL_BYTES]
  mov [rax+rcx*CELL_BYTES],r8
  dec ecx
  jmp .insert_loop
.insert_done:
  mov byte [dirty_any],1
.no_insert:
  mov edx,[cursor_x]
  lea rdx,[rax+rdx*CELL_BYTES]
  mov [rdx+Cell.codepoint],ebx
  mov eax,[curattr]
  mov [rdx+Cell.style],eax
  mov eax,[glyph_width]
  cmp eax,2
  jne .single
  mov dword [rdx+CELL_BYTES+Cell.codepoint],0
  mov eax,[curattr]
  or eax,STYLE_WIDE_TRAIL               ; trailing-cell marker
  mov [rdx+CELL_BYTES+Cell.style],eax
.single:
  mov eax,[cursor_y]
  call mark_row
  mov eax,[cursor_x]
  add eax,[glyph_width]
  cmp eax,[cols]
  jl .next_col
  mov eax,[cols]
  dec eax
  mov byte [wrap_next],1
  jmp .store
.next_col:
  mov byte [wrap_next],0
.store:
  mov [cursor_x],eax
  pop rbx
  ret

; CSI parsing: up to 16 numeric args. Unspecified args read as zero.
parse_csi:
  cmp al,'0'
  jb .not_digit
  cmp al,'9'
  ja .not_digit
  movzx edx,al
  sub edx,'0'
  cmp byte [csi_overflow],0
  jne .continue
  mov ecx,[csi_count]
  lea rdi,[csi_args]
  mov eax,[rdi+rcx*4]
  imul eax,10
  add eax,edx
  cmp eax,65535
  jbe .save
  mov eax,65535
.save:
  mov [rdi+rcx*4],eax
  ret
.not_digit:
  cmp al,';'
  je .separator
  cmp al,':'
  jne .final
  mov byte [csi_colon_used],1
.separator:
  cmp dword [csi_count],15
  jae .overflow
  inc dword [csi_count]
  mov ecx,[csi_count]
  lea rdx,[csi_separator]
  mov [rdx+rcx],al
  ret
.overflow:
  ; Ignore excess parameters, but keep parsing: ending the sequence here
  ; would print the rest of it as text.
  mov byte [csi_overflow],1
  ret
.final:
  ; CSI can have parameter-prefix bytes (<,=,>,?), colon subparameters,
  ; and intermediate bytes (20h..2fh). Never render those bytes as text
  ; just because we do not implement the corresponding extension.
  cmp al,40h
  jae .terminator
  cmp al,20h
  jae .prefix
  cmp al,27
  jne .continue
  mov dword [parse_state],1   ; ESC aborts current CSI, starts a new one
  ret
.prefix:
  cmp byte [csi_inter],0
  jne .unsupported
  cmp al,2fh
  ja .private
  mov [csi_inter],al
  ret
.private:                     ; < = > ? are only valid before parameters
  movzx ecx,byte [csi_private]
  or ecx,[csi_count]
  jne .unsupported
  cmp dword [csi_args],0
  jne .unsupported
  mov [csi_private],al
  ret
.unsupported:
  mov byte [csi_ignore],1
.continue:
  ret
.terminator:
  cmp al,7eh
  ja .end
  cmp byte [csi_ignore],0
  jne .end
  cmp byte [csi_colon_used],0
  je .execute
  cmp al,'m'                  ; colon subparameters are implemented for SGR
  jne .end
.execute:
  call csi_exec
.end:
  mov byte [parse_state],0
  ret

; Handle bytes, including UTF-8 incremental decoder, CSI, OSC and DEC graphics.
; AL is the incoming byte.
process_byte:
  movzx ebx,al
  mov eax,[parse_state]
  cmp eax,0
  je .ground
  cmp eax,1
  je .escape
  cmp eax,2
  je .csi
  cmp eax,3
  je .osc
  cmp eax,4
  je .osc_esc
  cmp eax,5
  je .charset
  cmp eax,6
  je .escape_intermediate
  mov dword [parse_state],0
  ret
.ground:
  cmp bl,27
  jne .control
  mov dword [parse_state],1
  mov dword [utf_need],0
  ret
.control:
  cmp bl,32
  jae .printable
  mov dword [utf_need],0        ; a control byte ends a truncated rune
  cmp bl,13
  je .cr
  cmp bl,10
  je .lf
  cmp bl,11
  je .lf
  cmp bl,12
  je .lf
  cmp bl,8
  je .bs
  cmp bl,9
  je .tab
.ignored:
  ret
.cr:
  mov dword [cursor_x],0
  mov byte [wrap_next],0
  ret
.lf:
  mov byte [wrap_next],0
  call newline
  ret
.bs:
  cmp dword [cursor_x],0
  jle .done
  dec dword [cursor_x]
.done:
  mov byte [wrap_next],0
  ret
.tab:
  mov eax,1
  jmp tab_forward
.printable:
  cmp bl,7fh
  je .ignored
  cmp dword [utf_need],0
  jne .utf_cont
  cmp bl,80h
  jb .ascii
  cmp bl,0c2h
  jb .replacement
  cmp bl,0e0h
  jb .two
  cmp bl,0f0h
  jb .three
  cmp bl,0f5h
  jae .replacement
  mov dword [utf_need],3
  mov dword [utf_min],10000h
  and ebx,7
  mov [utf_code],ebx
  ret
.two:
  mov dword [utf_need],1
  mov dword [utf_min],80h
  and ebx,31
  mov [utf_code],ebx
  ret
.three:
  mov dword [utf_need],2
  mov dword [utf_min],800h
  and ebx,15
  mov [utf_code],ebx
  ret
.utf_cont:
  cmp bl,80h
  jb .utf_broken
  cmp bl,0bfh
  ja .utf_broken
  mov eax,[utf_code]
  shl eax,6
  and ebx,63
  or eax,ebx
  mov [utf_code],eax
  dec dword [utf_need]
  jnz .ignored                  ; must not disturb a pending wrap
  ; Reject overlong forms, surrogates and values beyond Unicode.
  cmp eax,[utf_min]
  jb .replacement
  cmp eax,10ffffh
  ja .replacement
  lea edx,[rax-0d800h]
  cmp edx,800h
  jb .replacement
  mov edi,eax
  call put_rune
  ret
.utf_broken:
  ; Show the truncated rune, then handle this byte in its own right.
  mov dword [utf_need],0
  mov edi,0fffdh
  call put_rune
  jmp .ground
.replacement:
  mov dword [utf_need],0
  mov edi,0fffdh
  call put_rune
  ret
.ascii:
  mov edi,ebx
  cmp byte [dec_graphics],0
  je .ascii_direct
  call dec_translate
.ascii_direct:
  call put_rune
  ret
.escape:
  mov dword [parse_state],0
  cmp bl,'['
  je .start_csi
  cmp bl,']'
  je .start_osc
  cmp bl,'('
  je .charset_esc
  cmp bl,'7'
  je save_cursor
  cmp bl,'8'
  je restore_cursor
  cmp bl,'D'
  je .index
  cmp bl,'E'
  je .next_line
  cmp bl,'H'
  je .set_tab
  cmp bl,'M'
  je .reverse_index
  cmp bl,'c'
  je .reset
  cmp bl,'P'                  ; DCS, SOS, PM and APC carry strings that must
  je .start_string            ; be consumed, never displayed
  cmp bl,'X'
  je .start_string
  cmp bl,'^'
  je .start_string
  cmp bl,'_'
  je .start_string
  cmp bl,27
  je .escape_again
  cmp bl,20h
  jb .ignored
  cmp bl,2fh
  ja .ignored
  mov dword [parse_state],6   ; ESC ) 0, ESC # 8, ESC % G: one more byte
  ret
.escape_again:
  mov dword [parse_state],1
  ret
.escape_intermediate:
  cmp bl,27
  je .escape_again
  cmp bl,30h
  jb .ignored
  mov dword [parse_state],0
  ret
.start_string:
  mov byte [osc_ignore],1
  jmp .string
.start_csi:
  mov dword [parse_state],2
  mov byte [csi_private],0
  mov byte [csi_inter],0
  mov byte [csi_ignore],0
  mov byte [csi_overflow],0
  mov byte [csi_colon_used],0
  mov dword [csi_count],0
  lea rdi,[csi_args]
  xor eax,eax
  mov ecx,16
  rep stosd
  lea rdi,[csi_separator]
  mov ecx,16
  rep stosb
  ret
.start_osc:
  mov byte [osc_ignore],0
.string:
  mov dword [parse_state],3
  mov dword [osc_len],0
  ret
.charset_esc:
  mov dword [parse_state],5
  ret
.set_tab:
  mov eax,[cursor_x]
  mov byte [tab_stops+rax],1
  ret
.index:
  mov byte [wrap_next],0
  call newline
  ret
.next_line:
  mov byte [wrap_next],0
  mov dword [cursor_x],0
  call newline
  ret
.reverse_index:
  mov byte [wrap_next],0
  mov eax,[cursor_y]
  cmp eax,[top]
  jne .rev_normal
  call scroll_down
  ret
.rev_normal:
  test eax,eax
  jz .done
  dec dword [cursor_y]
  ret
.reset:
  call terminal_reset
  ret
.csi:
  mov al,bl
  call parse_csi
  ret
.osc:
  cmp bl,7
  je .osc_end
  cmp bl,27
  je .osc_bslash
  mov eax,[osc_len]
  cmp eax,OSC_CAP
  jae .ignored
  lea rdx,[osc_buffer]
  mov [rdx+rax],bl
  inc dword [osc_len]
  ret
.osc_bslash:
  mov dword [parse_state],4
  ret
.osc_esc:
  cmp bl,'\'
  je .osc_end
  jmp .escape                 ; any other ESC aborts the string
.osc_end:
  mov dword [parse_state],0
  cmp byte [osc_ignore],0
  jne .ignored
  mov eax,[osc_len]
  lea rdx,[osc_buffer]
  mov byte [rdx+rax],0
  jmp osc_execute
.charset:
  mov dword [parse_state],0
  cmp bl,'0'
  setz byte [dec_graphics]
  ret

; `dec_translate` in edi -> edi, maps VT100 line-drawing to Unicode.
dec_translate:
  cmp edi,'q'
  jne .x
  mov edi,2500h
  ret
.x:
  cmp edi,'x'
  jne .l
  mov edi,2502h
  ret
.l:
  cmp edi,'l'
  jne .k
  mov edi,250ch
  ret
.k:
  cmp edi,'k'
  jne .m
  mov edi,2510h
  ret
.m:
  cmp edi,'m'
  jne .j
  mov edi,2514h
  ret
.j:
  cmp edi,'j'
  jne .t
  mov edi,2518h
  ret
.t:
  cmp edi,'t'
  jne .u
  mov edi,251ch
  ret
.u:
  cmp edi,'u'
  jne .v
  mov edi,2524h
  ret
.v:
  cmp edi,'v'
  jne .w
  mov edi,2534h
  ret
.w:
  cmp edi,'w'
  jne .n
  mov edi,252ch
  ret
.n:
  cmp edi,'n'
  jne .done
  mov edi,253ch
.done:
  ret

; PTY feed. rdi=length, rsi=bytes.
feed_bytes:
  push r12
  push r13
  push rbx
  mov r12,rsi
  lea r13,[rsi+rdi]
.loop:
  cmp r12,r13
  jae .end
  ; SSE4.1 batch: eight printable ASCII cells at once, then existing
  ; four-cell fallback, without touching UTF-8/CSI/insert/wrap paths.
  cmp dword [parse_state],0
  jne .slow
  cmp dword [utf_need],0
  jne .slow
  cmp byte [dec_graphics],0
  jne .slow
  ; IRM shifts cells; vector overwrites would silently discard them.
  cmp byte [insert_mode],0
  jne .slow
  cmp byte [wrap_next],0
  jne .slow
  lea rax,[r12+8]
  cmp rax,r13
  ja .simd4
  mov eax,[cols]
  sub eax,[cursor_x]
  cmp eax,8
  jl .simd4
  mov rax,[r12]
  mov r10,8080808080808080h
  test rax,r10
  jnz .simd4
  mov rdx,rax
  mov r8,2020202020202020h
  sub rdx,r8
  test rdx,r10
  jnz .simd4
  mov rdx,rax
  mov r8,0101010101010101h
  add rdx,r8
  test rdx,r10
  jnz .simd4
  movq xmm3,rax
  movdqa xmm4,xmm3
  psrldq xmm4,4
  pmovzxbd xmm0,xmm3
  pmovzxbd xmm4,xmm4
  movd xmm1,[curattr]
  pshufd xmm1,xmm1,0
  movdqa xmm2,xmm0
  punpckldq xmm0,xmm1
  punpckhdq xmm2,xmm1
  movdqa xmm5,xmm4
  punpckldq xmm4,xmm1
  punpckhdq xmm5,xmm1
  mov eax,[cursor_y]
  call rowaddr
  mov edx,[cursor_x]
  mov ecx,8
  call split_wide
  movzx ecx,byte [r12+7]
  mov [last_rune],ecx
  lea rax,[rax+rdx*CELL_BYTES]
  movdqu [rax],xmm0
  movdqu [rax+16],xmm2
  movdqu [rax+32],xmm4
  movdqu [rax+48],xmm5
  add dword [cursor_x],8
  mov eax,[cursor_x]
  cmp eax,[cols]
  jne .simd8_no_wrap
  dec dword [cursor_x]
  mov byte [wrap_next],1
.simd8_no_wrap:
  mov eax,[cursor_y]
  call mark_row
  add r12,8
  jmp .loop
.simd4:
  lea rax,[r12+4]
  cmp rax,r13
  ja .slow
  mov eax,[cols]
  sub eax,[cursor_x]
  cmp eax,4
  jl .slow
  mov eax,[r12]
  mov edx,eax
  and edx,80808080h
  jnz .slow
  mov edx,eax
  sub edx,20202020h
  and edx,80808080h
  jnz .slow
  mov edx,eax
  add edx,01010101h
  and edx,80808080h
  jnz .slow
  movd xmm0,eax
  pmovzxbd xmm0,xmm0
  movd xmm1,[curattr]
  pshufd xmm1,xmm1,0
  movdqa xmm2,xmm0
  punpckldq xmm0,xmm1
  punpckhdq xmm2,xmm1
  mov eax,[cursor_y]
  call rowaddr
  mov edx,[cursor_x]
  mov ecx,4
  call split_wide
  movzx ecx,byte [r12+3]
  mov [last_rune],ecx
  lea rax,[rax+rdx*CELL_BYTES]
  movdqu [rax],xmm0
  movdqu [rax+16],xmm2
  add dword [cursor_x],4
  mov eax,[cursor_x]
  cmp eax,[cols]
  jne .simd_not_wrap
  dec dword [cursor_x]
  mov byte [wrap_next],1
.simd_not_wrap:
  mov eax,[cursor_y]
  call mark_row
  add r12,4
  jmp .loop
.slow:
  mov al,[r12]
  inc r12
  call process_byte
  jmp .loop
.end:
  pop rbx
  pop r13
  pop r12
  ret

; cursor limits and erase: CSI argument helper returns max(1,args[index]).
; edi = argument position, eax result.
param1:
  mov eax,[csi_args+rdi*4]
  test eax,eax
  jnz .done
  mov eax,1
.done:
  ret

; csi_exec: al final byte, csi_args / csi_private / csi_count.
csi_exec:
  mov [final_byte],al
  ; Prefixes and intermediates are separate namespaces: "?u" is a keyboard
  ; query, not restore-cursor, and ">4m" is not underline.
  cmp byte [csi_inter],0
  jne csi_intermediate
  mov cl,[csi_private]
  test cl,cl
  jz .public
  cmp cl,'?'
  je .question
  cmp cl,'>'
  je .greater
  cmp al,'u'
  jne .done
  cmp cl,'<'
  je kitty_pop
  jmp kitty_set
.greater:
  cmp al,'u'
  je kitty_push
  lea rsi,[device_id2]
  mov edx,device_id2_len
  cmp al,'c'
  je pty_write
  lea rsi,[version_reply]
  mov edx,version_reply_len
  cmp al,'q'
  je pty_write
  ret
.question:
  cmp al,'u'
  je report_kitty_flags
  cmp al,'h'
  je .public
  cmp al,'l'
  je .public
  cmp al,'J'
  je .public
  cmp al,'K'
  je .public
  cmp al,'n'
  jne .done
.public:
  cmp al,'m'
  je csi_sgr
  cmp al,'H'
  je csi_cup
  cmp al,'f'
  je csi_cup
  cmp al,'A'
  je .up
  cmp al,'B'
  je .down
  cmp al,'C'
  je .right
  cmp al,'D'
  je .left
  cmp al,'E'
  je .next
  cmp al,'F'
  je .prev
  cmp al,'G'
  je .col
  cmp al,'d'
  je .row
  cmp al,'J'
  je csi_erase_display
  cmp al,'K'
  je csi_erase_line
  cmp al,'X'
  je .erase_chars
  cmp al,'r'
  je .region
  cmp al,'S'
  je .scroll_up
  cmp al,'T'
  je .scroll_down
  cmp al,'L'
  je .insert_lines
  cmp al,'M'
  je .delete_lines
  cmp al,'@'
  je .insert_chars
  cmp al,'P'
  je .delete_chars
  cmp al,'h'
  je .setmode
  cmp al,'l'
  je .resetmode
  cmp al,'s'
  je save_cursor
  cmp al,'u'
  je restore_cursor
  cmp al,'n'
  je .status
  cmp al,'c'
  je .identity
  cmp al,'b'
  je .repeat
  cmp al,'I'
  je .tab_forward
  cmp al,'Z'
  je .tab_backward
  cmp al,'g'
  je .clear_tabs
  cmp al,'`'
  je .col
  cmp al,'a'
  je .right
  cmp al,'e'
  je .down_absolute
  cmp al,'t'
  je report_size
  ret
.repeat:
  xor edi,edi
  call param1
  mov ebx,eax
.repeat_loop:
  mov edi,[last_rune]
  test edi,edi
  jz .done
  call put_rune
  dec ebx
  jnz .repeat_loop
  ret
.tab_forward:
  xor edi,edi
  call param1
  jmp tab_forward
.tab_backward:
  xor edi,edi
  call param1
  jmp tab_backward
.clear_tabs:
  mov eax,[csi_args]
  mov ecx,[cursor_x]
  test eax,eax
  jnz .clear_all_tabs
  mov [tab_stops+rcx],al
  ret
.clear_all_tabs:
  cmp eax,3
  jne .done
  lea rdi,[tab_stops]
  xor eax,eax
  mov ecx,MAXCOL
  rep stosb
  ret
.down_absolute:
  xor edi,edi
  call param1
  add [cursor_y],eax
  jmp clamp_cursor
.up:
  xor edi,edi
  call param1
.move_up:
  ; Movement stops at the scroll margin unless it starts beyond it.
  mov ecx,[cursor_y]
  xor edx,edx
  cmp ecx,[top]
  jl .up_limit
  mov edx,[top]
.up_limit:
  sub ecx,eax
  cmp ecx,edx
  cmovl ecx,edx
  mov [cursor_y],ecx
  jmp clamp_cursor
.down:
  xor edi,edi
  call param1
.move_down:
  mov ecx,[cursor_y]
  mov edx,[bottom]
  cmp ecx,edx
  jle .down_limit
  mov edx,[rows]
  dec edx
.down_limit:
  add ecx,eax
  cmp ecx,edx
  cmovg ecx,edx
  mov [cursor_y],ecx
  jmp clamp_cursor
.right:
  xor edi,edi
  call param1
  add [cursor_x],eax
  jmp clamp_cursor
.left:
  xor edi,edi
  call param1
  sub [cursor_x],eax
  jmp clamp_cursor
.next:
  xor edi,edi
  call param1
  mov dword [cursor_x],0
  jmp .move_down
.prev:
  xor edi,edi
  call param1
  mov dword [cursor_x],0
  jmp .move_up
.col:
  xor edi,edi
  call param1
  dec eax
  mov [cursor_x],eax
  jmp clamp_cursor
.row:
  xor edi,edi
  call param1
  dec eax
  mov [cursor_y],eax
  jmp clamp_cursor
.region:
  cmp byte [csi_private],0
  jne .done
  xor edi,edi
  call param1
  dec eax
  mov ebx,eax
  mov edi,1
  mov eax,[csi_args+4]
  test eax,eax
  jnz .have_bot
  mov eax,[rows]
.have_bot:
  dec eax
  cmp eax,[rows]
  jl .bottom_ok
  mov eax,[rows]              ; an oversized bottom means the last row
  dec eax
.bottom_ok:
  cmp ebx,eax
  jge .done
  mov [top],ebx
  mov [bottom],eax
  mov dword [cursor_y],0
  mov dword [cursor_x],0
  mov byte [wrap_next],0
.done:
  ret
.scroll_up:
  xor edi,edi
  call param1
  mov ebx,eax
  ; Malformed CSI 65535{S,T,L,M} must not perform millions of line copies.
  cmp ebx,[rows]
  jle .su_bounded
  mov ebx,[rows]
.su_bounded:
.su_loop:
  call scroll_up
  dec ebx
  jnz .su_loop
  ret
.scroll_down:
  xor edi,edi
  call param1
  mov ebx,eax
  ; Malformed CSI 65535{S,T,L,M} must not perform millions of line copies.
  cmp ebx,[rows]
  jle .sd_bounded
  mov ebx,[rows]
.sd_bounded:
.sd_loop:
  call scroll_down
  dec ebx
  jnz .sd_loop
  ret
.insert_lines:
  ; No effect outside the scroll region.
  mov eax,[cursor_y]
  cmp eax,[top]
  jl .done
  cmp eax,[bottom]
  jg .done
  mov ebx,[cursor_y]
  mov eax,[top]
  mov [saved_top],eax
  mov [top],ebx
  xor edi,edi
  call param1
  mov ebx,eax
  ; Malformed CSI 65535{S,T,L,M} must not perform millions of line copies.
  cmp ebx,[rows]
  jle .il_bounded
  mov ebx,[rows]
.il_bounded:
.il_loop:
  call scroll_down
  dec ebx
  jnz .il_loop
  mov eax,[saved_top]
  mov [top],eax
  ret
.delete_lines:
  ; No effect outside the scroll region.
  mov eax,[cursor_y]
  cmp eax,[top]
  jl .done
  cmp eax,[bottom]
  jg .done
  mov eax,[top]
  mov [saved_top],eax
  mov eax,[cursor_y]
  mov [top],eax
  xor edi,edi
  call param1
  mov ebx,eax
  ; Malformed CSI 65535{S,T,L,M} must not perform millions of line copies.
  cmp ebx,[rows]
  jle .dl_bounded
  mov ebx,[rows]
.dl_bounded:
.dl_loop:
  call scroll_up.region       ; deleted lines never enter scrollback
  dec ebx
  jnz .dl_loop
  mov eax,[saved_top]
  mov [top],eax
  ret
.erase_chars:
  xor edi,edi
  call param1
  mov edx,[cursor_x]
  add eax,edx
  dec eax
  cmp eax,[cols]
  jl .ec_bound
  mov eax,[cols]
  dec eax
.ec_bound:
  mov esi,[cursor_y]
  mov ecx,eax
  call clear_range
  ret
.insert_chars:
  xor edi,edi
  call param1
  mov ebx,eax
  mov eax,[cursor_y]
  call rowaddr
  mov edx,[cursor_x]
  xor ecx,ecx
  call split_wide
  mov r8,rax
  mov eax,[cols]
  sub eax,[cursor_x]
  cmp ebx,eax
  jle .ic_have
  mov ebx,eax
.ic_have:
  mov ecx,[cols]
  dec ecx
  mov edx,[cols]
  sub edx,ebx
  dec edx
.ic_loop:
  cmp edx,[cursor_x]
  jl .ic_blank
  mov rax,[r8+rdx*CELL_BYTES]
  mov [r8+rcx*CELL_BYTES],rax
  dec edx
  dec ecx
  jmp .ic_loop
.ic_blank:
  mov edx,[cursor_x]
  mov ecx,ebx
  call blank_cell
.ic_clear:
  test ecx,ecx
  jle .ic_end
  mov [r8+rdx*CELL_BYTES],rax
  inc edx
  dec ecx
  jmp .ic_clear
.ic_end:
  mov eax,[cursor_y]
  call mark_row
  ret
.delete_chars:
  xor edi,edi
  call param1
  mov ebx,eax
  mov eax,[cursor_y]
  call rowaddr
  mov r9,rax
  mov eax,[cols]
  sub eax,[cursor_x]
  cmp ebx,eax
  jle .dc_have
  mov ebx,eax
.dc_have:
  mov rax,r9
  mov edx,[cursor_x]
  mov ecx,ebx
  call split_wide
  mov r8,r9
  mov edx,[cursor_x]
.dc_loop:
  mov ecx,edx
  add ecx,ebx
  cmp ecx,[cols]
  jge .dc_blank
  mov rax,[r8+rcx*CELL_BYTES]
  mov [r8+rdx*CELL_BYTES],rax
  inc edx
  jmp .dc_loop
.dc_blank:
  call blank_cell
.dc_clear:
  cmp edx,[cols]
  jge .dc_end
  mov [r8+rdx*CELL_BYTES],rax
  inc edx
  jmp .dc_clear
.dc_end:
  mov eax,[cursor_y]
  call mark_row
  ret
.setmode:
  mov dl,1
  jmp csi_mode
.resetmode:
  xor edx,edx
  jmp csi_mode
.status:
  cmp dword [csi_args],6
  jne .ready
  jmp report_cursor
.ready:
  cmp dword [csi_args],5
  jne .done
  cmp byte [csi_private],0
  jne .done
  lea rsi,[status_ok]
  mov edx,status_ok_len
  jmp pty_write
.identity:
  cmp byte [csi_private],0
  jne .done
  lea rsi,[device_id]
  mov edx,device_id_len
  jmp pty_write

clamp_cursor:
  cmp dword [cursor_y],0
  jge .cy_ok
  mov dword [cursor_y],0
.cy_ok:
  mov eax,[rows]
  dec eax
  cmp [cursor_y],eax
  jle .cy_max
  mov [cursor_y],eax
.cy_max:
  cmp dword [cursor_x],0
  jge .cx_ok
  mov dword [cursor_x],0
.cx_ok:
  mov eax,[cols]
  dec eax
  cmp [cursor_x],eax
  jle .cx_max
  mov [cursor_x],eax
.cx_max:
  mov byte [wrap_next],0
  ret

; ecx=endCol, edx=startCol, esi=row; inclusive range.
clear_range:
  push rbx
  mov ebx,ecx
  mov eax,esi
  call rowaddr
  mov ecx,ebx
  sub ecx,edx
  inc ecx
  jle .none
  call split_wide
  lea rdi,[rax+rdx*CELL_BYTES]
  call blank_cell
  rep stosq
  ; Erasing through the last column also ends a soft-wrapped line here.
  lea eax,[rbx+1]
  cmp eax,[cols]
  jl .marked
  mov eax,esi
  call clear_row_wrap
.marked:
  mov eax,esi
  call mark_row
.none:
  pop rbx
  ret

csi_erase_line:
  mov eax,[csi_args]
  mov edx,[cursor_x]
  mov ecx,[cols]
  dec ecx
  cmp eax,0
  je .clear
  xor edx,edx
  cmp eax,1
  je .first
  cmp eax,2
  jne .done
  jmp .clear
.first:
  mov ecx,[cursor_x]
.clear:
  mov esi,[cursor_y]
  call clear_range
.done:
  ret

csi_erase_display:
  mov ebx,[csi_args]
  cmp ebx,3
  jne .normal
  mov dword [histcount],0
  mov dword [view],0
  mov byte [selection_active],0
  call invalidate_all
  ret
.normal:
  cmp ebx,0
  jne .not_zero
  mov edi,[cursor_y]
  mov [erase_first],edi
  mov eax,[rows]
  dec eax
  mov [erase_last],eax
  jmp .go
.not_zero:
  cmp ebx,1
  jne .all
  mov dword [erase_first],0
  mov eax,[cursor_y]
  mov [erase_last],eax
  jmp .go
.all:
  cmp ebx,2
  jne .done
  mov dword [erase_first],0
  mov eax,[rows]
  dec eax
  mov [erase_last],eax
.go:
  mov r14d,[erase_first]
.loop:
  cmp r14d,[erase_last]
  jg .done
  xor edx,edx
  mov ecx,[cols]
  dec ecx
  cmp ebx,0
  jne .not_start
  cmp r14d,[cursor_y]
  jne .not_start
  mov edx,[cursor_x]
.not_start:
  cmp ebx,1
  jne .not_end
  cmp r14d,[cursor_y]
  jne .not_end
  mov ecx,[cursor_x]
.not_end:
  mov esi,r14d
  call clear_range
  inc r14d
  jmp .loop
.done:
  ret

csi_sgr:
  xor esi,esi
.loop:
  cmp esi,[csi_count]
  jg .done
  mov eax,[csi_args+rsi*4]
  cmp eax,0
  je .reset
  cmp eax,1
  je .bold
  cmp eax,2
  je .dim
  cmp eax,8
  je .invisible
  cmp eax,28
  je .visible
  cmp eax,9
  je .strike
  cmp eax,29
  je .no_strike
  cmp eax,21
  je .underline_on            ; double underline, drawn as a single one
  cmp eax,22
  je .normal
  cmp eax,3
  je .italic
  cmp eax,23
  je .no_italic
  cmp eax,4
  je .underline
  cmp eax,24
  je .no_underline
  cmp eax,7
  je .inverse
  cmp eax,27
  je .uninverse
  cmp eax,30
  jb .other
  cmp eax,37
  jle .fg
  cmp eax,39
  je .fg_default
  cmp eax,40
  jb .other
  cmp eax,47
  jle .bg
  cmp eax,49
  je .bg_default
  cmp eax,90
  jb .other
  cmp eax,97
  jle .bright_fg
  cmp eax,100
  jb .other
  cmp eax,107
  jle .bright_bg
.other:
  cmp eax,38
  je .extended
  cmp eax,48
  je .extended
  cmp eax,58                  ; underline color: parsed, not displayed
  je .extended
  jmp .advance
.reset:
  mov dword [curattr],STYLE_DEFAULT
  jmp .advance
.bold:
  or dword [curattr],STYLE_BOLD
  jmp .advance
.dim:
  or dword [curattr],STYLE_DIM
  jmp .advance
.invisible:
  or dword [curattr],STYLE_INVISIBLE
  jmp .advance
.visible:
  and dword [curattr],7fffffffh
  jmp .advance
.strike:
  or dword [curattr],STYLE_STRIKE
  jmp .advance
.no_strike:
  and dword [curattr],not STYLE_STRIKE
  jmp .advance
.italic:
  or dword [curattr],STYLE_ITALIC
  jmp .advance
.no_italic:
  and dword [curattr],not STYLE_ITALIC
  jmp .advance
.underline:
  lea ecx,[rsi+1]
  cmp ecx,[csi_count]
  jg .underline_on
  cmp byte [csi_separator+rcx],':'
  jne .underline_on
  cmp dword [csi_args+rcx*4],0 ; 4:0 is off, 4:1..4:5 are line styles
  je .no_underline
.underline_on:
  or dword [curattr],STYLE_UNDERLINE
  jmp .advance
.no_underline:
  and dword [curattr],not STYLE_UNDERLINE
  jmp .advance
.normal:
  and dword [curattr],not (STYLE_BOLD+STYLE_DIM)
  jmp .advance
.inverse:
  or dword [curattr],STYLE_INVERSE
  jmp .advance
.uninverse:
  and dword [curattr],not STYLE_INVERSE
  jmp .advance
.fg:
  sub eax,30
  and dword [curattr],not STYLE_INDEX_MASK
  or [curattr],eax
  jmp .advance
.bg:
  sub eax,40
  shl eax,STYLE_BG_SHIFT
  and dword [curattr],not STYLE_BG_MASK
  or [curattr],eax
  jmp .advance
.bright_fg:
  sub eax,82
  and dword [curattr],not STYLE_INDEX_MASK
  or [curattr],eax
  jmp .advance
.bright_bg:
  sub eax,92
  shl eax,STYLE_BG_SHIFT
  and dword [curattr],not STYLE_BG_MASK
  or [curattr],eax
  jmp .advance
.fg_default:
  and dword [curattr],not STYLE_INDEX_MASK
  or dword [curattr],7
  jmp .advance
.bg_default:
  and dword [curattr],not STYLE_BG_MASK
  jmp .advance
.extended:
  mov ebx,eax
  mov ecx,esi
  inc ecx
  cmp ecx,[csi_count]
  jg .advance
  cmp dword [csi_args+rcx*4],5
  jne .rgb
  inc esi
  inc ecx
  cmp ecx,[csi_count]
  jg .advance
  mov eax,[csi_args+rcx*4]
  and eax,255
  inc esi
  jmp .ext_set
.rgb:
  cmp dword [csi_args+rcx*4],2
  jne .advance
  mov r10d,esi
  add r10d,2                 ; first RGB component for 38;2;R;G;B
  cmp byte [csi_separator+rsi+1],':'
  jne .rgb_args
  lea ecx,[rsi+5]
  cmp ecx,[csi_count]
  jg .rgb_args               ; 38:2:R:G:B, without a colorspace
  cmp byte [csi_separator+rcx],':'
  jne .rgb_args
  inc r10d                   ; 38:2:<colorspace>:R:G:B (empty is 0)
.rgb_args:
  lea ecx,[r10+2]
  cmp ecx,[csi_count]
  jg .advance
  ; Store true RGB in a shared palette; cells stay eight bytes wide.
  ; Clamp malformed components before packing (CSI numbers may be 65535).
  mov eax,[csi_args+r10*4]
  cmp eax,255
  jbe .red_ok
  mov eax,255
.red_ok:
  shl eax,16
  mov edi,eax
  mov eax,[csi_args+r10*4+4]
  cmp eax,255
  jbe .green_ok
  mov eax,255
.green_ok:
  shl eax,8
  or edi,eax
  mov eax,[csi_args+r10*4+8]
  cmp eax,255
  jbe .blue_ok
  mov eax,255
.blue_ok:
  or edi,eax
  cmp ebx,58
  je .rgb_parsed
  call color_lookup_rgb
.rgb_parsed:
  mov esi,r10d
  add esi,2
.ext_set:
  cmp ebx,58
  je .advance
  cmp ebx,38
  jne .ext_bg
  and dword [curattr],not STYLE_INDEX_MASK
  or [curattr],eax
  jmp .advance
.ext_bg:
  shl eax,STYLE_BG_SHIFT
  and dword [curattr],not STYLE_BG_MASK
  or [curattr],eax
.advance:
  inc esi
  cmp esi,[csi_count]
  jg .done
  cmp byte [csi_separator+rsi],':'
  je .advance                 ; leftover subparameters are not SGR codes
  jmp .loop
.done:
  ret

csi_cup:
  mov edi,0
  call param1
  dec eax
  mov ebx,eax
  mov edi,1
  call param1
  dec eax
  mov [cursor_x],eax
  mov [cursor_y],ebx
  jmp clamp_cursor

; CSI ?h/?l (DEC private modes) and non-private insert mode.
csi_mode:
  mov [mode_on],dl
  xor r14d,r14d
.loop:
  cmp r14d,[csi_count]
  jg .done
  mov eax,[csi_args+r14*4]
  cmp byte [csi_private],0
  je .normal
  cmp eax,25
  je .cursor
  cmp eax,1049
  je .altscreen
  cmp eax,1047
  je .altscreen
  cmp eax,47
  je .altscreen
  cmp eax,1048
  je .save_cursor_only
  cmp eax,2004
  je .bracket
  cmp eax,1000
  je .mouse
  cmp eax,1002
  je .mouse
  cmp eax,1003
  je .mouse
  cmp eax,1004
  je .focus
  cmp eax,1007
  je .alternate_scroll
  cmp eax,2026
  je .synchronized
  cmp eax,1006
  je .sgr_mouse
  cmp eax,1
  je .app_cursor
  cmp eax,7
  je .wrap
  jmp .next
.normal:
  cmp eax,4
  jne .next
  mov al,[mode_on]
  mov [insert_mode],al
  jmp .next
.cursor:
  movzx eax,byte [mode_on]
  mov [cursor_show],eax
  call invalidate_all
  jmp .next
.save_cursor_only:
  ; DECSC/DECRC without changing the active screen.
  cmp byte [mode_on],0
  je .private_restore
  call save_cursor
  jmp .next
.private_restore:
  call restore_cursor
  jmp .next
.altscreen:
  mov al,[mode_on]
  cmp [altscreen],al
  je .next
  test al,al
  jz .restore_main
  ; Save the live-screen state BEFORE activating the alternate buffer.
  ; Editors legitimately change SGR, scroll region, charset, cursor mode,
  ; etc. Those changes must not leak back into the shell on exit.
  mov eax,[cursor_x]
  mov [main_x],eax
  mov eax,[cursor_y]
  mov [main_y],eax
  mov eax,[saved_x]
  mov [main_saved_x],eax
  mov eax,[saved_y]
  mov [main_saved_y],eax
  mov eax,[saved_attr]
  mov [main_saved_attr],eax
  mov al,[saved_graphics]
  mov [main_saved_graphics],al
  mov eax,[curattr]
  mov [main_attr],eax
  mov eax,[top]
  mov [main_top],eax
  mov eax,[bottom]
  mov [main_bottom],eax
  mov eax,[view]
  mov [main_view],eax
  mov eax,[cursor_show]
  mov [main_cursor_show],eax
  mov eax,[wrap_enable]
  mov [main_wrap_enable],eax
  mov al,[wrap_next]
  mov [main_wrap_next],al
  mov al,[insert_mode]
  mov [main_insert_mode],al
  mov al,[dec_graphics]
  mov [main_dec_graphics],al
  mov al,[app_cursor]
  mov [main_app_cursor],al
  mov al,[bracketed]
  mov [main_bracketed],al
  mov al,[mouse_mode]
  mov [main_mouse_mode],al
  mov al,[mouse_sgr]
  mov [main_mouse_sgr],al

  mov byte [altscreen],1
  mov byte [selecting],0
  mov byte [selection_active],0
  lea rdi,[alternate]
  xor eax,eax
  mov ecx,MAXROW*MAXCOL
  rep stosq
  call reset_saved_cursor
  call kitty_swap_screens
  mov dword [top],0
  mov eax,[rows]
  dec eax
  mov [bottom],eax
  mov dword [curattr],7
  mov dword [view],0
  mov byte [wrap_next],0
  mov byte [insert_mode],0
  mov byte [dec_graphics],0
  call invalidate_all
  jmp .next
.restore_main:
  call kitty_swap_screens
  mov byte [altscreen],0
  mov byte [selecting],0
  mov byte [selection_active],0
  mov eax,[main_x]
  mov [cursor_x],eax
  mov eax,[main_y]
  mov [cursor_y],eax
  mov eax,[main_saved_x]
  mov [saved_x],eax
  mov eax,[main_saved_y]
  mov [saved_y],eax
  mov eax,[main_saved_attr]
  mov [saved_attr],eax
  mov al,[main_saved_graphics]
  mov [saved_graphics],al
  mov eax,[main_attr]
  mov [curattr],eax
  mov eax,[main_top]
  mov [top],eax
  mov eax,[main_bottom]
  mov [bottom],eax
  mov eax,[main_view]
  mov [view],eax
  mov eax,[main_cursor_show]
  mov [cursor_show],eax
  mov eax,[main_wrap_enable]
  mov [wrap_enable],eax
  mov al,[main_wrap_next]
  mov [wrap_next],al
  mov al,[main_insert_mode]
  mov [insert_mode],al
  mov al,[main_dec_graphics]
  mov [dec_graphics],al
  mov al,[main_app_cursor]
  mov [app_cursor],al
  mov al,[main_bracketed]
  mov [bracketed],al
  mov al,[main_mouse_mode]
  mov [mouse_mode],al
  mov al,[main_mouse_sgr]
  mov [mouse_sgr],al
  mov eax,[rows]
  dec eax
  mov [bottom],eax
  mov dword [top],0
  call clamp_cursor
  ; Normal-screen contents never belonged to the alternate buffer;
  ; force every visible row to be repainted after the switch.
  call invalidate_all
  jmp .next
.bracket:
  mov al,[mode_on]
  mov [bracketed],al
  jmp .next
.mouse:
  mov cl,[mode_on]            ; 1: press/release only
  cmp eax,1000
  je .mouse_set
  add cl,cl                   ; 2: also report drags
  cmp eax,1002
  je .mouse_set
  add cl,[mode_on]            ; 3: report all motion
.mouse_set:
  mov [mouse_mode],cl
  jmp .next
.focus:
  mov al,[mode_on]
  mov [focus_mode],al
  jmp .next
.alternate_scroll:
  mov al,[mode_on]
  xor al,1
  mov [alt_scroll_off],al
  jmp .next
.synchronized:
  mov al,[mode_on]
  mov [sync_mode],al
  test al,al
  jz .next
  call frame_clock
  add rax,SYNC_TIMEOUT_NS
  mov [sync_deadline],rax
  jmp .next
.sgr_mouse:
  mov al,[mode_on]
  mov [mouse_sgr],al
  jmp .next
.app_cursor:
  mov al,[mode_on]
  mov [app_cursor],al
  jmp .next
.wrap:
  movzx eax,byte [mode_on]
  mov [wrap_enable],eax
.next:
  inc r14d
  jmp .loop
.done:
  ret

terminal_reset:
  mov byte [selection_active],0
  mov byte [selecting],0
  mov dword [cursor_show],1
  mov dword [wrap_enable],1
  mov byte [wrap_next],0
  mov byte [dec_graphics],0
  mov byte [app_cursor],0
  mov byte [bracketed],0
  mov byte [mouse_mode],0
  mov byte [mouse_sgr],0
  mov byte [focus_mode],0
  mov byte [alt_scroll_off],0
  mov byte [sync_mode],0
  mov byte [cursor_style],0
  pxor xmm0,xmm0
  movdqu dqword [kitty_state],xmm0
  movdqu dqword [kitty_other],xmm0
  call reset_saved_cursor
  call reset_tabs
  mov dword [curattr],7
  mov dword [top],0
  mov eax,[rows]
  dec eax
  mov [bottom],eax
  mov dword [cursor_x],0
  mov dword [cursor_y],0
  mov dword [view],0
  mov byte [altscreen],0
  mov dword [head],0
  mov dword [histcount],0
  mov byte [insert_mode],0
  lea rdi,[history]
  xor eax,eax
  mov ecx,MAXROW*MAXCOL
  rep stosq
  lea rdi,[row_wrap]
  mov ecx,RING
  rep stosb
  call invalidate_all
  ret

; Queue all input before attempting a nonblocking PTY write. A partial
; write/EAGAIN leaves the remainder in the queue until POLLOUT. The caller
; may immediately free its source memory (notably XGetWindowProperty data).
; rsi=bytes, rdx=count. Interactive callers snap the scrollback separately.
pty_write:
  push rbx
  push r12
  push r13
  test rdx,rdx
  jz .done
  mov r12,rsi
  mov r13,rdx
  ; Most keystrokes fit in a single write: avoid allocating/copying.
  ; If the PTY accepts only a prefix, enqueue precisely the remainder.
  cmp qword [pty_used],0
  jne .append
  mov edi,[ptyfd]
  ccall write
  test rax,rax
  jle .append
  cmp rax,r13
  jae .done
  add r12,rax
  sub r13,rax
.append:
  mov rbx,[pty_used]
  add rbx,r13
  jc .oom
  cmp rbx,[pty_capacity]
  jbe .copy
  mov rdx,[pty_capacity]
  test rdx,rdx
  jnz .grow
  mov edx,65536
.grow:
  cmp rdx,rbx
  jae .reserve
  shl rdx,1
  jc .oom
  jmp .grow
.reserve:
  mov [pty_new_capacity],rdx
  mov rdi,[pty_buffer]
  mov rsi,rdx
  ccall realloc
  test rax,rax
  jz .oom
  mov [pty_buffer],rax
  mov rdx,[pty_new_capacity]
  mov [pty_capacity],rdx
.copy:
  mov rdi,[pty_buffer]
  add rdi,[pty_used]
  mov rsi,r12
  mov rdx,r13
  ccall memcpy
  mov [pty_used],rbx
  call pty_flush
.done:
  pop r13
  pop r12
  pop rbx
  ret
.oom:
  lea rdi,[error_pty_queue]
  call fatal

; Drain pending input without blocking. The poll mask follows queue state.
pty_flush:
  push rbx
.loop:
  mov rbx,[pty_used]
  sub rbx,[pty_sent]
  jz .empty
  mov edi,[ptyfd]
  mov rsi,[pty_buffer]
  add rsi,[pty_sent]
  mov rdx,rbx
  ccall write
  test rax,rax
  jle .blocked                 ; EAGAIN/EINTR or closed PTY
  add [pty_sent],rax
  jmp .loop
.empty:
  mov qword [pty_used],0
  mov qword [pty_sent],0
  mov word [pollfds+PollFd.events],POLLIN
  pop rbx
  ret
.blocked:
  mov word [pollfds+PollFd.events],POLLIN+POLLOUT
  pop rbx
  ret

; Return a stable 12-bit color ID for an RGB value in edi (RRGGBB).
; IDs 0..255 retain xterm palette semantics; the others are exact RGB.
; An exhausted RGB palette degrades to the xterm cube without overwriting
; colors still referenced by scrollback or the alternate screen.
color_lookup_rgb:
  mov edx,PALETTE_RGB_FIRST
.find:
  cmp edx,[rgb_next]
  jae .insert
  cmp edi,[rgb_values+rdx*4]
  je .found
  inc edx
  jmp .find
.found:
  mov eax,edx
  ret
.insert:
  cmp edx,PALETTE_CAP
  jae .full
  mov [rgb_values+rdx*4],edi
  inc dword [rgb_next]
  mov eax,edx
  ret
.full:
  ; 6x6x6 fallback only if all 3840 RGB slots have been used.
  mov r8d,edi
  mov eax,edi
  shr eax,16
  imul eax,5
  add eax,127
  xor edx,edx
  mov ecx,255
  div ecx
  imul eax,36
  mov r9d,eax
  mov eax,r8d
  shr eax,8
  and eax,255
  imul eax,5
  add eax,127
  xor edx,edx
  div ecx
  imul eax,6
  add r9d,eax
  mov eax,r8d
  and eax,255
  imul eax,5
  add eax,127
  xor edx,edx
  div ecx
  add eax,r9d
  add eax,16
  ret

; edi = color index (PALETTE_CAP+n is color n, dimmed); eax = 0RRGGBBh.
color_rgb:
  push rbx
  mov ebx,edi
  and ebx,PALETTE_CAP-1
  mov r9d,edi
  cmp ebx,255
  ja .custom
  cmp ebx,15
  jg .other
  mov eax,[ansi16+rbx*4]
  jmp .ready
.other:
  cmp ebx,231
  jg .gray
  lea eax,[rbx-16]
  xor edx,edx
  mov ecx,36
  div ecx
  mov esi,eax                  ; red 0..5
  mov eax,edx
  xor edx,edx
  mov ecx,6
  div ecx                      ; eax=green, edx=blue
  movzx ecx,byte [cube+rsi]
  shl ecx,8
  mov cl,[cube+rax]
  shl ecx,8
  mov cl,[cube+rdx]
  mov eax,ecx
  jmp .ready
.custom:
  mov eax,[rgb_values+rbx*4]
  jmp .ready
.gray:
  lea eax,[rbx-232]
  imul eax,10
  add eax,8
  imul eax,010101h
.ready:
  test r9d,PALETTE_CAP
  jz .done
  ; Dim: halfway towards the default background.
  shr eax,1
  and eax,7f7f7fh
  mov ecx,[ansi16]
  shr ecx,1
  and ecx,7f7f7fh
  add eax,ecx
.done:
  pop rbx
  ret

; Get a color, allocate only on first use. Input edi = 13-bit color index.
; Return rax = &XftColor. Does not preserve caller-saved registers.
ensure_color:
  push rbx
  mov ebx,edi
  cmp ebx,PALETTE_CAP*2-1
  jbe .valid
  mov ebx,7
.valid:
  lea rax,[colormap_xft]
  lea rax,[rax+rbx*8]
  lea rax,[rax+rbx*8]         ; 16 bytes per XftColor
  lea rcx,[color_ready]
  cmp byte [rcx+rbx],0
  jne .done
  mov edi,ebx
  call color_rgb
  ; XRenderColor {uint16 red,green,blue,alpha}
  mov ecx,eax
  shr ecx,16
  imul ecx,257
  mov word [render_color+XRenderColor.red],cx
  mov ecx,eax
  shr ecx,8
  and ecx,255
  imul ecx,257
  mov word [render_color+XRenderColor.green],cx
  mov ecx,eax
  and ecx,255
  imul ecx,257
  mov word [render_color+XRenderColor.blue],cx
  mov word [render_color+XRenderColor.alpha],65535
  mov rdi,[dpy]
  mov rsi,[visual]
  mov rdx,[cmap]
  lea rcx,[render_color]
  lea r8,[colormap_xft]
  lea r8,[r8+rbx*8]
  lea r8,[r8+rbx*8]
  ccall XftColorAllocValue
  lea rdx,[color_ready]
  mov byte [rdx+rbx],1
  lea rax,[colormap_xft]
  lea rax,[rax+rbx*8]
  lea rax,[rax+rbx*8]
.done:
  pop rbx
  ret

; Retrieve effective colors for a cell (attrs):
; edi=attribute. eax=effective fg index, edx=effective bg index.
cell_colors:
  mov eax,edi
  and eax,STYLE_INDEX_MASK
  mov edx,edi
  shr edx,STYLE_BG_SHIFT
  and edx,STYLE_INDEX_MASK
  test edi,STYLE_BOLD
  jz .no_bold
  cmp eax,8
  jae .no_bold
  add eax,8
.no_bold:
  test edi,STYLE_INVERSE
  jz .done
  xchg eax,edx
.done:
  test edi,STYLE_DIM
  jz .not_dim
  or eax,PALETTE_CAP
.not_dim:
  test edi,edi
  jns .visible
  mov eax,edx                 ; concealed text takes the background color
.visible:
  ret

; Pick an Xft face for the SGR bold/italic attributes. Lazy loading keeps the
; preconnected terminal startup path as light as the original regular face.
; Input EDI=cell style, returns RAX=XftFont*; preserve RBX.
select_font:
  mov eax,edi
  and eax,STYLE_FONT_MASK
  jz .regular
  push rbx
  cmp eax,STYLE_BOLD
  je .bold
  cmp eax,STYLE_ITALIC
  je .italic
  lea rbx,[font_bolditalic]
  lea rdx,[font_bolditalic_spec]
  jmp .choose
.bold:
  lea rbx,[font_bold]
  lea rdx,[font_bold_spec]
  jmp .choose
.italic:
  lea rbx,[font_italic]
  lea rdx,[font_italic_spec]
.choose:
  mov rax,[rbx]
  test rax,rax
  jnz .done
  mov rdi,[dpy]
  mov esi,[screen]
  ccall XftFontOpenName
  test rax,rax
  jnz .store
  mov rax,[font]
.store:
  mov [rbx],rax
.done:
  pop rbx
  ret
.regular:
  mov rax,[font]
  ret

; Draw a filled cell rectangle using eighth-cell coordinates (0..8).
; EDI=x0, ESI=y0, EDX=x1, ECX=y1; each maps to an exact integer pixel
; boundary. Adjacent fractions tile with no antialiasing or 1px seams.
gfx_fraction_rect:
  mov r10d,[cell_w]
  imul edi,r10d
  shr edi,3
  imul edx,r10d
  shr edx,3
  sub edx,edi
  mov r8d,edx
  mov r10d,[cell_h]
  imul esi,r10d
  shr esi,3
  imul ecx,r10d
  shr ecx,3
  sub ecx,esi
  mov r9d,ecx
  mov edx,edi
  add edx,[gfx_x]
  mov ecx,esi
  add ecx,[paint_y]
  mov rdi,[draw]
  mov rsi,[gfx_color]
  ccall XftDrawRect
  ret

; EDX=x0 pixels, ECX=y0 pixels, R8D=width, R9D=height.
gfx_pixel_rect:
  add edx,[gfx_x]
  add ecx,[paint_y]
  mov rdi,[draw]
  mov rsi,[gfx_color]
  ccall XftDrawRect
  ret

; EDI=codepoint, EBX=effective foreground, R12=column.
; Returns EAX=1 if drawn, EAX=0 if it should go through Xft.
; Render geometric Unicode blocks and box-drawing as exact cell-aligned
; primitives instead of relying on font ink, which may have side bearings
; or a shortened ascent/descent. This fixes image half-block seams as well.
draw_graphics:
  cmp edi,2500h
  jb .unhandled
  cmp edi,256dh
  jb .box_range
  cmp edi,2570h
  jbe .rounded_box
.box_range:
  cmp edi,257fh
  jbe .box
  cmp edi,2580h
  je .upper_half
  cmp edi,2581h
  jb .unhandled
  cmp edi,2587h
  jbe .lower_eighths
  cmp edi,2588h
  je .full
  cmp edi,258fh
  jbe .left_eighths
  cmp edi,2590h
  je .right_half
  cmp edi,2594h
  je .upper_eighth
  cmp edi,2595h
  je .right_eighth
  cmp edi,2596h
  jb .unhandled           ; U+2591..2593 are true shaded glyphs
  cmp edi,259fh
  ja .unhandled
  sub edi,2596h
  lea rax,[gfx_quadrants]
  movzx r15d,byte [rax+rdi]
  call .prepare
  test r15b,4              ; top-left
  jz .q_tr
  xor edi,edi
  xor esi,esi
  mov edx,4
  mov ecx,4
  call gfx_fraction_rect
.q_tr:
  test r15b,8              ; top-right
  jz .q_bl
  mov edi,4
  xor esi,esi
  mov edx,8
  mov ecx,4
  call gfx_fraction_rect
.q_bl:
  test r15b,1              ; bottom-left
  jz .q_br
  xor edi,edi
  mov esi,4
  mov edx,4
  mov ecx,8
  call gfx_fraction_rect
.q_br:
  test r15b,2              ; bottom-right
  jz .handled
  mov edi,4
  mov esi,4
  mov edx,8
  mov ecx,8
  call gfx_fraction_rect
  jmp .handled
.rounded_box:
  ; U+256D..2570 rounded corners. The three connecting pixels form a
  ; small 4-connected arc, with horizontal/vertical arms reaching the
  ; exact cell edges (no breaks where a curved corner meets a straight line).
  sub edi,256dh
  mov r15d,edi                  ; 0=down/right, 1=down/left,
                                 ; 2=up/left,    3=up/right
  call .prepare
  cmp r15d,0
  je .arc_right
  cmp r15d,3
  je .arc_right
  ; Left arm, stopping two pixels before the vertical center.
  xor edx,edx
  mov r8d,[cell_w]
  shr r8d,1
  sub r8d,1
  jmp .arc_hdraw
.arc_right:
  mov edx,[cell_w]
  shr edx,1
  add edx,2
  mov r8d,[cell_w]
  sub r8d,edx
.arc_hdraw:
  mov ecx,[cell_h]
  shr ecx,1
  mov r9d,1
  call gfx_pixel_rect
  ; Vertical arm, stopping two pixels before the horizontal center.
  mov edx,[cell_w]
  shr edx,1
  cmp r15d,0
  je .arc_down
  cmp r15d,1
  je .arc_down
  xor ecx,ecx
  mov r9d,[cell_h]
  shr r9d,1
  sub r9d,1
  jmp .arc_vdraw
.arc_down:
  mov ecx,[cell_h]
  shr ecx,1
  add ecx,2
  mov r9d,[cell_h]
  sub r9d,ecx
.arc_vdraw:
  mov r8d,1
  call gfx_pixel_rect
  ; Join the arms with a smooth-ish three-pixel quarter bend.
  mov edx,[cell_w]
  shr edx,1
  cmp r15d,0
  je .arc_bend_right
  cmp r15d,3
  je .arc_bend_right
  dec edx
  jmp .arc_bend_first
.arc_bend_right:
  inc edx
.arc_bend_first:
  mov ecx,[cell_h]
  shr ecx,1
  mov r8d,1
  mov r9d,1
  call gfx_pixel_rect
  mov edx,[cell_w]
  shr edx,1
  cmp r15d,0
  je .arc_bend_second_right
  cmp r15d,3
  je .arc_bend_second_right
  dec edx
  jmp .arc_bend_second_x
.arc_bend_second_right:
  inc edx
.arc_bend_second_x:
  mov ecx,[cell_h]
  shr ecx,1
  cmp r15d,1
  jle .arc_bend_second_down
  dec ecx
  jmp .arc_bend_second_draw
.arc_bend_second_down:
  inc ecx
.arc_bend_second_draw:
  mov r8d,1
  mov r9d,1
  call gfx_pixel_rect
  mov edx,[cell_w]
  shr edx,1
  mov ecx,[cell_h]
  shr ecx,1
  cmp r15d,1
  jle .arc_bend_third_down
  dec ecx
  jmp .arc_bend_third_draw
.arc_bend_third_down:
  inc ecx
.arc_bend_third_draw:
  mov r8d,1
  mov r9d,1
  call gfx_pixel_rect
  jmp .handled
.box:
  sub edi,2500h
  lea rax,[gfx_box_segments]
  movzx r15d,byte [rax+rdi]
  test r15d,r15d
  jz .unhandled
  call .prepare
  ; Segment bits: 1=left, 2=right, 4=up, 8=down.
  ; Every arm touches the cell edge; crossing arms overlap by one pixel.
  test r15b,3
  jz .box_vertical
  xor edx,edx
  test r15b,1
  jnz .box_left_ok
  mov edx,[cell_w]
  shr edx,1
.box_left_ok:
  mov r8d,[cell_w]
  test r15b,2
  jnz .box_right_ok
  shr r8d,1
  inc r8d
.box_right_ok:
  sub r8d,edx
  mov ecx,[cell_h]
  shr ecx,1
  mov r9d,1
  call gfx_pixel_rect
.box_vertical:
  test r15b,12
  jz .handled
  mov edx,[cell_w]
  shr edx,1
  xor ecx,ecx
  test r15b,4
  jnz .box_up_ok
  mov ecx,[cell_h]
  shr ecx,1
.box_up_ok:
  mov r9d,[cell_h]
  test r15b,8
  jnz .box_down_ok
  shr r9d,1
  inc r9d
.box_down_ok:
  sub r9d,ecx
  mov r8d,1
  call gfx_pixel_rect
  jmp .handled
.upper_half:
  call .prepare
  xor edi,edi
  xor esi,esi
  mov edx,8
  mov ecx,4
  call gfx_fraction_rect
  jmp .handled
.lower_eighths:
  sub edi,2580h
  mov r15d,edi
  call .prepare
  xor edi,edi
  mov esi,8
  sub esi,r15d
  mov edx,8
  mov ecx,8
  call gfx_fraction_rect
  jmp .handled
.full:
  call .prepare
  xor edi,edi
  xor esi,esi
  mov edx,8
  mov ecx,8
  call gfx_fraction_rect
  jmp .handled
.left_eighths:
  mov r15d,2590h
  sub r15d,edi
  call .prepare
  xor edi,edi
  xor esi,esi
  mov edx,r15d
  mov ecx,8
  call gfx_fraction_rect
  jmp .handled
.right_half:
  call .prepare
  mov edi,4
  xor esi,esi
  mov edx,8
  mov ecx,8
  call gfx_fraction_rect
  jmp .handled
.upper_eighth:
  call .prepare
  xor edi,edi
  xor esi,esi
  mov edx,8
  mov ecx,1
  call gfx_fraction_rect
  jmp .handled
.right_eighth:
  call .prepare
  mov edi,7
  xor esi,esi
  mov edx,8
  mov ecx,8
  call gfx_fraction_rect
  jmp .handled
.prepare:
  push rdi
  mov edi,ebx
  call ensure_color
  mov [gfx_color],rax
  pop rdi
  mov eax,r12d
  imul eax,[cell_w]
  add eax,PAD
  mov [gfx_x],eax
  ret
.handled:
  mov eax,1
  ret
.unhandled:
  xor eax,eax
  ret

; Render dirty rows. XPresent's offscreen path batches default background
; fills. Direct fallback clears and redraws each row in sequence so that
; lower rows are not left unpainted while upper rows are being drawn.
render:
  push rbx
  push r12
  push r13
  push r14
  push r15
  ; A dirty row is only a *candidate*. Compare against the retained
  ; pixmap's last painted cell image, and determine the smallest paint span.
  ; The one-cell halo allows italic/overhanging glyphs to be repainted.
  ; A changed cursor row is forced separately below.
  mov dword [paint_rows],0
  xor r13d,r13d
.prepare:
  cmp r13d,[rows]
  jge .prepared
  cmp byte [dirty+r13],0
  je .prepare_next
  mov dword [paint_x0+r13*4],0
  mov eax,[cols]
  mov [paint_x1+r13*4],eax
  cmp byte [dirty+r13],2
  je .commit_snapshot
  ; The highlight is filled across the row, so repaint all of its text.
  cmp byte [selection_active],0
  jne .commit_snapshot
  cmp byte [paint_valid+r13],0
  je .commit_snapshot
  mov eax,r13d
  call visaddr
  mov r14,rax
  lea r15,[paint_snapshot]
  mov eax,r13d
  shl rax,RBITS
  add r15,rax
  xor ecx,ecx
  ; SSE4.1 PTEST compares two packed 8-byte cells per iteration.
  ; Unaligned loads also handle odd terminal widths safely.
.first_difference:
  mov eax,[cols]
  sub eax,ecx
  cmp eax,2
  jb .first_scalar
  movdqu xmm0,[r14+rcx*CELL_BYTES]
  movdqu xmm1,[r15+rcx*CELL_BYTES]
  pxor xmm0,xmm1
  ptest xmm0,xmm0
  jnz .first_pair_changed
  add ecx,2
  jmp .first_difference
.first_pair_changed:
  mov rax,[r14+rcx*CELL_BYTES]
  cmp rax,[r15+rcx*CELL_BYTES]
  jne .found_first
  inc ecx
  jmp .found_first
.first_scalar:
  cmp ecx,[cols]
  jae .unchanged_row
  mov rax,[r14+rcx*CELL_BYTES]
  cmp rax,[r15+rcx*CELL_BYTES]
  jne .found_first
  jmp .unchanged_row
.found_first:
  mov [paint_x0+r13*4],ecx
  mov edx,[cols]
.last_difference:
  cmp edx,2
  jb .last_scalar
  lea eax,[edx-2]
  movdqu xmm0,[r14+rax*CELL_BYTES]
  movdqu xmm1,[r15+rax*CELL_BYTES]
  pxor xmm0,xmm1
  ptest xmm0,xmm0
  jnz .last_pair_changed
  sub edx,2
  jmp .last_difference
.last_pair_changed:
  dec edx
  mov rax,[r14+rdx*CELL_BYTES]
  cmp rax,[r15+rdx*CELL_BYTES]
  jne .found_last
  ; Right cell matched; the left cell at edx-1 is changed.
  dec edx
  jmp .found_last
.last_scalar:
  dec edx
  mov rax,[r14+rdx*CELL_BYTES]
  cmp rax,[r15+rdx*CELL_BYTES]
  je .last_difference
.found_last:
  inc edx
  mov [paint_x1+r13*4],edx
  ; One cell of halo on each side keeps overhanging font ink correct.
  test ecx,ecx
  jz .halo_right
  dec ecx
  mov [paint_x0+r13*4],ecx
.halo_right:
  cmp edx,[cols]
  jge .commit_snapshot
  inc edx
  mov [paint_x1+r13*4],edx
.commit_snapshot:
  mov eax,r13d
  call visaddr
  mov rsi,rax
  lea rdi,[paint_snapshot]
  mov eax,r13d
  shl rax,RBITS
  add rdi,rax
  mov ecx,[cols]
  rep movsq
  mov byte [paint_valid+r13],1
  inc dword [paint_rows]
  jmp .prepare_next
.unchanged_row:
  mov byte [dirty+r13],0
.prepare_next:
  inc r13d
  jmp .prepare
.prepared:
  cmp dword [paint_rows],0
  jne .paint_required
  mov byte [dirty_any],0
  jmp .return
.paint_required:
  ; Batch fills to XRender; preserving unchanged cells also preserves
  ; the rest of the retained pixmap, greatly reducing GPU/Xft work.
  mov dword [bg_rect_count],0
  cmp byte [present_active],0
  je .bg_done                   ; direct fallback uses per-row clearing
  xor r12d,r12d
.bg_collect:
  cmp r12d,[rows]
  jge .bg_submit
  cmp byte [dirty+r12],0
  je .bg_collect_next
  mov edx,[bg_rect_count]
  test edx,edx
  jz .bg_new
  mov eax,[bg_last_row]
  inc eax
  cmp eax,r12d
  jne .bg_new
  dec edx
  lea rbx,[bg_rects+rdx*8]
  mov eax,[paint_x0+r12*4]
  imul eax,[cell_w]
  add eax,PAD
  cmp word [rbx+XRectangle.x],ax
  jne .bg_band_overflow
  mov eax,[paint_x1+r12*4]
  sub eax,[paint_x0+r12*4]
  imul eax,[cell_w]
  cmp word [rbx+XRectangle.width],ax
  jne .bg_band_overflow
  movzx ecx,word [rbx+XRectangle.height]
  add ecx,[cell_h]
  cmp ecx,65535                 ; XRectangle height is only 16 bits
  ja .bg_band_overflow
  mov [rbx+XRectangle.height],cx
  jmp .bg_accepted
.bg_band_overflow:
  inc edx                      ; start another band, keep the old one
.bg_new:
  lea rbx,[bg_rects+rdx*8]
  mov eax,[paint_x0+r12*4]
  imul eax,[cell_w]
  add eax,PAD
  mov [rbx+XRectangle.x],ax
  mov eax,r12d
  imul eax,[cell_h]
  add eax,PAD
  mov [rbx+XRectangle.y],ax
  mov eax,[paint_x1+r12*4]
  sub eax,[paint_x0+r12*4]
  imul eax,[cell_w]
  mov [rbx+XRectangle.width],ax
  mov eax,[cell_h]
  mov [rbx+XRectangle.height],ax
  inc dword [bg_rect_count]
.bg_accepted:
  mov [bg_last_row],r12d
.bg_collect_next:
  inc r12d
  jmp .bg_collect
.bg_submit:
  cmp dword [bg_rect_count],0
  je .bg_done
  xor edi,edi
  call ensure_color
  mov rdi,rax
  lea rsi,[bg_rects]
  mov edx,[bg_rect_count]
  call fill_rectangles
.bg_done:
  mov byte [paint_cursor],0
  mov byte [dirty_any],0
  xor r13d,r13d
.row:
  cmp r13d,[rows]
  jge .cursor
  lea rax,[dirty]
  cmp byte [rax+r13],0
  je .row_next
  mov byte [rax+r13],0
  cmp r13d,[cursor_y]
  jne .not_cursor_row
  mov byte [paint_cursor],1
.not_cursor_row:
  mov eax,r13d
  call visaddr
  mov r14,rax                 ; MAXCOL 8-byte cells
  mov eax,r13d
  imul eax,[cell_h]
  add eax,PAD
  mov [paint_y],eax
  ; Direct-window fallback must clear and redraw the SAME row together;
  ; bulk-clearing all rows first caused the original bottom-row dimming.
  cmp byte [present_active],0
  jne .bg_loop_start
  xor edi,edi
  call ensure_color
  mov rsi,rax
  mov rdi,[draw]
  mov edx,[paint_x0+r13*4]
  imul edx,[cell_w]
  add edx,PAD
  mov ecx,[paint_y]
  mov r8d,[paint_x1+r13*4]
  sub r8d,[paint_x0+r13*4]
  imul r8d,[cell_w]
  mov r9d,[cell_h]
  ccall XftDrawRect
.bg_loop_start:
  ; Background runs only in the changed span.
  mov r12d,[paint_x0+r13*4]
.bg_loop:
  cmp r12d,[paint_x1+r13*4]
  jge .fg_start
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  call cell_colors
  mov ebx,edx
  test ebx,ebx
  jz .bg_next
  mov r15d,r12d
.bg_find:
  inc r12d
  cmp r12d,[paint_x1+r13*4]
  jge .bg_draw
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  call cell_colors
  cmp edx,ebx
  je .bg_find
.bg_draw:
  mov edi,ebx
  call ensure_color
  mov rsi,rax
  mov rdi,[draw]
  mov edx,r15d
  imul edx,[cell_w]
  add edx,PAD
  mov ecx,[paint_y]
  mov r8d,r12d
  sub r8d,r15d
  imul r8d,[cell_w]
  mov r9d,[cell_h]
  ccall XftDrawRect
  jmp .bg_loop
.bg_next:
  inc r12d
  jmp .bg_loop
.fg_start:
  ; Overlay the visible mouse-selection range, if any.
  cmp byte [selection_active],0
  je .fg_no_selection
  mov eax,[sel_anchor_y]
  shl eax,COLBITS
  add eax,[sel_anchor_x]
  mov edx,[sel_end_y]
  shl edx,COLBITS
  add edx,[sel_end_x]
  cmp eax,edx
  jle .fg_sel_sorted
  xchg eax,edx
.fg_sel_sorted:
  ; Compare selection's content-relative positions with this visible row.
  mov ebx,r13d
  sub ebx,[view]
  shl ebx,COLBITS
  mov ecx,ebx
  add ecx,[cols]
  dec ecx
  cmp edx,ebx
  jl .fg_no_selection
  cmp eax,ecx
  jg .fg_no_selection
  sub eax,ebx
  jns .fg_sel_start_ok
  xor eax,eax
.fg_sel_start_ok:
  mov [selection_draw_x0],eax
  sub edx,ebx
  cmp edx,[cols]
  jl .fg_sel_end_ok
  mov edx,[cols]
  dec edx
.fg_sel_end_ok:
  mov [selection_draw_x1],edx
  mov edi,4
  call ensure_color
  mov rdi,[draw]
  mov rsi,rax
  mov edx,[selection_draw_x0]
  imul edx,[cell_w]
  add edx,PAD
  mov ecx,[paint_y]
  mov r8d,[selection_draw_x1]
  sub r8d,[selection_draw_x0]
  inc r8d
  imul r8d,[cell_w]
  mov r9d,[cell_h]
  ccall XftDrawRect
.fg_no_selection:
  mov r12d,[paint_x0+r13*4]
.fg_loop:
  cmp r12d,[paint_x1+r13*4]
  jge .underline_start
  test dword [r14+r12*CELL_BYTES+Cell.style],STYLE_WIDE_TRAIL  ; wide rune trailing cell
  jz .fg_not_dummy
  inc r12d
  jmp .fg_loop
.fg_not_dummy:
  mov eax,[r14+r12*CELL_BYTES+Cell.codepoint]
  cmp eax,128
  jae .fg_unicode
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  call cell_colors
  mov ebx,eax                 ; foreground index
  mov eax,[r14+r12*CELL_BYTES+Cell.style]
  and eax,STYLE_FONT_MASK           ; group runs by font face as well as color
  mov [run_style],eax
  mov r15d,r12d              ; run beginning
  lea r9,[glyphs]
  xor r10d,r10d              ; characters in this run
.fg_find:
  cmp r12d,[paint_x1+r13*4]
  jge .fg_draw
  test dword [r14+r12*CELL_BYTES+Cell.style],STYLE_WIDE_TRAIL
  jnz .fg_draw
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  mov eax,edi
  and eax,STYLE_FONT_MASK
  cmp eax,[run_style]
  jne .fg_draw
  call cell_colors
  cmp eax,ebx
  jne .fg_draw
  mov eax,[r14+r12*CELL_BYTES+Cell.codepoint]
  cmp eax,128
  jae .fg_draw
  test eax,eax
  jnz .fg_add
  mov eax,' '
.fg_add:
  mov [r9+r10*4],eax
  inc r10d
  inc r12d
  jmp .fg_find
.fg_draw:
  ; Skip all-space runs: the background already cleared them.
  xor ecx,ecx
.check_run:
  cmp ecx,r10d
  jge .fg_loop
  cmp dword [r9+rcx*4],' '
  jne .fg_actual
  inc ecx
  jmp .check_run
.fg_actual:
  ; Trim blank *edges* of a run. Sending a 256-glyph run for a single
  ; visible letter wastes glyph work and X11 request bytes. Interior
  ; spaces must stay to preserve terminal-cell positioning.
  mov edx,r10d
.trim_last:
  dec edx
  cmp edx,ecx
  jle .trim_done
  cmp dword [r9+rdx*4],' '
  je .trim_last
.trim_done:
  sub edx,ecx
  inc edx
  mov [run_len],edx
  mov [run_glyph_offset],ecx
  add r15d,ecx
  mov edi,[run_style]
  call select_font
  mov [run_font],rax
  mov edi,ebx
  call ensure_color
  mov rdi,[draw]
  mov rsi,rax
  mov rdx,[run_font]
  mov ecx,r15d
  imul ecx,[cell_w]
  add ecx,PAD
  mov r8d,[paint_y]
  add r8d,[ascent]
  mov eax,[run_glyph_offset]
  lea r9,[glyphs+rax*4]
  ; Dedicated 7-arg call with fixed stack restore using global variable.
  mov [stack_save],rsp
  and rsp,-16
  sub rsp,16
  mov qword [rsp],0
  mov eax,[run_len]
  mov [rsp],rax
  call XftDrawString32
  mov rsp,[stack_save]
  jmp .fg_loop
.fg_unicode:
  ; Draw a non-ASCII rune separately at its absolute cell position.
  ; This handles double-width alignment and allows lazy font fallback.
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  call cell_colors
  mov ebx,eax
  call draw_unicode_cell
  inc r12d
  jmp .fg_loop
; Underline, then strikethrough, in contiguous foreground-color runs.
.underline_start:
  mov dword [line_style],STYLE_UNDERLINE
  mov eax,[cell_h]
  sub eax,2
  mov [line_y],eax
.line_start:
  mov r12d,[paint_x0+r13*4]
.ul_loop:
  cmp r12d,[paint_x1+r13*4]
  jge .line_done
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  test edi,[line_style]
  jz .ul_next
  call cell_colors
  mov ebx,eax
  mov r15d,r12d
.ul_find:
  inc r12d
  cmp r12d,[paint_x1+r13*4]
  jge .ul_draw
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  test edi,[line_style]
  jz .ul_draw
  call cell_colors
  cmp eax,ebx
  je .ul_find
.ul_draw:
  mov edi,ebx
  call ensure_color
  mov rdi,[draw]
  mov rsi,rax
  mov edx,r15d
  imul edx,[cell_w]
  add edx,PAD
  mov ecx,[paint_y]
  add ecx,[line_y]
  mov r8d,r12d
  sub r8d,r15d
  imul r8d,[cell_w]
  mov r9d,1
  ccall XftDrawRect
  jmp .ul_loop
.ul_next:
  inc r12d
  jmp .ul_loop
.line_done:
  cmp dword [line_style],STYLE_STRIKE
  je .row_next
  mov dword [line_style],STYLE_STRIKE
  mov eax,[ascent]
  mov ecx,eax
  shr ecx,2
  sub eax,ecx
  mov [line_y],eax              ; about the middle of lowercase letters
  jmp .line_start
.row_next:
  inc r13d
  jmp .row
.cursor:
  ; If this frame did not touch the cursor row, its pixels are still intact.
  cmp byte [paint_cursor],0
  je .flush
  cmp dword [cursor_show],0
  je .flush
  cmp dword [view],0
  jne .flush
  ; Cursor block only if it is within bounds.
  mov eax,[cursor_y]
  cmp eax,[rows]
  jae .flush
  call rowaddr
  mov r14,rax
  mov r12d,[cursor_x]
  mov eax,[cursor_y]
  imul eax,[cell_h]
  add eax,PAD
  mov [paint_y],eax
  mov edi,15                    ; white
  call ensure_color
  mov r15,rax
  mov edx,r12d
  call cell_width
  mov r8d,eax
  mov rsi,r15
  mov rdi,[draw]
  mov edx,r12d
  imul edx,[cell_w]
  add edx,PAD
  mov ecx,[paint_y]
  mov r9d,[cell_h]
  cmp byte [cursor_style],1
  jb .cursor_fill
  ja .cursor_bar
  add ecx,r9d
  sub ecx,2
  mov r9d,2
  jmp .cursor_fill
.cursor_bar:
  mov r8d,2
.cursor_fill:
  ccall XftDrawRect
  cmp byte [cursor_style],0
  jne .flush                    ; the text stays visible around these
  mov eax,[r14+r12*CELL_BYTES+Cell.codepoint]
  test eax,eax
  jz .flush
  cmp dword [r14+r12*CELL_BYTES+Cell.style],0
  jl .flush                     ; concealed
  xor ebx,ebx
  cmp eax,128
  jb .cursor_ascii
  call draw_unicode_cell
  jmp .flush
.cursor_ascii:
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  call select_font
  mov [unicode_font_tmp],rax
  lea rdi,[r14+r12*CELL_BYTES+Cell.codepoint]
  mov esi,r12d
  imul esi,[cell_w]
  add esi,PAD
  call draw_rune_glyph
.flush:
  ; Clip Unicode glyph overspill along window margins with one batched
  ; XRender fill instead of up to four separate XftDrawRect requests.
  mov dword [border_rect_count],0
  lea rbx,[border_rects]
  mov word [rbx+XRectangle.x],0
  mov word [rbx+XRectangle.y],0
  mov eax,[width]
  mov [rbx+XRectangle.width],ax
  mov word [rbx+XRectangle.height],PAD
  mov dword [border_rect_count],1
  ; left edge below the top strip
  mov eax,[height]
  sub eax,PAD
  jle .border_right
  mov word [rbx+8+XRectangle.x],0
  mov word [rbx+8+XRectangle.y],PAD
  mov word [rbx+8+XRectangle.width],PAD
  mov [rbx+8+XRectangle.height],ax
  inc dword [border_rect_count]
.border_right:
  mov eax,[cols]
  imul eax,[cell_w]
  add eax,PAD
  mov edx,[width]
  sub edx,eax
  jle .border_bottom
  mov ecx,[height]
  sub ecx,PAD
  jle .border_bottom
  mov r8d,[border_rect_count]
  lea r9,[rbx+r8*8]
  mov [r9+XRectangle.x],ax
  mov word [r9+XRectangle.y],PAD
  mov [r9+XRectangle.width],dx
  mov [r9+XRectangle.height],cx
  inc dword [border_rect_count]
.border_bottom:
  mov eax,[rows]
  imul eax,[cell_h]
  add eax,PAD
  mov edx,[height]
  sub edx,eax
  jle .border_done
  mov r8d,[border_rect_count]
  lea r9,[rbx+r8*8]
  mov word [r9+XRectangle.x],0
  mov [r9+XRectangle.y],ax
  mov ecx,[width]
  mov [r9+XRectangle.width],cx
  mov [r9+XRectangle.height],dx
  inc dword [border_rect_count]
.border_done:
  xor edi,edi
  call ensure_color
  mov rdi,rax
  lea rsi,[border_rects]
  mov edx,[border_rect_count]
  call fill_rectangles
  ; Present can copy just the spans repainted in this retained pixmap.
  ; XFixesSetRegion is optional; without it the old full-size vblank-safe
  ; Present request remains unchanged.
  cmp byte [present_active],0
  je .flush_direct
  cmp qword [back_pixmap],0
  je .flush_direct
  cmp qword [present_update_region],0
  je .present_now
  cmp byte [paint_full_frame],0
  je .present_partial
  mov word [present_update_rects+XRectangle.x],0
  mov word [present_update_rects+XRectangle.y],0
  mov eax,[width]
  mov word [present_update_rects+XRectangle.width],ax
  mov eax,[height]
  mov word [present_update_rects+XRectangle.height],ax
  mov ecx,1
  jmp .update_region
.present_partial:
  lea rsi,[bg_rects]
  lea rdi,[present_update_rects]
  mov ecx,[bg_rect_count]
  push rcx
  rep movsq                          ; XRectangle is 8 bytes
  lea rsi,[border_rects]
  mov ecx,[border_rect_count]
  push rcx
  rep movsq                          ; include clipped Unicode margins
  pop rax
  pop rcx
  add ecx,eax
.update_region:
  mov rdi,[dpy]
  mov rsi,[present_update_region]
  lea rdx,[present_update_rects]
  ; ECX is the number of rectangles, all written before this request.
  ccall qword [fixes_set_fn]
.present_now:
  call present_submit
.flush_direct:
  mov byte [paint_full_frame],0
  mov rdi,[dpy]
  ccall XFlush
.return:
  pop r15
  pop r14
  pop r13
  pop r12
  pop rbx
  ret

; rdi = XftFont*; eax = 1 if it has every character of the current rune.
font_has_rune:
  push rbx
  push r13
  mov r13,rdi
  xor ebx,ebx
.loop:
  mov rdi,[dpy]
  mov rsi,r13
  mov rax,[rune_ptr]
  mov edx,[rax+rbx*4]
  ccall XftCharExists
  test eax,eax
  jz .done
  inc ebx
  cmp ebx,[rune_len]
  jb .loop
  mov eax,1
.done:
  pop r13
  pop rbx
  ret

; rdi=text, esi=x: draw one glyph of the current rune in color ebx.
draw_rune_glyph:
  mov r9,rdi
  push rsi
  push r9
  mov edi,ebx
  call ensure_color
  pop r9
  pop rcx
  mov rdi,[draw]
  mov rsi,rax
  mov rdx,[unicode_font_tmp]
  mov r8d,[paint_y]
  add r8d,[ascent]
  mov [stack_save],rsp
  and rsp,-16
  sub rsp,16
  mov qword [rsp],1
  call XftDrawString32
  mov rsp,[stack_save]
  ret

; Draw the non-ASCII rune in cell r14[r12] on row paint_y, color index ebx.
draw_unicode_cell:
  lea rax,[r14+r12*CELL_BYTES+Cell.codepoint]
  mov ecx,1
  mov edi,[rax]
  test edi,edi
  jns .located
  and edi,7fffffffh
  shl rdi,5
  lea rax,[clusters+rdi]
  mov ecx,[rax]
  add rax,4
  mov edi,[rax]
.located:
  mov [rune_ptr],rax
  mov [rune_len],ecx
  call draw_graphics
  test eax,eax
  jnz .return
  mov edi,[r14+r12*CELL_BYTES+Cell.style]
  call select_font
  mov [unicode_font_tmp],rax
  mov rdi,rax
  call font_has_rune
  ; Search our small fallback-font cache before asking Fontconfig to resolve
  ; this rune. Monospace fonts often omit U+2800 braille, for example, even
  ; though another installed font contains it.
  test eax,eax
  jnz .font_ready
  xor r15d,r15d
.cached:
  cmp r15d,16
  jge .open
  mov rdi,[fallback_fonts+r15*8]
  test rdi,rdi
  jz .open
  call font_has_rune
  test eax,eax
  jnz .cache_hit
  inc r15d
  jmp .cached
.cache_hit:
  mov rax,[fallback_fonts+r15*8]
  mov [unicode_font_tmp],rax
  jmp .font_ready
.open:
  ; A charset-constrained font pattern asks Fontconfig for a real glyph,
  ; rather than picking an unrelated language-specific fallback font.
  mov rax,[rune_ptr]
  mov ecx,[rax]
  mov r8d,ecx
  cmp dword [rune_len],1
  je .pattern
  mov r8d,[rax+4]
.pattern:
  lea rdi,[fallback_pattern]
  mov esi,96
  lea rdx,[fallback_format]
  xor eax,eax
  ccall snprintf
  mov rdi,[dpy]
  mov esi,[screen]
  lea rdx,[fallback_pattern]
  ccall XftFontOpenName
  test rax,rax
  jz .font_ready
  mov [unicode_font_tmp],rax
  ; Round-robin bounded cache. Dropped fonts can no longer be referenced by
  ; any queued Xft drawing operation (XftDrawString32 is synchronous).
  mov r15d,[fallback_next]
  mov rdx,[fallback_fonts+r15*8]
  test rdx,rdx
  jz .keep
  mov rdi,[dpy]
  mov rsi,rdx
  ccall XftFontClose
.keep:
  mov rax,[unicode_font_tmp]
  mov [fallback_fonts+r15*8],rax
  inc r15d
  and r15d,15
  mov [fallback_next],r15d
.font_ready:
  ; Restrict ink to the rune's allotted one or two terminal cells.
  ; Fallback fonts have different advances, especially for symbol glyphs.
  mov eax,r12d
  imul eax,[cell_w]
  add eax,PAD
  mov [rune_x],eax
  mov word [glyph_clip+XRectangle.x],ax
  mov eax,[paint_y]
  mov word [glyph_clip+XRectangle.y],ax
  mov edx,r12d
  call cell_width
  mov word [glyph_clip+XRectangle.width],ax
  mov eax,[cell_h]
  mov word [glyph_clip+XRectangle.height],ax
  mov rdi,[draw]
  xor esi,esi
  xor edx,edx
  lea rcx,[glyph_clip]
  mov r8d,1
  ccall XftDrawSetClipRectangles
  mov rdi,[rune_ptr]
  mov esi,[rune_x]
  call draw_rune_glyph
  mov r15d,1
.marks:
  cmp r15d,[rune_len]
  jae .drawn
  mov rdi,[dpy]
  mov rsi,[unicode_font_tmp]
  mov rax,[rune_ptr]
  mov edx,[rax+r15*4]
  ccall XftCharExists
  test eax,eax
  jz .next_mark               ; no tofu box over a readable base character
  mov rdi,[dpy]
  mov rsi,[unicode_font_tmp]
  mov rax,[rune_ptr]
  lea rdx,[rax+r15*4]
  mov ecx,1
  lea r8,[mark_metrics]
  ccall XftTextExtents32
  mov rax,[rune_ptr]
  lea rdi,[rax+r15*4]
  mov esi,[rune_x]
  ; Zero-advance marks are designed to be drawn after their base.
  cmp word [mark_metrics+XGlyphInfo.xOff],0
  jne .place_mark
  movzx eax,word [glyph_clip+XRectangle.width]
  add esi,eax
.place_mark:
  call draw_rune_glyph
.next_mark:
  inc r15d
  jmp .marks
.drawn:
  mov rdi,[draw]
  xor esi,esi
  ccall XftDrawSetClip
.return:
  ret

; edx=column in row r14; eax = pixel width of the character there.
cell_width:
  mov eax,[cell_w]
  inc edx
  cmp edx,[cols]
  jge .done
  test dword [r14+rdx*CELL_BYTES+Cell.style],STYLE_WIDE_TRAIL
  jz .done
  add eax,eax
.done:
  ret

; A moved cursor changes the overlay without changing cell bytes.
force_row:
  push rax
  call mark_row
  pop rax
  cmp eax,[rows]
  jae .done
  mov byte [dirty+rax],2
.done:
  ret

; Mark previous and current cursor rows when position changes.
check_cursor:
  mov eax,[cursor_x]
  cmp eax,[old_cx]
  jne .moved
  mov eax,[cursor_y]
  cmp eax,[old_cy]
  jne .moved
  ret
.moved:
  ; Applications such as cmatrix hide the cursor while flooding updates.
  ; Changing its logical position then requires no rendering at all.
  cmp dword [cursor_show],0
  je .save_position
  cmp dword [view],0
  jne .save_position
  mov eax,[old_cy]
  call force_row
  mov eax,[cursor_y]
  call force_row
.save_position:
  mov eax,[cursor_x]
  mov [old_cx],eax
  mov eax,[cursor_y]
  mov [old_cy],eax
  ret

; X11 event queue: process all pending before polling again.
drain_x_events:
  push rbx
.loop:
  mov rdi,[dpy]
  ccall XPending
  test eax,eax
  jle .done
  mov rdi,[dpy]
  lea rsi,[event]
  ccall XNextEvent
  mov eax,dword [event]
  cmp eax,KeyPress
  jne .input_method
  cmp byte [xim_tried],0
  jne .input_method
  call open_input_method
.input_method:
  cmp qword [xic],0
  je .unfiltered
  lea rdi,[event]
  xor esi,esi
  ccall XFilterEvent
  test eax,eax
  jnz .loop                    ; consumed by a dead key or input method
.unfiltered:
  mov eax,dword [event]
  cmp eax,GenericEvent
  jne .not_present_generic
  cmp byte [present_available],0
  je .loop
  mov edx,dword [event+XGenericCookie.extension]
  cmp edx,[present_opcode]
  jne .loop
  cmp dword [event+XGenericCookie.evtype],PresentIdleNotify
  jne .loop
  call present_receive_idle
  jmp .loop
.not_present_generic:
  mov edx,[randr_event_base]
  test edx,edx
  js .dispatch
  cmp eax,edx                  ; RRScreenChangeNotify
  je .randr_change
  inc edx
  cmp eax,edx                  ; RRNotify (CRTC/output changes)
  je .randr_change
.dispatch:
  cmp eax,KeyPress
  je .key
  cmp eax,Expose
  je .expose
  cmp eax,ConfigureNotify
  je .config
  cmp eax,ButtonPress
  je .press
  cmp eax,ButtonRelease
  je .release
  cmp eax,MotionNotify
  je .motion
  cmp eax,SelectionRequest
  je .selection_req
  cmp eax,SelectionNotify
  je .selection_notify
  cmp eax,PropertyNotify
  je .property_notify
  cmp eax,ClientMessage
  je .client
  cmp eax,MappingNotify
  je .mapping
  cmp eax,FocusIn
  je .focus
  cmp eax,FocusOut
  je .focus
  jmp .loop
.randr_change:
  or byte [refresh_pending],2
  jmp .loop
.key:
  call handle_key
  jmp .loop
.expose:
  ; A full repaint restores the entire frame after an expose.
  call invalidate_all
  jmp .loop
.config:
  call handle_resize
  jmp .loop
.press:
  call handle_button_press
  jmp .loop
.release:
  call handle_button_release
  jmp .loop
.motion:
  call handle_motion
  jmp .loop
.selection_req:
  call handle_selection_request
  jmp .loop
.property_notify:
  call handle_property_notify
  jmp .loop
.selection_notify:
  call handle_selection_notify
  jmp .loop
.focus:
  call handle_focus
  jmp .loop
.mapping:
  lea rdi,[event]
  ccall XRefreshKeyboardMapping
  jmp .loop
.client:
  mov rax,qword [event+XClientMessage.data_l0]
  cmp rax,[wm_delete]
  jne .loop
  mov edi,0
  ccall _exit
.done:
  call apply_pending_resize
  pop rbx
  ret

handle_resize:
  ; Synthetic WM notifications may carry only position, with zero/stale
  ; dimensions. Query the final server geometry once the queue is drained.
  mov byte [resize_pending],1
  ret

apply_pending_resize:
  cmp byte [resize_pending],0
  je .done
  ; Readline/editor output already queued on the PTY describes the old
  ; grid. Parsing it after changing cols interprets cursor moves and wraps
  ; against the wrong dimensions and can split an unfinished input line.
  push rbx
  mov ebx,4
.read_old_output:
  mov edi,[ptyfd]
  lea rsi,[iobuf]
  mov edx,PTY_READ_BYTES
  ccall read
  test rax,rax
  jle .apply
  mov rdi,rax
  lea rsi,[iobuf]
  call feed_bytes
  dec ebx
  jnz .read_old_output
  ; Bound this deferral so a continuously printing child cannot prevent
  ; its window/PTY from ever growing. Interactive redraws drain at once.
  inc byte [resize_drain_passes]
  cmp byte [resize_drain_passes],8
  jae .apply
  pop rbx
  ret
.apply:
  mov byte [resize_drain_passes],0
  mov byte [resize_pending],0
  mov rdi,[dpy]
  mov rsi,[win]
  lea rdx,[window_attributes]
  ccall XGetWindowAttributes
  test eax,eax
  jz .queried
  mov eax,dword [window_attributes+XWindowAttributes.width]
  test eax,eax
  jle .queried
  mov [resize_width],eax
  mov eax,dword [window_attributes+XWindowAttributes.height]
  test eax,eax
  jle .queried
  mov [resize_height],eax
  call apply_resize
.queried:
  pop rbx
.done:
  ret

apply_resize:
  ; A move to another monitor may change refresh without changing size.
  or byte [refresh_pending],1
  mov eax,[resize_width]
  cmp eax,[width]
  jne .different
  mov eax,[resize_height]
  cmp eax,[height]
  je .end
.different:
  mov eax,[resize_width]
  mov [width],eax
  mov eax,[resize_height]
  mov [height],eax
  ; The XPresent pixmap must match the window dimensions.
  call recreate_draw_target
  mov eax,[width]
  cmp eax,PAD*2
  jle .width_tiny
  sub eax,PAD*2
  xor edx,edx
  div dword [cell_w]
  jmp .width_divided
.width_tiny:
  mov eax,1
.width_divided:
  cmp eax,1
  jge .width_nonzero
  mov eax,1
.width_nonzero:
  cmp eax,MAXCOL
  jle .width_ok
  mov eax,MAXCOL
.width_ok:
  mov ebx,eax
  mov eax,[height]
  cmp eax,PAD*2
  jle .height_tiny
  sub eax,PAD*2
  xor edx,edx
  div dword [cell_h]
  jmp .height_divided
.height_tiny:
  mov eax,1
.height_divided:
  cmp eax,1
  jge .height_nonzero
  mov eax,1
.height_nonzero:
  cmp eax,MAXROW
  jle .height_ok
  mov eax,MAXROW
.height_ok:
  cmp eax,[rows]
  jne .changed
  cmp ebx,[cols]
  je .repaint
.changed:
  mov ecx,[rows]
  mov [resize_old_rows],ecx
  mov ecx,[cols]
  mov [resize_old_cols],ecx
  mov [rows],eax
  mov [cols],ebx
  call resize_main_buffer
  ; New rows are not necessarily blank: the ring may have wrapped many
  ; times and contain stale cells just beyond the previous screen bottom.
  cmp byte [altscreen],0
  je .resized
  call resize_clear_exposed
.resized:
  mov ecx,[rows]
  dec ecx
  mov [bottom],ecx
  mov dword [top],0
  mov al,[wrap_next]
  mov [resize_wrap],al
  call clamp_cursor
  cmp byte [altscreen],0
  jne .cursor_clamped
  mov al,[resize_wrap]
  mov [wrap_next],al
.cursor_clamped:
  mov eax,[rows]
  mov word [winsize+WinSize.rows],ax
  mov eax,[cols]
  mov word [winsize+WinSize.cols],ax
  call winsize_pixels
  mov edi,[ptyfd]
  mov esi,TIOCSWINSZ
  lea rdx,[winsize]
  ccall ioctl
  call invalidate_all
  ret
.repaint:
  ; Sub-cell pixel resizes still expose or invalidate border pixels.
  call invalidate_all
.end:
  ret

; Repack primary history by soft-wrapped logical lines. The scratch ring has
; the same bounded capacity as history; overflowing it drops only oldest rows.
; The alternate screen remains a fixed grid owned by the running application.
resize_main_buffer:
  push rbx
  push r12
  push r13
  push r14
  push r15
  mov al,[wrap_next]
  mov [resize_active_wrap],al
  mov eax,[cursor_x]
  mov [resize_active_x],eax
  mov eax,[cursor_y]
  mov [resize_active_y],eax
  cmp byte [altscreen],0
  je .primary
  mov eax,[main_x]
  mov [cursor_x],eax
  mov eax,[main_y]
  mov [cursor_y],eax
.primary:
  mov eax,[cursor_y]
  add eax,[histcount]
  mov [reflow_cursor_row],eax
  mov eax,[cursor_x]
  cmp byte [altscreen],0
  jne .main_wrap
  mov dl,[wrap_next]
  jmp .wrap_ready
.main_wrap:
  mov dl,[main_wrap_next]
.wrap_ready:
  test dl,dl
  jz .cursor_column
  inc eax
.cursor_column:
  mov [reflow_cursor_col],eax
  mov eax,[resize_old_rows]
  dec eax
  ; Ignore unused empty rows below the cursor, not historical blank lines.
.find_last:
  cmp eax,[cursor_y]
  jle .last_found
  mov edx,eax
  add edx,[head]
  and edx,RMASK
  shl edx,RBITS
  lea rsi,[history+rdx]
  mov ecx,[resize_old_cols]
.scan_last:
  cmp dword [rsi],32
  ja .last_found
  add rsi,CELL_BYTES
  loop .scan_last
  dec eax
  jmp .find_last
.last_found:
  add eax,[histcount]
  mov [reflow_last],eax
  lea rdi,[reflow_buffer]
  xor eax,eax
  mov ecx,RING*ROWB/8
  rep stosq
  lea rdi,[reflow_wrap]
  mov ecx,RING
  rep stosb
  xor r12d,r12d             ; source chronological row
  xor r13d,r13d             ; destination chronological row
  xor r14d,r14d             ; destination column
.source_row:
  cmp r12d,[histcount]
  jne .source_address
  mov [reflow_new_head],r13d
.source_address:
  mov eax,[head]
  sub eax,[histcount]
  add eax,r12d
  and eax,RMASK
  movzx ebx,byte [row_wrap+rax]
  shl eax,RBITS
  lea r15,[history+rax]
  mov r10d,[resize_old_cols]
  test ebx,ebx
  jnz .length_ready
.trim:
  test r10d,r10d
  jz .length_ready
  cmp dword [r15+r10*CELL_BYTES-CELL_BYTES],32
  ja .length_ready
  dec r10d
  jmp .trim
.length_ready:
  cmp r12d,[reflow_cursor_row]
  jne .copy_start
  mov eax,[reflow_cursor_col]
  cmp r10d,eax
  cmovl r10d,eax
.copy_start:
  xor r9d,r9d
.cell:
  ; Map the cursor before the next character, including delayed wrap.
  cmp r12d,[reflow_cursor_row]
  jne .not_cursor
  cmp r9d,[reflow_cursor_col]
  jne .not_cursor
  mov [reflow_new_y],r13d
  mov [reflow_new_x],r14d
  ; More text follows a full row: the cursor belongs to the next one.
  cmp r9d,r10d
  jae .not_cursor
  cmp r14d,[cols]
  jb .not_cursor
  inc dword [reflow_new_y]
  mov dword [reflow_new_x],0
.not_cursor:
  cmp r9d,r10d
  jae .row_end
  cmp r14d,[cols]
  jb .store
  mov eax,r13d
  and eax,RMASK
  mov byte [reflow_wrap+rax],1
  inc r13d
  xor r14d,r14d
  call .clear_destination
.store:
  mov eax,r13d
  and eax,RMASK
  shl eax,RBITS
  lea rdi,[reflow_buffer+rax]
  mov rax,[r15+r9*CELL_BYTES]
  mov [rdi+r14*CELL_BYTES],rax
  inc r14d
  inc r9d
  jmp .cell
.row_end:
  cmp r12d,[reflow_last]
  je .packed
  test ebx,ebx
  jnz .next_source
  inc r13d
  xor r14d,r14d
  call .clear_destination
.next_source:
  inc r12d
  jmp .source_row
.packed:
  ; Keep the existing screen origin when growing; shrinking scrolls only
  ; enough to keep the cursor visible. Do not pull history into blank rows.
  mov ebx,[reflow_new_head]
  mov eax,[reflow_new_y]
  sub eax,[rows]
  inc eax
  cmp ebx,eax
  cmovl ebx,eax
.cursor_visible:
  ; A wrapped scratch ring still contains older cells past the last output
  ; row. Blank the rest of the new viewport before committing the buffer.
  mov r8d,r13d
  lea r11d,[rbx+1]
  add r11d,[rows]
.blank_tail:
  inc r13d
  cmp r13d,r11d
  jge .tail_blank
  call .clear_destination
  jmp .blank_tail
.tail_blank:
  mov r13d,r8d
  mov eax,r13d
  sub eax,RING-MAXROW-1
  xor edx,edx
  test eax,eax
  cmovs eax,edx
  mov r12d,eax               ; oldest retained chronological row
  cmp ebx,r12d
  cmovl ebx,r12d             ; never make histcount negative on deep reflow
  mov eax,ebx
  sub eax,r12d
  mov [histcount],eax
  mov eax,ebx
  and eax,RMASK
  mov [head],eax
  lea rdi,[history]
  lea rsi,[reflow_buffer]
  mov ecx,RING*ROWB/8
  rep movsq
  lea rdi,[row_wrap]
  lea rsi,[reflow_wrap]
  mov ecx,RING
  rep movsb
  mov eax,[reflow_new_y]
  sub eax,ebx
  mov [cursor_y],eax
  mov eax,[reflow_new_x]
  mov byte [wrap_next],0
  cmp eax,[cols]
  jl .x_ready
  dec eax
  mov byte [wrap_next],1
.x_ready:
  mov [cursor_x],eax
  mov dword [view],0
  mov byte [selection_active],0
  mov byte [selecting],0
  cmp byte [altscreen],0
  je .done
  mov [main_x],eax
  mov eax,[cursor_y]
  mov [main_y],eax
  mov al,[wrap_next]
  mov [main_wrap_next],al
  mov eax,[resize_active_x]
  mov [cursor_x],eax
  mov eax,[resize_active_y]
  mov [cursor_y],eax
  mov al,[resize_active_wrap]
  mov [wrap_next],al
  mov dword [main_view],0
.done:
  pop r15
  pop r14
  pop r13
  pop r12
  pop rbx
  ret
.clear_destination:
  mov eax,r13d
  and eax,RMASK
  mov byte [reflow_wrap+rax],0
  shl eax,RBITS
  lea rdi,[reflow_buffer+rax]
  xor eax,eax
  mov ecx,MAXCOL
  rep stosq
  ret

; Clear only the newly exposed cells in the *active* buffer. Keep existing
; live cells and scrollback intact, including the ring's wrapped head.
resize_clear_exposed:
  mov dword [resize_row],0
.loop:
  mov eax,[resize_row]
  cmp eax,[rows]
  jge .done
  cmp eax,[resize_old_rows]
  jl .new_columns
  call clear_row
  jmp .next_row
.new_columns:
  mov ecx,[cols]
  sub ecx,[resize_old_cols]
  jle .next_row
  call rowaddr
  mov edx,[resize_old_cols]
  lea rdi,[rax+rdx*CELL_BYTES]
  call blank_cell
  rep stosq
.next_row:
  inc dword [resize_row]
  jmp .loop
.done:
  ret

; Scrollback wheel / keyboard; edi = signed delta in rows (positive up).
view_scroll:
  cmp byte [altscreen],0
  jne .done
  mov eax,[view]
  add eax,edi
  cmp eax,0
  jge .above_zero
  xor eax,eax
.above_zero:
  cmp eax,[histcount]
  jle .within
  mov eax,[histcount]
.within:
  cmp eax,[view]
  je .done
  mov [view],eax
  call invalidate_all
.done:
  ret

; Scroll to the live prompt for real keyboard input (but not for scroll
; navigation, copy, or mouse reporting), then write to the child PTY.
key_escape:
  cmp dword [view],0
  je .write
  mov dword [view],0
  call invalidate_all
.write:
  jmp pty_write

; Mouse wheel scrolling and basic X10/SGR mouse reporting.
handle_button_press:
  mov eax,dword [event+XButton.button]         ; XButtonEvent button number
  cmp byte [mouse_mode],0
  je .local
  test dword [event+XButton.state],ShiftMask
  jnz .local
  lea edi,[rax-1]               ; buttons 1-3 are 0-2
  cmp eax,3
  jbe .report
  lea edi,[rax+60]              ; wheel up, down, left, right are 64-67
  cmp eax,7
  ja .done
.report:
  mov esi,'M'
  jmp mouse_report
.local:
  mov edi,3
  cmp eax,4
  je .wheel
  neg edi
  cmp eax,5
  jne .normal_mouse
.wheel:
  cmp byte [altscreen],0
  je view_scroll
  cmp byte [alt_scroll_off],0
  jne .done
  ; Pagers and man have no scrollback here: the wheel acts as arrow keys.
  lea rsi,[wheel_up_keys]
  test edi,edi
  jns .wheel_keys
  lea rsi,[wheel_down_keys]
.wheel_keys:
  cmp byte [app_cursor],0
  je .wheel_send
  add rsi,9
.wheel_send:
  mov edx,9
  jmp pty_write
.normal_mouse:
  cmp eax,1
  jne .middle
  call mouse_cell
  mov [sel_anchor_x],edx
  sub ecx,[view]          ; store buffer-relative Y, not viewport Y
  mov [sel_anchor_y],ecx
  mov [sel_end_x],edx
  mov [sel_end_y],ecx
  mov byte [selecting],1
  mov byte [selection_active],0
  call invalidate_all
  ret
.middle:
  ; Local mouse clicks never read or write either X11 selection.
.done:
  ret

handle_button_release:
  cmp byte [selecting],0
  jne .normal_release
  cmp byte [mouse_mode],0
  je .normal_release
  test dword [event+XButton.state],ShiftMask
  jnz .normal_release
  mov edi,dword [event+XButton.button]
  dec edi
  cmp edi,2
  ja .done
  cmp byte [mouse_sgr],0
  jne .report
  mov edi,3                   ; X10 cannot say which button was released
.report:
  mov esi,'m'
  jmp mouse_report
.normal_release:
  cmp dword [event+XButton.button],1
  jne .done
  cmp byte [selecting],0
  je .done
  mov byte [selecting],0
  call mouse_cell
  mov [sel_end_x],edx
  sub ecx,[view]
  mov [sel_end_y],ecx
  call update_selection_active
  call invalidate_all
.done:
  ret

handle_motion:
  cmp byte [selecting],0
  jne .normal_motion
  cmp byte [mouse_mode],2
  jb .done
  mov eax,dword [event+XMotion.state]
  test eax,ShiftMask
  jnz .done
  mov edi,32
  test eax,Button1Mask
  jnz .moved
  inc edi
  test eax,Button2Mask
  jnz .moved
  inc edi
  test eax,Button3Mask
  jnz .moved
  inc edi                     ; no button: only mode 1003 wants it
  cmp byte [mouse_mode],3
  jne .done
.moved:
  push rdi
  call mouse_cell             ; report cell changes, not every pixel
  pop rdi
  cmp edx,[mouse_col_tmp]
  jne .drag
  cmp ecx,[mouse_row_tmp]
  je .done
.drag:
  mov esi,'M'
  jmp mouse_report
.normal_motion:
  cmp byte [selecting],0
  je .done
  call mouse_cell
  sub ecx,[view]
  cmp [sel_end_x],edx
  jne .changed
  cmp [sel_end_y],ecx
  je .done
.changed:
  mov [sel_end_x],edx
  mov [sel_end_y],ecx
  call update_selection_active
  call invalidate_all
.done:
  ret

; A click or motion inside the anchor cell is not a text selection.
; Only crossing a cell boundary activates the highlight. No X11 ownership
; or PTY input changes here: Ctrl+Shift+C is the sole copy action.
update_selection_active:
  mov byte [selection_active],0
  mov eax,[sel_end_x]
  cmp eax,[sel_anchor_x]
  jne .multiple_cells
  mov eax,[sel_end_y]
  cmp eax,[sel_anchor_y]
  je .done
.multiple_cells:
  mov byte [selection_active],1
.done:
  ret

; Mouse reports: X10 (ESC[M + 3 bytes) or SGR 1006 (ESC[<b;x;yM).
; edi=button code, esi='M' pressed or 'm' released.
mouse_report:
  push rbx
  push r15
  mov eax,dword [event+XButton.state]
  test eax,Mod1Mask
  jz .no_alt
  or edi,8
.no_alt:
  test eax,ControlMask
  jz .no_ctrl
  or edi,16
.no_ctrl:
  mov [mouse_button_tmp],edi
  mov [mouse_suffix_tmp],sil
  call mouse_cell
  mov [mouse_col_tmp],edx
  mov [mouse_row_tmp],ecx
  lea r15,[mouse_buffer]
  mov byte [r15],27
  mov byte [r15+1],'['
  cmp byte [mouse_sgr],0
  jne .sgr
  mov byte [r15+2],'M'
  mov eax,[mouse_button_tmp]
  add eax,32
  mov [r15+3],al
  mov eax,[mouse_col_tmp]
  add eax,33
  mov ecx,255                 ; largest coordinate X10 can encode
  cmp eax,ecx
  cmova eax,ecx
  mov [r15+4],al
  mov eax,[mouse_row_tmp]
  add eax,33
  cmp eax,ecx
  cmova eax,ecx
  mov [r15+5],al
  mov edx,6
  jmp .send
.sgr:
  add r15,2
  mov byte [r15],'<'
  inc r15
  mov eax,[mouse_button_tmp]
  call append_dec
  mov byte [r15],';'
  inc r15
  mov eax,[mouse_col_tmp]
  inc eax
  call append_dec
  mov byte [r15],';'
  inc r15
  mov eax,[mouse_row_tmp]
  inc eax
  call append_dec
  mov al,[mouse_suffix_tmp]
  mov [r15],al
  inc r15
  lea rax,[mouse_buffer]
  sub r15,rax
  mov rdx,r15
.send:
  lea rsi,[mouse_buffer]
  call pty_write
  pop r15
  pop rbx
  ret

 ; Append decimal unsigned eax (0..9999) at r15, update r15.
append_dec:
  push rbx
  push r12
  mov ebx,10
  xor r12d,r12d
.extract:
  xor edx,edx
  div ebx
  push rdx
  inc r12d
  test eax,eax
  jnz .extract
.emit:
  pop rax
  add al,'0'
  mov [r15],al
  inc r15
  dec r12d
  jnz .emit
  pop r12
  pop rbx
  ret

; coordinates from XButtonEvent / XMotionEvent -> edx=col,ecx=row
; Both union members share the x/y offsets used below.
mouse_cell:
  mov eax,dword [event+XButton.x]
  sub eax,PAD
  jns .nonnegative_x
  xor eax,eax
.nonnegative_x:
  xor edx,edx
  div dword [cell_w]
  cmp eax,[cols]
  jb .save_x
  mov eax,[cols]
  dec eax
.save_x:
  mov r8d,eax
  mov eax,dword [event+XButton.y]
  sub eax,PAD
  jns .nonnegative_y
  xor eax,eax
.nonnegative_y:
  xor edx,edx
  div dword [cell_h]
  cmp eax,[rows]
  jb .save_y
  mov eax,[rows]
  dec eax
.save_y:
  mov ecx,eax
  mov edx,r8d
  ret

; Convert the highlighted text to UTF-8 only for an explicit copy action.
; Selected endpoints are signed offsets from the live ring head.
; Read the selected content even when the viewport has moved since dragging.
copy_selection:
  cmp byte [selection_active],0
  je .nothing
  push rbx
  mov eax,[sel_anchor_y]
  mov edx,[sel_end_y]
  mov ecx,[sel_anchor_x]
  mov ebx,[sel_end_x]
  cmp eax,edx
  jl .ordered
  jg .swap
  cmp ecx,ebx
  jle .ordered
.swap:
  xchg eax,edx
  xchg ecx,ebx
.ordered:
  mov [select_y0],eax
  mov [select_y1],edx
  mov [select_x0],ecx
  mov [select_x1],ebx
  lea r15,[clip_buffer]
  mov r13d,eax
.row:
  cmp r13d,[select_y1]
  jg .finish
  mov eax,r13d
  call rowaddr
  mov r14,rax
  xor r12d,r12d
  cmp r13d,[select_y0]
  jne .colstart
  mov r12d,[select_x0]
.colstart:
  mov ebx,[cols]
  dec ebx
  cmp r13d,[select_y1]
  jne .colend
  mov ebx,[select_x1]
.colend:
  ; Trim trailing blanks using the cell codepoint, not pasted padding.
  ; On a soft-wrapped row, trailing spaces are part of the text.
  mov ecx,' '
  cmp byte [altscreen],0
  jne .trim
  cmp r13d,[select_y1]
  je .trim
  mov eax,r13d
  add eax,[head]
  and eax,RMASK
  cmp byte [row_wrap+rax],0
  je .trim
  xor ecx,ecx
.trim:
  cmp ebx,r12d
  jl .nextline
  mov eax,[r14+rbx*CELL_BYTES+Cell.codepoint]
  cmp eax,ecx
  ja .characters
  dec ebx
  jmp .trim
.characters:
  cmp r12d,ebx
  jg .nextline
  ; Reserve 28 bytes for a full cluster, plus 1 for a row separator.
  ; Selections spanning thousands of scrollback lines used to overwrite
  ; clip_buffer, adjacent state, and the alternate-screen buffer.
  lea rax,[clip_buffer+CLIPCAP-29]
  cmp r15,rax
  jae .finish
  mov edi,[r14+r12*CELL_BYTES+Cell.codepoint]
  test edi,edi
  jnz .append
  test dword [r14+r12*CELL_BYTES+Cell.style],STYLE_WIDE_TRAIL
  jnz .skip_codepoint
  mov edi,' '                 ; a gap left by a tab or cursor movement
.append:
  test edi,edi
  js .cluster
  call utf8_append
  jmp .skip_codepoint
.cluster:
  and edi,7fffffffh
  shl rdi,5
  lea rsi,[clusters+rdi]
  mov ecx,[rsi]
.cluster_loop:
  add rsi,4
  mov edi,[rsi]
  call utf8_append
  dec ecx
  jnz .cluster_loop
.skip_codepoint:
  inc r12d
  jmp .characters
.nextline:
  cmp r13d,[select_y1]
  je .finish
  cmp byte [altscreen],0
  jne .separator
  mov eax,r13d
  add eax,[head]
  and eax,RMASK
  cmp byte [row_wrap+rax],0
  jne .next_selected_row
.separator:
  lea rax,[clip_buffer+CLIPCAP-29]
  cmp r15,rax
  jae .finish
  mov byte [r15],10
  inc r15
.next_selected_row:
  inc r13d
  jmp .row
.finish:
  lea rax,[clip_buffer]
  sub r15,rax
  mov [clip_len],r15d
  pop rbx
.nothing:
  ret

copy_clipboard:
  cmp byte [selection_active],0
  je .done
  call copy_selection
  mov rcx,qword [event+XKey.time]
  call publish_clipboard
.done:
  ret

; Own CLIPBOARD with the text in clip_buffer; rcx = X11 timestamp.
publish_clipboard:
  push rcx
  lea rdi,[clipboard_buffer]
  lea rsi,[clip_buffer]
  mov edx,[clip_len]
  mov [clipboard_len],edx
  ccall memcpy
  mov rdi,[dpy]
  mov rsi,[clipboard]
  mov rdx,[win]
  pop rcx
  ccall XSetSelectionOwner
  ret

; edi = Unicode codepoint; append to clip_buffer through r15.
utf8_append:
  cmp edi,7fh
  ja .two
  mov [r15],dil
  inc r15
  ret
.two:
  cmp edi,7ffh
  ja .three
  mov eax,edi
  shr eax,6
  or eax,0c0h
  mov [r15],al
  mov eax,edi
  and eax,63
  or eax,80h
  mov [r15+1],al
  add r15,2
  ret
.three:
  cmp edi,0ffffh
  ja .four
  mov eax,edi
  shr eax,12
  or eax,0e0h
  mov [r15],al
  mov eax,edi
  shr eax,6
  and eax,63
  or eax,80h
  mov [r15+1],al
  mov eax,edi
  and eax,63
  or eax,80h
  mov [r15+2],al
  add r15,3
  ret
.four:
  mov eax,edi
  shr eax,18
  or eax,0f0h
  mov [r15],al
  mov eax,edi
  shr eax,12
  and eax,63
  or eax,80h
  mov [r15+1],al
  mov eax,edi
  shr eax,6
  and eax,63
  or eax,80h
  mov [r15+2],al
  mov eax,edi
  and eax,63
  or eax,80h
  mov [r15+3],al
  add r15,4
  ret

request_paste:
  cmp byte [paste_pending],0
  jne .done
  ; The paste is asynchronous; return to the live prompt on request.
  cmp dword [view],0
  je .live
  mov dword [view],0
  call invalidate_all
.live:
  mov byte [paste_pending],1
  mov rax,[utf8_atom]
  mov [paste_target],rax
  jmp convert_paste
.done:
  ret

convert_paste:
  mov rdi,[dpy]
  mov rsi,[win]
  mov rdx,[paste_atom]
  ccall XDeleteProperty
  mov rdi,[dpy]
  mov rsi,[clipboard]
  mov rdx,[paste_target]
  mov rcx,[paste_atom]
  mov r8,[win]
  xor r9d,r9d
  ccall XConvertSelection
  ret

handle_selection_request:
  ; Copy fields before overwriting XEvent with SelectionNotify.
  mov rax,qword [event+XSelectionRequest.requestor]
  mov [req_window],rax
  mov rax,qword [event+XSelectionRequest.selection]
  mov [req_selection],rax
  mov rax,qword [event+XSelectionRequest.target]
  mov [req_target],rax
  mov rax,qword [event+XSelectionRequest.property]
  mov [req_property],rax
  mov rax,qword [event+XSelectionRequest.time]
  mov [req_time],rax
  test qword [req_property],-1
  jnz .has_property
  mov rax,[req_target]
  mov [req_property],rax
.has_property:
  mov rax,[req_target]
  cmp rax,[utf8_atom]
  je .text
  cmp rax,31                   ; XA_STRING
  je .text
  cmp rax,[targets_atom]
  je .targets
  mov qword [req_property],0
  jmp .notify
.text:
  mov rdi,[dpy]
  mov rsi,[req_window]
  mov rdx,[req_property]
  mov rcx,[req_target]
  mov r8d,8
  xor r9d,r9d
  lea rax,[clip_buffer]
  mov edx,[clip_len]
  mov [transfer_len],edx
  mov rdx,[req_selection]
  cmp rdx,[clipboard]
  jne .source_ready
  lea rax,[clipboard_buffer]
  mov edx,[clipboard_len]
  mov [transfer_len],edx
.source_ready:
  mov rdx,[req_property]
  mov [stack_save],rsp
  and rsp,-16
  sub rsp,32
  mov [rsp],rax               ; data
  mov eax,[transfer_len]
  mov [rsp+8],rax             ; elements
  call XChangeProperty
  mov rsp,[stack_save]
  jmp .notify
.targets:
  mov rax,[utf8_atom]
  mov [atom_pair],rax
  mov rax,[targets_atom]
  mov [atom_pair+8],rax
  mov rdi,[dpy]
  mov rsi,[req_window]
  mov rdx,[req_property]
  mov ecx,4                   ; XA_ATOM
  mov r8d,32
  xor r9d,r9d
  lea rax,[atom_pair]
  mov [stack_save],rsp
  and rsp,-16
  sub rsp,32
  mov [rsp],rax
  mov qword [rsp+8],2
  call XChangeProperty
  mov rsp,[stack_save]
.notify:
  lea rdi,[event]
  xor eax,eax
  mov ecx,XEVENT_BYTES/8
  rep stosq
  mov dword [event],SelectionNotify
  mov rax,[dpy]
  mov qword [event+XSelectionNotify.display],rax
  mov rax,[req_window]
  mov qword [event+XSelectionNotify.requestor],rax
  mov rax,[req_selection]
  mov qword [event+XSelectionNotify.selection],rax
  mov rax,[req_target]
  mov qword [event+XSelectionNotify.target],rax
  mov rax,[req_property]
  mov qword [event+XSelectionNotify.property],rax
  mov rax,[req_time]
  mov qword [event+XSelectionNotify.time],rax
  mov rdi,[dpy]
  mov rsi,[req_window]
  xor edx,edx
  xor ecx,ecx
  lea r8,[event]
  ccall XSendEvent
  ret

handle_selection_notify:
  cmp byte [paste_pending],0
  je .done
  mov rax,qword [event+XSelectionNotify.requestor]
  cmp rax,[win]
  jne .done
  mov rax,qword [event+XSelectionNotify.selection]
  cmp rax,[clipboard]
  jne .done
  mov rax,qword [event+XSelectionNotify.target]
  cmp rax,[paste_target]
  jne .done
  cmp qword [event+XSelectionNotify.property],0
  jne .received
  cmp qword [paste_target],31
  je paste_finish
  mov qword [paste_target],31 ; Older owners may only offer STRING.
  jmp convert_paste
.received:
  mov rax,qword [event+XSelectionNotify.property]
  cmp rax,[paste_atom]
  jne .done
  jmp paste_fetch_start
.done:
  ret

handle_property_notify:
  cmp byte [paste_incr],0
  je .done
  mov rax,qword [event+32]     ; XPropertyEvent.window
  cmp rax,[win]
  jne .done
  mov rax,qword [event+40]     ; atom
  cmp rax,[paste_atom]
  jne .done
  cmp dword [event+56],0      ; PropertyNewValue
  je paste_fetch_start
.done:
  ret

paste_fetch_start:
  mov dword [paste_offset],0
paste_fetch:
  mov rdi,[dpy]
  mov rsi,[win]
  mov rdx,[paste_atom]
  mov ecx,[paste_offset]
  mov r8d,16384               ; 64 KiB, offsets are in 32-bit units
  mov r9d,1                   ; delete after reading the entire property
  mov [stack_save],rsp
  and rsp,-16
  sub rsp,64
  mov qword [rsp],0
  lea rax,[prop_type]
  mov [rsp+8],rax
  lea rax,[prop_format]
  mov [rsp+16],rax
  lea rax,[prop_count]
  mov [rsp+24],rax
  lea rax,[prop_after]
  mov [rsp+32],rax
  lea rax,[prop_data]
  mov [rsp+40],rax
  call XGetWindowProperty
  mov rsp,[stack_save]
  test eax,eax
  jne paste_finish
  mov rax,[prop_type]
  cmp rax,[incr_atom]
  jne .text
  cmp byte [paste_incr],0
  jne .invalid
  mov byte [paste_incr],1
  mov rdi,[prop_data]
  ccall XFree
  mov qword [prop_data],0
  ; XGetWindowProperty already deleted the INCR header, which tells the
  ; owner to send. A second delete could discard its first chunk.
  ret
.text:
  cmp dword [prop_format],8
  jne .invalid
  cmp rax,[utf8_atom]
  je .valid
  cmp rax,31
  jne .invalid
.valid:
  cmp qword [prop_count],0
  je .free
  cmp byte [paste_open],0
  jne .write
  mov byte [paste_open],1
  mov al,[bracketed]
  mov [paste_bracketed],al
  test al,al
  jz .write
  lea rsi,[bracket_start]
  mov edx,bracket_start_len
  call pty_write
.write:
  mov rsi,[prop_data]
  mov rdx,[prop_count]
  call pty_write
.free:
  mov rdi,[prop_data]
  ccall XFree
  mov qword [prop_data],0
  cmp qword [prop_after],0
  je .chunk_end
  mov rax,[prop_count]
  shr rax,2
  test eax,eax
  jz paste_finish
  add [paste_offset],eax
  jmp paste_fetch
.chunk_end:
  cmp byte [paste_incr],0
  je paste_finish
  cmp qword [prop_count],0
  je paste_finish
  ret                         ; wait for the next INCR chunk
.invalid:
  mov rdi,[prop_data]
  test rdi,rdi
  jz paste_finish
  ccall XFree
  mov qword [prop_data],0
paste_finish:
  cmp byte [paste_bracketed],0
  je .reset
  lea rsi,[bracket_end]
  mov edx,bracket_end_len
  call pty_write
.reset:
  mov byte [paste_pending],0
  mov byte [paste_open],0
  mov byte [paste_incr],0
  mov byte [paste_bracketed],0
  ret

section '.data' writeable
  title db 'fasterm',0
  font_spec db 'monospace:pixelsize=15:antialias=true',0
  font_bold_spec db 'monospace:pixelsize=15:antialias=true:weight=bold',0
  font_italic_spec db 'monospace:pixelsize=15:antialias=true:slant=italic',0
  font_bolditalic_spec db 'monospace:pixelsize=15:antialias=true:weight=bold:slant=italic',0
  fallback_format db 'monospace:charset=%x %x:pixelsize=15:antialias=true',0
  empty db 0
  locale_utf8 db 'C.UTF-8',0
  error_x db 'fasterm: cannot connect to X server (DISPLAY)',10,0
  error_font db 'fasterm: unable to load Xft font',10,0
  wm_del_name db 'WM_DELETE_WINDOW',0
  incr_name db 'INCR',0
  clipboard_name db 'CLIPBOARD',0
  utf8_name db 'UTF8_STRING',0
  paste_name db 'FASTERM_PASTE',0
  targets_name db 'TARGETS',0
  present_library db 'libXpresent.so.1',0
  present_query_symbol db 'XPresentQueryExtension',0
  present_select_symbol db 'XPresentSelectInput',0
  present_pixmap_symbol db 'XPresentPixmap',0
  fixes_library db 'libXfixes.so.3',0
  fixes_query_symbol db 'XFixesQueryExtension',0
  fixes_create_symbol db 'XFixesCreateRegion',0
  fixes_set_symbol db 'XFixesSetRegion',0
  term_name db 'TERM',0
  term_value db 'xterm-256color',0
  color_name db 'COLORTERM',0
  color_value db 'truecolor',0
  shell_name db 'SHELL',0
  override_shell_name db 'FASTERM_SHELL',0
  fallback_shell db '/bin/sh',0
  opt_e db '-e',0
  opt_stop_server db '--stop-server',0
  opt_server db '--server',0
  opt_client db '--client',0
  display_env db 'DISPLAY',0
  sock_pattern db 'fasterm-v3:%u:%s',0
  server_executable db 'fasterm',0
  error_server db 'fasterm: no preconnected server; run fasterm --server first',10,0
  error_bind db 'fasterm: could not start preconnected server (already running?)',10,0
  server_handoff db 65
  align 8
  server_dummy_argv dq server_executable,0
  cube db 0,95,135,175,215,255
  align 4
  rgb_next dd PALETTE_RGB_FIRST
  ansi16 dd 0x101216,0xcd3131,0x29a753,0xd8ad3a
         dd 0x3c75cc,0xac62c0,0x32a3a3,0xc4c6ca
         dd 0x595b64,0xff6b6b,0x63d88e,0xffd766
         dd 0x7ea8ff,0xe89aee,0x73d5e6,0xffffff
  seq_backtab db 27,'[Z'
  seq_backtab_len = $ - seq_backtab
  seq_focus_in db 27,'[I'
  seq_focus_out db 27,'[O'
  wheel_up_keys db 27,'[A',27,'[A',27,'[A',27,'OA',27,'OA',27,'OA'
  wheel_down_keys db 27,'[B',27,'[B',27,'[B',27,'OB',27,'OB',27,'OB'
  im_none db '@im=none',0
  im_destroy_name db 'destroyCallback',0
  ic_style_name db 'inputStyle',0
  ic_client_name db 'clientWindow',0
  ic_focus_name db 'focusWindow',0
  align 8
  im_destroy_callback dq 0,input_method_destroyed
  ; mode number, value meaning "set", address of its state
  macro mode_entry number,value,state {
    dd number
    db value,0,0,0
    dq state
  }
  mode_table:
  mode_entry 1,1,app_cursor
  mode_entry 7,1,wrap_enable
  mode_entry 25,1,cursor_show
  mode_entry 47,1,altscreen
  mode_entry 1000,1,mouse_mode
  mode_entry 1002,2,mouse_mode
  mode_entry 1003,3,mouse_mode
  mode_entry 1004,1,focus_mode
  mode_entry 1006,1,mouse_sgr
  mode_entry 1007,0,alt_scroll_off
  mode_entry 1047,1,altscreen
  mode_entry 1049,1,altscreen
  mode_entry 2004,1,bracketed
  mode_entry 2026,1,sync_mode
  dd 0
  ; keysym, CSI parameter, final byte
  key_table:
  macro key_entry [keysym,number,final] {
    dw keysym
    db number,final
  }
  key_entry XK_Up,1,'A', XK_Down,1,'B', XK_Right,1,'C', XK_Left,1,'D',\
            XK_Home,1,'H', XK_End,1,'F', XK_Insert,2,'~', XK_Delete,3,'~',\
            XK_Page_Up,5,'~', XK_Page_Down,6,'~',\
            XK_KP_Up,1,'A', XK_KP_Down,1,'B', XK_KP_Right,1,'C', XK_KP_Left,1,'D',\
            XK_KP_Home,1,'H', XK_KP_End,1,'F', XK_KP_Insert,2,'~', XK_KP_Delete,3,'~',\
            XK_KP_Page_Up,5,'~', XK_KP_Page_Down,6,'~',\
            XK_F1,1,'P', XK_F1+1,1,'Q', XK_F1+2,1,'R', XK_F1+3,1,'S',\
            XK_F1+4,15,'~', XK_F1+5,17,'~', XK_F1+6,18,'~', XK_F1+7,19,'~',\
            XK_F1+8,20,'~', XK_F1+9,21,'~', XK_F1+10,23,'~', XK_F1+11,24,'~'
  dw 0
  bracket_start db 27,'[200~'
  bracket_start_len = $ - bracket_start
  bracket_end db 27,'[201~'
  bracket_end_len = $ - bracket_end
  width_probe dd 'M'
  error_pty_queue db 'fasterm: cannot queue PTY input',10,0
  status_ok db 27,'[0n'
  status_ok_len = $ - status_ok
  device_id db 27,'[?62;22;52c'            ; VT220 level, ANSI color, OSC 52
  device_id_len = $ - device_id
  device_id2 db 27,'[>1;400;0c'
  device_id2_len = $ - device_id2
  version_reply db 27,'P>|fasterm',27,'\'
  version_reply_len = $ - version_reply
  gfx_box_segments db 3,3,12,12,0,0,0,0,0,0,0,0,10,10,10,10
  db 9,9,9,9,6,6,6,6,5,5,5,5,14,14,14,14
  db 14,14,14,14,13,13,13,13,13,13,13,13,11,11,11,11
  db 11,11,11,11,7,7,7,7,7,7,7,7,15,15,15,15
  db 15,15,15,15,15,15,15,15,15,15,15,15,0,0,0,0
  db 3,12,10,10,10,9,9,9,6,6,6,5,5,5,14,14
  db 14,13,13,13,11,11,11,7,7,7,15,15,15,0,0,0
  db 0,0,0,0,1,4,2,8,1,4,2,8,3,12,3,12
  gfx_quadrants db 1,2,4,7,6,13,14,8,9,11

; The ring buffers below use `align 4096`. For ELF64 objects, FASM
; requires the section alignment to be at least the largest in-section align.
section '.bss' writeable align 4096
  align 16
  preload_worker rb 1
  align 8
  server_sock rd 1
  server_client_sock rd 1
  server_uid rd 1
  server_stop_status rd 1
  server_remaining rd 1
  server_cwd_len rd 1
  server_env_count rd 1
  server_credlen rd 1
  server_creds rb UCRED_BYTES
  server_pipe rd 2
  preload_ready_pipe rd 2
  server_pollfd rb POLLFD_BYTES
  server_events rb 64
  tmp_display rq 1
  server_argv rq PRELOAD_MAXARGS+2
  server_env_argv rq PRELOAD_MAXENVS+1
  server_addr rb SOCKET_ADDR_BYTES
  request_buffer rb PRELOAD_PACKET
  dpy rq 1
  win rq 1
  root rq 1
  visual rq 1
  cmap rq 1
  font rq 1
  font_bold rq 1
  font_italic rq 1
  font_bolditalic rq 1
  run_font rq 1
  run_style rd 1
  gfx_x rd 1
  gfx_color rq 1
  width_metrics rb XGLYPHINFO_BYTES             ; XGlyphInfo (ASCII advance)
  glyph_clip rb XRECTANGLE_BYTES                 ; XRectangle for Unicode ink
  border_color rq 1
  bg_rect_count rd 1
  bg_last_row rd 1
  border_rect_count rd 1
  paint_cursor rb 1
  align 8
  bg_rects rb MAXROW*XRECTANGLE_BYTES
  border_rects rb 4*XRECTANGLE_BYTES
  present_update_rects rb (MAXROW+4)*XRECTANGLE_BYTES
  fallback_fonts rq 16
  fallback_next rd 1
  fallback_pattern rb 96
  font_worker_tid rq 1
  font_worker_status rd 1
  unicode_font_tmp rq 1
  draw rq 1
  draw_picture rq 1
  back_pixmap rq 1
  present_handle rq 1
  present_query_fn rq 1
  present_select_fn rq 1
  present_pixmap_fn rq 1
  fixes_handle rq 1
  fixes_create_fn rq 1
  fixes_query_fn rq 1
  fixes_set_fn rq 1
  fixes_event_base rd 1
  fixes_error_base rd 1
  present_update_region rq 1
  present_eid rq 1
  present_started_ns rq 1
  present_opcode rd 1
  present_event_base rd 1
  present_error_base rd 1
  present_serial rd 1
  present_available rb 1
  present_active rb 1
  present_busy rb 1
  incr_atom rq 1
  paste_target rq 1
  paste_pending rb 1
  paste_incr rb 1
  paste_open rb 1
  paste_bracketed rb 1
  clipboard rq 1
  utf8_atom rq 1
  paste_atom rq 1
  targets_atom rq 1
  wm_delete rq 1
  atom_one rq 1
  atom_pair rq 2
  req_window rq 1
  req_selection rq 1
  req_target rq 1
  req_property rq 1
  req_time rq 1
  prop_type rq 1
  prop_format rd 1
  prop_count rq 1
  prop_after rq 1
  prop_data rq 1
  stack_save rq 1
  x_previous_error rq 1
  cmd_argv rq 1
  shell_ptr rq 1
  sh_argv rq 2
  cmd_argc rd 1
  screen rd 1
  width rd 1
  height rd 1
  cell_w rd 1
  cell_h rd 1
  ascent rd 1
  cols rd 1
  rows rd 1
  window_attributes rb XWINDOWATTR_BYTES
  resize_drain_passes rb 1
  resize_pending rb 1
  resize_width rd 1
  resize_height rd 1
  resize_wrap rb 1
  resize_active_wrap rb 1
  resize_active_x rd 1
  resize_active_y rd 1
  reflow_cursor_row rd 1
  reflow_cursor_col rd 1
  reflow_last rd 1
  reflow_new_head rd 1
  reflow_new_x rd 1
  reflow_new_y rd 1
  resize_old_rows rd 1
  resize_old_cols rd 1
  resize_row rd 1
  resize_saved_attr rd 1
  cursor_x rd 1
  cursor_y rd 1
  old_cx rd 1
  old_cy rd 1
  main_x rd 1
  main_y rd 1
  main_saved_x rd 1
  main_saved_y rd 1
  main_attr rd 1
  main_top rd 1
  main_bottom rd 1
  main_view rd 1
  main_cursor_show rd 1
  main_wrap_enable rd 1
  main_wrap_next rb 1
  main_insert_mode rb 1
  main_dec_graphics rb 1
  main_app_cursor rb 1
  main_bracketed rb 1
  main_mouse_mode rb 1
  main_mouse_sgr rb 1
  saved_x rd 1
  saved_y rd 1
  top rd 1
  bottom rd 1
  head rd 1
  histcount rd 1
  view rd 1
  curattr rd 1
  cursor_show rd 1
  wrap_enable rd 1
  glyph_width rd 1
  paint_y rd 1
  run_len rd 1
  run_glyph_offset rd 1
  parse_state rd 1
  utf_need rd 1
  utf_code rd 1
  utf_min rd 1
  csi_count rd 1
  csi_args rd 16
  csi_separator rb 16
  csi_colon_used rb 1
  csi_overflow rb 1
  csi_inter rb 1
  cursor_style rb 1
  focus_mode rb 1
  alt_scroll_off rb 1
  sync_mode rb 1
  sync_deadline rq 1
  kitty_state rb 16            ; stack index, then flags per level
  kitty_other rb 16            ; the inactive screen's stack
  xim rq 1
  xic rq 1
  xim_tried rb 1
  key_status rd 1
  key_mods rd 1
  key_out rb 136
  last_rune rd 1
  saved_attr rd 1
  saved_graphics rb 1
  main_saved_attr rd 1
  main_saved_graphics rb 1
  rune_ptr rq 1
  rune_len rd 1
  rune_x rd 1
  mark_metrics rb XGLYPHINFO_BYTES
  line_style rd 1
  line_y rd 1
  cluster_count rd 1
  cluster_new rd 8
  tab_stops rb MAXCOL
  osc_ignore rb 1
  osc_len rd 1
  erase_first rd 1
  erase_last rd 1
  saved_top rd 1
  cmdarg rd 1
  ptyfd rd 1
  pty_buffer rq 1
  pty_capacity rq 1
  pty_new_capacity rq 1
  pty_used rq 1
  pty_sent rq 1
  paste_offset rd 1
  childpid rd 1
  xfd rd 1
  randr_event_base rd 1
  refresh_pending rb 1
  randr_legacy rb 1
  randr_cache_valid rb 1
  align 8
  randr_display rq 1
  randr_root rq 1
  randr_child rq 1
  randr_error_base rd 1
  randr_major rd 1
  randr_minor rd 1
  randr_cache_count rd 1
  randr_win_x rd 1
  randr_win_y rd 1
  align 8
  randr_crtcs rb XRR_CRTC_CAP * XRR_CACHE_BYTES
  align 8
  frame_interval_ns rq 1
  next_frame_ns rq 1
  frame_now rq 2                   ; struct timespec
  frame_wait rq 2                  ; ppoll relative timeout
  key_state rd 1
  keysym rq 1
  clipboard_len rd 1
  transfer_len rd 1
  clip_len rd 1
  selection_draw_x0 rd 1
  selection_draw_x1 rd 1
  mouse_button_tmp rd 1
  mouse_col_tmp rd 1
  mouse_row_tmp rd 1
  mouse_suffix_tmp rb 1
  sel_anchor_x rd 1
  sel_anchor_y rd 1
  sel_end_x rd 1
  sel_end_y rd 1
  select_x0 rd 1
  select_y0 rd 1
  select_x1 rd 1
  select_y1 rd 1
  mode_on rb 1
  final_byte rb 1
  dirty_any rb 1
  altscreen rb 1
  selecting rb 1
  selection_active rb 1
  app_cursor rb 1
  insert_mode rb 1
  bracketed rb 1
  mouse_mode rb 1
  mouse_sgr rb 1
  csi_private rb 1
  csi_ignore rb 1
  wrap_next rb 1
  dec_graphics rb 1
  keybuf rb 128
  mouse_buffer rb 64
  winsize rb WINSIZE_BYTES
  pollfds rb 2*POLLFD_BYTES
  event rb XEVENT_BYTES
  render_color rb XRENDERCOLOR_BYTES
  color_ready rb PALETTE_CAP*2
  rgb_values rd PALETTE_CAP
  align 16
  colormap_xft rb PALETTE_CAP*2*XFTCOLOR_BYTES
  dirty rb MAXROW
  paint_valid rb MAXROW
  paint_full_frame rb 1
  align 16
  paint_x0 rd MAXROW
  paint_x1 rd MAXROW
  paint_rows rd 1
  align 16
  paint_snapshot rb MAXROW*ROWB
  glyphs rd MAXCOL
  osc_buffer rb OSC_CAP+4
  reply_buf rb 64
  iobuf rb PTY_READ_BYTES
  clipboard_buffer rb CLIPCAP
  clip_buffer rb CLIPCAP
  row_wrap rb RING
  clusters rb MAXCLUSTER*32
  reflow_wrap rb RING
  reflow_buffer rb RING*ROWB
  align 4096
  alternate rb MAXROW*ROWB
  history rb RING*ROWB
