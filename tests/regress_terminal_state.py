#!/usr/bin/env python3
"""Parser, wrap, erase, selection, mouse, keyboard and clipboard edge cases.

One terminal is driven through a FIFO; its screen text is read back through
Ctrl+Shift+C and its replies/input through the child's stdin log.
Run: xvfb-run -a python3 tests/regress_terminal_state.py ./fasterm
"""
import ctypes as C
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from regress_scrollback_input import find_window, grab, send_key, send_mouse, size, wait, x
from regress_resize_clipboard import request_text, resize

BIN = str(Path(sys.argv[1] if len(sys.argv) > 1 else './fasterm').resolve())
CTRL_SHIFT = 5
CHILD = r'''
import os, select, sys, tty
tty.setraw(0)
fifo = os.open(sys.argv[1], os.O_RDWR)
log = open(sys.argv[2], 'ab', buffering=0)
while True:
    for fd in select.select([0, fifo], [], [])[0]:
        data = os.read(fd, 65536)
        if fd == 0:
            log.write(data)
        else:
            while data:
                data = data[os.write(1, data):]
'''
x.XDestroyWindow.argtypes = [C.c_void_p, C.c_ulong]
x.XSync.argtypes = [C.c_void_p, C.c_int]
x.XSelectInput.argtypes = [C.c_void_p, C.c_ulong, C.c_long]
x.XChangeProperty.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_ulong, C.c_int,
                              C.c_int, C.c_char_p, C.c_int]
x.XChangeKeyboardMapping.argtypes = [C.c_void_p, C.c_int, C.c_int, C.c_void_p, C.c_int]


class Term:
    def __init__(self, folder):
        self.log = folder/'log'
        self.log.touch()
        fifo, child = folder/'fifo', folder/'child.py'
        os.mkfifo(fifo)
        child.write_text(CHILD)
        self.proc = subprocess.Popen([BIN, '-e', sys.executable, str(child), str(fifo),
                                      str(self.log)], stderr=subprocess.DEVNULL)
        self.fifo = os.open(fifo, os.O_RDWR)
        self.d = x.XOpenDisplay(None)
        self.win = wait(find_window)
        w, h = size(self.win)
        self.cw, self.ch = (w-6)//80, (h-6)//24
        self.cols, self.pos = 80, 0
        self.requester = x.XCreateSimpleWindow(self.d, x.XDefaultRootWindow(self.d),
                                               0, 0, 1, 1, 0, 0, 0)
        self.clipboard = x.XInternAtom(self.d, b'CLIPBOARD', 0)
        self.reset()

    def input(self, until=None):
        """Bytes the child has received since the previous call."""
        def ready():
            data = self.log.read_bytes()[self.pos:]
            return data if data and (until is None or until in data) else None
        data = wait(ready, 3)
        self.pos += len(data)
        return data

    def feed(self, data):
        """Display data and return anything received up to the DSR reply."""
        if isinstance(data, str):
            data = data.encode()
        os.write(self.fifo, data + b'\x1b[5n')
        got = self.input(b'\x1b[0n')
        return got.replace(b'\x1b[0n', b'')

    def reset(self):
        self.feed('\x1bc')

    def cursor(self):
        os.write(self.fifo, b'\x1b[6n')
        return self.input(b'R')

    def mouse(self, typ, col, row, button=1, state=0, dx=1):
        send_mouse(self.d, self.win, typ, button, 3+col*self.cw+dx, 4+row*self.ch, state)

    def text(self, first, last):
        self.mouse(4, 0, first)
        self.mouse(5, self.cols-1, last)
        return self.copied()

    def copied(self):
        send_key(self.d, self.win, ord('c'), CTRL_SHIFT)
        wait(lambda: x.XGetSelectionOwner(self.d, self.clipboard) == self.win)
        return request_text(self.d, self.requester, self.clipboard).decode()

    def pixels(self):
        time.sleep(.12)
        return grab(self.d, self.win, *size(self.win))


def expect(got, want):
    assert got == want, f'got {got!r}, expected {want!r}'


def multibyte_wrap(t):
    t.feed('─'*85)
    expect(t.text(0, 1), '─'*85)


def truncated_utf8(t):
    t.feed(b'\xe2A\xe2\x94\r\nBC\xe0\x80\x9bD')
    expect(t.text(0, 1), '\ufffdA\nBC\ufffdD')


def hidden_strings(t):
    t.feed('a\x1b)0b\x1b#5c\x1bP+q544e\x1b\\d\x1b_Gx=1\x1b\\e\x1b]2;t\x1b[1mf')
    expect(t.text(0, 0), 'abcdef')


