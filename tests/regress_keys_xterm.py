#!/usr/bin/env python3
"""Send identical real key presses to xterm and fasterm; the bytes must match.

xterm is the reference because TERM=xterm-256color promises its key encoding.
Run: xvfb-run -a python3 tests/regress_keys_xterm.py ./fasterm
Requires xterm and libXtst.
"""
import ctypes as C
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

BIN = str(Path(sys.argv[1] if len(sys.argv) > 1 else './fasterm').resolve())
CHILD = r'''
import os, sys, tty
tty.setraw(0)
os.write(1, sys.argv[2].encode().decode('unicode_escape').encode())
log = open(sys.argv[1], 'ab', buffering=0)
while True:
    log.write(os.read(0, 4096))
'''
x, t = C.CDLL('libX11.so.6'), C.CDLL('libXtst.so.6')
x.XOpenDisplay.restype = C.c_void_p
x.XDefaultRootWindow.argtypes, x.XDefaultRootWindow.restype = [C.c_void_p], C.c_ulong
x.XQueryTree.argtypes = [C.c_void_p, C.c_ulong] + [C.c_void_p]*4
x.XGetWindowAttributes.argtypes = [C.c_void_p, C.c_ulong, C.c_void_p]
x.XSetInputFocus.argtypes = [C.c_void_p, C.c_ulong, C.c_int, C.c_ulong]
x.XKeysymToKeycode.argtypes = [C.c_void_p, C.c_ulong]
x.XSync.argtypes = [C.c_void_p, C.c_int]
t.XTestFakeKeyEvent.argtypes = [C.c_void_p, C.c_uint, C.c_int, C.c_ulong]
ERRORS = C.CFUNCTYPE(C.c_int, C.c_void_p, C.c_void_p)(lambda *_: 0)
x.XSetErrorHandler(ERRORS)

KEYS = {'Up': 0xff52, 'Down': 0xff54, 'Left': 0xff51, 'Right': 0xff53, 'Home': 0xff50,
        'End': 0xff57, 'Insert': 0xff63, 'Delete': 0xffff, 'PageUp': 0xff55, 'PageDown': 0xff56,
        **{f'F{n}': 0xffbd+n for n in range(1, 13)},
        'Tab': 0xff09, 'Return': 0xff0d, 'Escape': 0xff1b, 'BackSpace': 0xff08, 'space': 0x20,
        'a': ord('a'), '3': ord('3'), 'slash': ord('/'), 'bracketleft': ord('['),
        'KP_Enter': 0xff8d, 'KP_Up': 0xff97, 'KP_Home': 0xff95, 'KP_Delete': 0xff9f}
MODS = {'Shift': 0xffe1, 'Alt': 0xffe9, 'Ctrl': 0xffe3}
COMBOS = [(), ('Shift',), ('Alt',), ('Ctrl',), ('Shift', 'Alt'), ('Shift', 'Ctrl'),
          ('Alt', 'Ctrl'), ('Shift', 'Alt', 'Ctrl')]


def skip(key, combo):
    """Combinations a terminal keeps for itself (paste, scrollback, font size)."""
    if key.startswith('KP_') and combo:          # xterm uses these for font size
        return True
    return 'Shift' in combo and key in ('Insert', 'PageUp', 'PageDown')


def window(d):
    root, parent, kids, n = C.c_ulong(), C.c_ulong(), C.POINTER(C.c_ulong)(), C.c_uint()
    x.XQueryTree(d, x.XDefaultRootWindow(d), C.byref(root), C.byref(parent), C.byref(kids), C.byref(n))
    for i in range(n.value):
        attrs = C.create_string_buffer(160)
        if x.XGetWindowAttributes(d, kids[i], attrs) and C.c_int.from_buffer(attrs, 92).value == 2:
            return kids[i]


def wait(fn, seconds=6):
    end = time.monotonic()+seconds
    while time.monotonic() < end:
        value = fn()
        if value:
            return value
        time.sleep(.02)
    raise TimeoutError


def record(d, command, setup):
    """Return {(key, combo): bytes} for one terminal."""
    result = {}
    with tempfile.TemporaryDirectory(prefix='keys-') as tmp:
        log, child = Path(tmp, 'log'), Path(tmp, 'child.py')
        log.touch()
        child.write_text(CHILD)
        proc = subprocess.Popen([*command, '-e', sys.executable, str(child), str(log), setup],
                                stderr=subprocess.DEVNULL)
        try:
            win = wait(lambda: window(d))
            time.sleep(.5)
            x.XSetInputFocus(d, win, 1, 0)
            x.XSync(d, 0)

            def press(syms):
                codes = [x.XKeysymToKeycode(d, s) for s in syms]
                assert all(codes), syms
                for code in codes:
                    t.XTestFakeKeyEvent(d, code, 1, 0)
                for code in reversed(codes):
                    t.XTestFakeKeyEvent(d, code, 0, 0)
                x.XSync(d, 0)

            pos = 0
            for name, sym in KEYS.items():
                for combo in COMBOS:
                    if skip(name, combo):
                        continue
                    # 'q' delimits: it proves the key was handled, even if silently.
                    press([MODS[m] for m in combo] + [sym])
                    press([ord('q')])
                    data = wait(lambda: (b := log.read_bytes()[pos:]).endswith(b'q') and b)
                    pos += len(data)
                    result[name, combo] = data[:-1]
        finally:
            proc.kill()
            proc.wait()
            wait(lambda: not window(d))
    return result


def main():
    d = x.XOpenDisplay(None)
    bad = total = 0
    # Alternate screen: paging keys belong to the application there.
    for label, setup in (('normal', r'\x1b[?1049h'), ('DECCKM', r'\x1b[?1049h\x1b[?1h')):
        want = record(d, ['xterm', '-xrm', '*metaSendsEscape: true', '-xrm', '*backarrowKeyIsErase: true',
                          '-xrm', '*omitTranslation: fullscreen', '-xrm', '*VT100.modifyOtherKeys: 0'], setup)
        got = record(d, [BIN], setup)
        for key in want:
            total += 1
            if want[key] != got[key]:
                bad += 1
                print(f'FAIL {label} {"+".join((*key[1], key[0]))}: got {got[key]!r}, xterm sends {want[key]!r}')
    if bad:
        sys.exit(f'{bad}/{total} keys differ from xterm')
    print(f'PASS: {total} key combinations send the same bytes as xterm')


if __name__ == '__main__':
    main()
