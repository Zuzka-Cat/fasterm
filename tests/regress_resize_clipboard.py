#!/usr/bin/env python3
"""Real shell editing across resizes and independent X11 selection ownership.
Run: xvfb-run -a -s '-screen 0 3840x2160x24' python3 tests/regress_resize_clipboard.py ./fasterm
"""
import ctypes as C
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from regress_scrollback_input import x, find_window, wait, size, send_key, send_mouse
from regress_paste_resize import stop, test_paste

BIN = str(Path(sys.argv[1]).resolve())
x.XResizeWindow.argtypes = [C.c_void_p, C.c_ulong, C.c_uint, C.c_uint]
x.XInternAtom.argtypes = [C.c_void_p, C.c_char_p, C.c_int]
x.XInternAtom.restype = C.c_ulong
x.XDefaultRootWindow.argtypes = [C.c_void_p]
x.XDefaultRootWindow.restype = C.c_ulong
x.XCreateSimpleWindow.argtypes = [C.c_void_p, C.c_ulong, C.c_int, C.c_int,
                                C.c_uint, C.c_uint, C.c_uint, C.c_ulong, C.c_ulong]
x.XCreateSimpleWindow.restype = C.c_ulong
x.XGetSelectionOwner.argtypes = [C.c_void_p, C.c_ulong]
x.XGetSelectionOwner.restype = C.c_ulong
x.XSetSelectionOwner.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_ulong]
x.XConvertSelection.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_ulong, C.c_ulong, C.c_ulong]
x.XPending.argtypes = [C.c_void_p]
x.XNextEvent.argtypes = [C.c_void_p, C.c_void_p]
x.XGetWindowProperty.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_long,
    C.c_long, C.c_int, C.c_ulong, C.c_void_p, C.c_void_p, C.c_void_p, C.c_void_p, C.c_void_p]


def resize(d, win, cols, rows, cw, ch):
    expected = (cols*cw+6, rows*ch+6)
    x.XResizeWindow(d, win, *expected)
    x.XFlush(d)
    wait(lambda: size(win) == expected)
    time.sleep(.12)


def type_text(d, win, text):
    for ch in text:
        shifted = ch.isupper() or ch in '~!@#$%^&*()_+{}|:"<>?'
        send_key(d, win, ord(ch), int(shifted))


def request_text(d, requester, selection):
    utf = x.XInternAtom(d, b'UTF8_STRING', 0)
    prop = x.XInternAtom(d, b'REGRESSION_DATA', 0)
    x.XConvertSelection(d, selection, utf, prop, requester, 0)
    x.XFlush(d)
    ev = C.create_string_buffer(192)
    def notified():
        while x.XPending(d):
            x.XNextEvent(d, ev)
            if C.c_int.from_buffer(ev).value == 31:
                return True
    wait(notified)
    assert C.c_ulong.from_buffer(ev, 56).value == prop, 'selection conversion failed'
    typ, fmt, count, after, data = C.c_ulong(), C.c_int(), C.c_ulong(), C.c_ulong(), C.c_void_p()
    assert x.XGetWindowProperty(d, requester, prop, 0, 100000, 1, 0,
        C.byref(typ), C.byref(fmt), C.byref(count), C.byref(after), C.byref(data)) == 0
    try:
        assert fmt.value == 8 and not after.value
        return C.string_at(data, count.value)
    finally:
        x.XFree(data)


def test_clipboard(d, folder):
    fixture = folder/'selection.py'
    fixture.write_text("import os,time\nos.write(1,b'first clipboard text\\r\\nsecond primary text\\r\\n\\x1b[?25l')\ntime.sleep(30)\n")
    term = subprocess.Popen([BIN, '-e', sys.executable, str(fixture)], stderr=subprocess.PIPE)
    requester = x.XCreateSimpleWindow(d, x.XDefaultRootWindow(d), 0, 0, 1, 1, 0, 0, 0)
    clipboard = x.XInternAtom(d, b'CLIPBOARD', 0)
    try:
        win = wait(find_window)
        time.sleep(.25)
        w, h = size(win); cw, ch = (w-6)//80, (h-6)//24
        x.XSetSelectionOwner(d, clipboard, requester, 0)
        x.XFlush(d)
        # Clicking a cell used to replace browser clipboard with one character.
        send_mouse(d, win, 4, 1, 4, 4)
        send_mouse(d, win, 5, 1, 4, 4)
        time.sleep(.15)
        assert x.XGetSelectionOwner(d, clipboard) == requester, 'click stole browser clipboard'
        def select(row, length):
            send_mouse(d, win, 4, 1, 4, 4+row*ch)
            send_mouse(d, win, 5, 1, 4+(length-1)*cw, 4+row*ch)
            time.sleep(.12)
        select(0, len('first clipboard text'))
        assert x.XGetSelectionOwner(d, clipboard) == requester, 'drag stole browser clipboard'
        send_key(d, win, ord('c'), 5)
        time.sleep(.15)
        assert request_text(d, requester, clipboard) == b'first clipboard text'
        select(1, len('second primary text'))
        assert x.XGetSelectionOwner(d, 1) != win, 'drag took PRIMARY ownership'
        assert request_text(d, requester, clipboard) == b'first clipboard text', 'drag changed the clipboard snapshot'
        send_key(d, win, ord('c'), 5)
        time.sleep(.15)
        assert request_text(d, requester, clipboard) == b'second primary text'
    finally:
        stop(term)


def test_shell(d, folder):
    env = dict(os.environ, PS1='prompt> ', PROMPT_COMMAND='', HISTFILE='/dev/null')
    term = subprocess.Popen([BIN, '-e', '/bin/bash', '--noprofile', '--norc', '-i'],
                            env=env, stderr=subprocess.PIPE)
    try:
        win = wait(find_window)
        w, h = size(win); cw, ch = (w-6)//80, (h-6)//24
        time.sleep(.25)
        # Start at a tiny prompt at the bottom, then resize a long partial command.
        resize(d, win, 35, 6, cw, ch)
        for _ in range(12): send_key(d, win, 0xff0d)
        time.sleep(.15)
        token = 'abcdefghijklmnopqrstuvwxyz0123456789'*6
        result = folder/'result'
        type_text(d, win, 'printf '+token+' > '+str(result))
        time.sleep(.15)
        for cols, rows in [(110, 36), (19, 4), (70, 12), (300, 45), (100, 30)]:
            resize(d, win, cols, rows, cw, ch)
        send_key(d, win, 0xff0d)
        wait(lambda: result.exists())
        assert result.read_text() == token, 'shell input changed or was lost during resize'
        # A child must see the full enlarged PTY grid, beyond the old 256-col cap.
        resize(d, win, 300, 45, cw, ch)
        dims = folder/'dims'
        type_text(d, win, 'stty size > '+str(dims))
        send_key(d, win, 0xff0d)
        wait(lambda: dims.exists())
        assert dims.read_text().strip() == '45 300', dims.read_text()
    finally:
        stop(term)


def main():
    d = x.XOpenDisplay(None)
    assert d
    try:
        with tempfile.TemporaryDirectory(prefix='fasterm-') as tmp:
            test_clipboard(d, Path(tmp))
            test_shell(d, Path(tmp))
        print('PASS: clipboard ownership/snapshots, wrapped shell input survives resize, 300-column PTY')
    finally:
        x.XCloseDisplay(d)


if __name__ == '__main__': main()