def private_csi(t):
    t.feed('\x1b[s\x1b[5;7H\x1b[?u\x1b[?1;1S')
    expect(t.cursor(), b'\x1b[5;7R')


def many_csi_parameters(t):
    t.feed('\x1b[' + '1;'*20 + 'mOK')
    expect(t.text(0, 0), 'OK')


def copied_gaps(t):
    t.feed('a\tb\r\n漢x')
    expect(t.text(0, 1), 'a       b\n漢x')


def copied_wrapped_space(t):
    t.feed('a'*79 + ' b')
    expect(t.text(0, 1), 'a'*79 + ' b')


def erase_ends_wrap(t):
    t.feed('c'*85 + '\x1b[H\x1b[2Jab\r\ncd')
    expect(t.text(0, 1), 'ab\ncd')


def wrap_follows_scroll(t):
    t.feed('\x1b[1;5r\x1b[2;1H' + 'c'*85 + '\x1b[5;1H\nend')
    expect(t.text(0, 4), 'c'*85 + '\n\n\nend')


def pending_wrap_cancelled(t):
    t.feed('d'*80 + '\x1bEe')
    expect(t.text(0, 2), 'd'*80 + '\ne\n')


def margins(t):
    t.feed('1\r\n2\r\n3\r\n4\r\n5\x1b[2;3r\x1b[5;1H\x1b[L\x1b[M')
    expect(t.text(0, 4), '1\n2\n3\n4\n5')
    t.feed('\x1b[1;999r\x1b[24;1Hlast\nX')
    expect(t.text(22, 22), 'last')


def restore_after_shrink(t):
    t.feed('\x1b[24;80H\x1b7')
    resize(t.d, t.win, 40, 10, t.cw, t.ch)
    t.feed('\x1b8')
    got = t.cursor()
    resize(t.d, t.win, 80, 24, t.cw, t.ch)
    expect(got, b'\x1b[10;40R')


def drag_while_scrolling(t):
    t.feed('\r\n'.join(f'L{n:02d}' for n in range(24)))
    t.mouse(4, 0, 10)
    x.XSync(t.d, 0)
    time.sleep(.1)
    t.feed('\r\n\r\n')
    t.mouse(5, 2, 8)
    expect(t.copied(), 'L10')


def styles(t):
    t.feed('\x1b[?25l')
    blank = t.pixels()
    t.feed('\x1b[4;7m\x1b[2J\x1b[H\x1b[5@')
    assert t.pixels() == blank, 'underline/inverse leaked into erased cells'
    t.feed('\x1b[0m\x1b[H\x1b[4mWave')
    plain = t.pixels()
    t.feed('\x1b[0m\x1b[H\x1b[4:3;58:2::9:4:1mWave')
    assert t.pixels() == plain, 'underline subparameters treated as SGR codes'


def selected_row_repaint(t):
    t.feed('\x1b[?25labcdefghijklmnopqrst')
    t.mouse(4, 0, 0)
    t.mouse(5, 19, 0)
    t.feed('\x1b[1;30Hz')
    partial = t.pixels()
    t.feed('\x1b[?25l')            # forces a complete repaint
    assert partial == t.pixels(), 'highlight erased text outside the changed span'


def mouse_reports(t):
    t.feed('\x1b[?1000h\x1b[?1006h')
    t.mouse(4, 2, 1)
    t.mouse(6, 3, 1, state=256)
    t.mouse(5, 3, 1)
    t.mouse(4, 0, 0, button=3)
    t.mouse(5, 0, 0, button=3)
    expect(t.input(b'2;1;1m'), b'\x1b[<0;3;2M\x1b[<0;4;2m\x1b[<2;1;1M\x1b[<2;1;1m')
    t.feed('\x1b[?1002h')
    t.mouse(4, 2, 1)
    t.mouse(6, 2, 1, state=256, dx=3)
    t.mouse(6, 4, 1, state=256)
    t.mouse(6, 4, 1, state=256, dx=3)
    t.mouse(5, 4, 1)
    expect(t.input(b'm'), b'\x1b[<0;3;2M\x1b[<32;5;2M\x1b[<0;5;2m')


def keys(t):
    t.feed('\x1b[?1h')
    send_key(t.d, t.win, 0xff50)
    expect(t.input(), b'\x1bOH')
    send_key(t.d, t.win, 0xff56, CTRL_SHIFT)
    expect(t.input(), b'\x1b[6;6~')
    for sym, want in ((0xe9, 'é'), (0x1000119, 'ę')):
        code = x.XKeysymToKeycode(t.d, 0xffc9)     # borrow F12
        code = code or keys.code
        keys.code = code
        x.XChangeKeyboardMapping(t.d, code, 1, (C.c_ulong*1)(sym), 1)
        x.XSync(t.d, 0)
        time.sleep(.2)
        while x.XPending(t.d):
            ev = C.create_string_buffer(192)
            x.XNextEvent(t.d, ev)
            if C.c_int.from_buffer(ev).value == 34:
                x.XRefreshKeyboardMapping(ev)
        send_key(t.d, t.win, sym)
        expect(t.input(), want.encode())


def vanished_requestor(t):
    t.feed('alive')
    t.text(0, 0)
    gone = x.XCreateSimpleWindow(t.d, x.XDefaultRootWindow(t.d), 0, 0, 1, 1, 0, 0, 0)
    utf = x.XInternAtom(t.d, b'UTF8_STRING', 0)
    x.XConvertSelection(t.d, t.clipboard, utf, utf, gone, 0)
    x.XDestroyWindow(t.d, gone)
    x.XSync(t.d, 0)
    time.sleep(.2)
    assert t.proc.poll() is None, 'terminal died with a clipboard requestor'
    expect(t.text(0, 0), 'alive')


def incremental_paste(t):
    d = t.d
    owner = x.XCreateSimpleWindow(d, x.XDefaultRootWindow(d), 0, 0, 1, 1, 0, 0, 0)
    utf, incr = x.XInternAtom(d, b'UTF8_STRING', 0), x.XInternAtom(d, b'INCR', 0)
    x.XSelectInput(d, t.win, 1 << 22)
    x.XSetSelectionOwner(d, t.clipboard, owner, 0)
    for attempt in range(20):
        chunks = [b'<%d ' % attempt, b'middle ', b'end>', b'']
        want = b''.join(chunks)
        send_key(d, t.win, ord('v'), CTRL_SHIFT)
        prop, end, got = None, time.monotonic()+3, b''
        while time.monotonic() < end and (chunks or got != want):
            while x.XPending(d):
                ev = C.create_string_buffer(192)
                x.XNextEvent(d, ev)
                kind = C.c_int.from_buffer(ev).value
                word = lambda at: C.c_ulong.from_buffer(ev, at).value
                if kind == 30:                     # SelectionRequest
                    prop = word(64)
                    x.XChangeProperty(d, t.win, prop, incr, 32, 0, bytes(8), 1)
                    note = C.create_string_buffer(192)
                    C.c_int.from_buffer(note).value = 31
                    for at, value in ((32, t.win), (40, word(48)), (48, word(56)), (56, prop)):
                        C.c_ulong.from_buffer(note, at).value = value
                    x.XSendEvent(d, t.win, 0, 0, note)
                elif (kind == 28 and word(40) == prop and chunks
                      and C.c_int.from_buffer(ev, 56).value == 1):
                    part = chunks.pop(0)
                    x.XChangeProperty(d, t.win, prop, utf, 8, 0, part, len(part))
                x.XFlush(d)
            got = t.log.read_bytes()[t.pos:]
        t.pos += len(got)
        expect(got, want)
    x.XSelectInput(d, t.win, 0)
    x.XSync(d, 0)                      # before the terminal window goes away


CASES = [multibyte_wrap, truncated_utf8, hidden_strings, private_csi, many_csi_parameters,
         copied_gaps, copied_wrapped_space, erase_ends_wrap, wrap_follows_scroll,
         pending_wrap_cancelled, margins, restore_after_shrink, drag_while_scrolling, styles,
         selected_row_repaint, mouse_reports, keys, incremental_paste, vanished_requestor]


def main():
    failed = []
    for case in CASES:
        with tempfile.TemporaryDirectory(prefix='state-') as tmp:
            term = Term(Path(tmp))
            try:
                case(term)
            except (AssertionError, TimeoutError, BrokenPipeError) as error:
                failed.append(case.__name__)
                print(f'FAIL {case.__name__}: {error}'[:300], flush=True)
            finally:
                term.proc.kill()
                term.proc.wait()
                wait(lambda: not find_window())    # the next case must not find this one
                x.XCloseDisplay(term.d)
                os.close(term.fifo)
    if failed:
        sys.exit(f'{len(failed)}/{len(CASES)} terminal state cases failed')
    print(f'PASS: {len(CASES)} parser, wrap, erase, selection, mouse, keyboard and clipboard cases')


if __name__ == '__main__':
    main()
