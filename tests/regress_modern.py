#!/usr/bin/env python3
"""Features current shells, editors and TUIs rely on that esctest2 lacks:
kitty keyboard protocol, synchronized output, focus and mouse tracking, OSC
colors/clipboard, Compose input, text styles, cursor shapes, combining marks.

Run: xvfb-run -a python3 tests/regress_modern.py ./fasterm
"""
import base64
import ctypes as C
import os
import sys
import tempfile
import time
from pathlib import Path

from regress_scrollback_input import find_window, grab, send_key, size, wait, x
from regress_terminal_state import Term, expect
from regress_resize_clipboard import request_text

SHIFT, CTRL, ALT = 1, 4, 8
BACKGROUND = (0x16, 0x12, 0x10)       # b, g, r
x.XkbKeycodeToKeysym.argtypes = [C.c_void_p, C.c_ubyte, C.c_uint, C.c_uint]
x.XkbKeycodeToKeysym.restype = C.c_ulong
x.XRefreshKeyboardMapping.argtypes = [C.c_void_p]
x.XSetInputFocus.argtypes = [C.c_void_p, C.c_ulong, C.c_int, C.c_ulong]


def key(t, sym, state=0):
    send_key(t.d, t.win, sym if isinstance(sym, int) else ord(sym), state)
    return t.input()


def cell(t, frame, col, row, width=1):
    """All pixels of a character cell as (b, g, r) tuples."""
    data, stride = frame
    return [tuple(data[y*stride+px*4:y*stride+px*4+3])
            for y in range(3+row*t.ch, 3+(row+1)*t.ch)
            for px in range(3+col*t.cw, 3+(col+width)*t.cw)]


def lit(pixels):
    return sum(p != BACKGROUND for p in pixels)


def queries(t):
    expect(t.feed('\x1b[?2026$p\x1b[?2004$p\x1b[?25$p\x1b[?9999$p\x1b[4$p'),
           b'\x1b[?2026;2$y\x1b[?2004;2$y\x1b[?25;1$y\x1b[?9999;0$y\x1b[4;2$y')
    expect(t.feed('\x1b[?2004h\x1b[?2004$p'), b'\x1b[?2004;1$y')
    expect(t.feed('\x1b[c\x1b[>c\x1b[>q'), b'\x1b[?62;22;52c\x1b[>1;400;0c\x1bP>|fasterm\x1b\\')
    expect(t.feed('\x1b]11;?\x07\x1b]10;?\x1b\\\x1b]4;1;?\x07'),
           b'\x1b]11;rgb:1010/1212/1616\x07\x1b]10;rgb:c4c4/c6c6/caca\x1b\\\x1b]4;1;rgb:cdcd/3131/3131\x07')
    expect(t.feed('\x1b[14t\x1b[16t\x1b[18t'),
           f'\x1b[4;{24*t.ch};{80*t.cw}t\x1b[6;{t.ch};{t.cw}t\x1b[8;24;80t'.encode())


def kitty_keyboard(t):
    expect(t.feed('\x1b[?u'), b'\x1b[?0u')
    expect(key(t, 'i', CTRL), b'\t')
    expect(t.feed('\x1b[>1u\x1b[?u'), b'\x1b[?1u')
    for sym, state, want in (
            ('i', CTRL, '\x1b[105;5u'), ('a', 0, 'a'), ('A', SHIFT, 'A'), ('a', ALT, '\x1b[97;3u'),
            ('A', SHIFT | CTRL, '\x1b[97;6u'), (0xff1b, 0, '\x1b[27u'), (0xff0d, 0, '\r'),
            (0xff0d, SHIFT, '\x1b[13;2u'), (0xff0d, CTRL, '\x1b[13;5u'), (0xff09, 0, '\t'),
            (0xff09, SHIFT, '\x1b[9;2u'), (0xff08, 0, '\x7f'), (0xff08, CTRL, '\x1b[127;5u'),
            (' ', CTRL, '\x1b[32;5u'), (0xff52, 0, '\x1b[A'), (0xff52, CTRL, '\x1b[1;5A'),
            (0xffbe, 0, '\x1b[P'), (0xffc0, 0, '\x1b[13~'), (0xffc0, SHIFT, '\x1b[13;2~'),
            (0xffff, CTRL, '\x1b[3;5~')):
        expect(key(t, sym, state), want.encode())
    # Each screen has its own flags; popping restores legacy input.
    expect(t.feed('\x1b[?1049h\x1b[?u\x1b[=1;1u\x1b[?u\x1b[?1049l\x1b[?u'),
           b'\x1b[?0u\x1b[?1u\x1b[?1u')
    expect(t.feed('\x1b[>0u\x1b[?u\x1b[<u\x1b[?u\x1b[<5u\x1b[?u'), b'\x1b[?0u\x1b[?1u\x1b[?0u')
    expect(key(t, 0xff1b), b'\x1b')


def compose(t):
    dead_acute, multi = 0xfe51, 0xff20
    spare = [c for c in range(8, 256) if not x.XkbKeycodeToKeysym(t.d, c, 0, 0)][:2]
    for code, sym in zip(spare, (dead_acute, multi)):
        x.XChangeKeyboardMapping(t.d, code, 1, (C.c_ulong*1)(sym), 1)
    x.XSync(t.d, 0)
    time.sleep(.2)
    while x.XPending(t.d):
        event = C.create_string_buffer(192)
        x.XNextEvent(t.d, event)
        x.XRefreshKeyboardMapping(event)
    for sequence, want in (((dead_acute, 'e'), 'é'), ((multi, 's', 's'), 'ß')):
        for sym in sequence:
            send_key(t.d, t.win, sym if isinstance(sym, int) else ord(sym))
        expect(t.input(), want.encode())


def focus(t):
    t.feed('\x1b[?1004h')
    x.XSetInputFocus(t.d, t.win, 1, 0)
    x.XSync(t.d, 0)
    expect(t.input(), b'\x1b[I')
    x.XSetInputFocus(t.d, 1, 1, 0)
    x.XSync(t.d, 0)
    expect(t.input(), b'\x1b[O')


def mouse(t):
    t.feed('\x1b[?1003;1006h')
    t.mouse(6, 4, 2)
    expect(t.input(), b'\x1b[<35;5;3M')
    t.mouse(4, 4, 2, state=CTRL)
    expect(t.input(), b'\x1b[<16;5;3M')
    t.mouse(6, 6, 2, button=1, state=1024)
    expect(t.input(), b'\x1b[<34;7;3M')
    t.mouse(4, 0, 0, button=6)
    expect(t.input(), b'\x1b[<66;1;1M')
    t.feed('\x1b[?1003l\x1b[?1049h')
    t.mouse(4, 0, 0, button=4)
    expect(t.input(), b'\x1b[A'*3)
    t.feed('\x1b[?1h')
    t.mouse(4, 0, 0, button=5)
    expect(t.input(), b'\x1bOB'*3)


def synchronized_output(t):
    t.feed('\x1b[?25l')
    before = t.pixels()
    t.feed('\x1b[?2026h half a frame')
    hidden = grab(t.d, t.win, *size(t.win))
    assert hidden == before, 'partial frame was shown'
    t.feed('\x1b[?2026l')
    done = t.pixels()
    assert done != before, 'finished frame was not shown'
    t.feed('\x1b[?2026h and more')
    time.sleep(.3)
    assert t.pixels() != done, 'unfinished frame froze the window'


def text_styles(t):
    t.feed('\x1b[?25la\x1b[2ma\x1b[0;9ma\x1b[0;8ma\x1b[0;2;7m \x1b[0ma')
    frame = t.pixels()
    normal, dim, strike, hidden = (cell(t, frame, n, 0) for n in range(4))
    assert max(map(sum, dim)) < max(map(sum, normal)) and lit(dim), 'dim text is not dimmer'
    assert lit(strike) > lit(normal), 'no strikethrough line'
    row = [strike[y*t.cw:(y+1)*t.cw] for y in range(t.ch)]
    assert any(lit(r) == t.cw for r in row), 'strikethrough does not span the cell'
    assert not lit(hidden), 'concealed text is visible'
    assert cell(t, frame, 5, 0) == normal, 'styles leaked past reset'


def cursor_shapes(t):
    t.feed('x\r')
    shapes = {}
    for style in (2, 4, 6, 0):
        t.feed(f'\x1b[{style} q')
        shapes[style] = cell(t, t.pixels(), 0, 0)
    white = {s: sum(p == (255, 255, 255) for p in v) for s, v in shapes.items()}
    expect(white[4], 2*t.cw)
    expect(white[6], 2*t.ch)
    assert white[2] > t.cw*t.ch//2 and shapes[2] == shapes[0], 'block cursor'
    t.feed('\x1b[2J\x1b[H漢\r')
    block = cell(t, t.pixels(), 0, 0, 2)
    ink = sum(p != (255, 255, 255) for p in block)
    assert block[t.cw*2-1] == (255, 255, 255) and ink > 20, 'block cursor hides a wide character'


def combining_marks(t):
    # Marks need a fallback font on many systems, so compare two of them.
    t.feed('\x1b[?25le\u0301 e\u0323')
    frame = t.pixels()
    above, below = ([n for n in range(t.ch) if lit(pixels[n*t.cw:(n+1)*t.cw])]
                    for pixels in (cell(t, frame, 0, 0), cell(t, frame, 2, 0)))
    assert above[0] < below[0] and above[-1] < below[-1], 'combining marks were not drawn'
    text = 'e\u0301x n\u0303 漢\u0301'
    t.feed('\x1b[2J\x1b[H'+text)
    expect(t.cursor(), b'\x1b[1;8R')
    expect(t.text(0, 0), text)


def wide_overwrite(t):
    t.feed('\x1b[?25l漢\x1b[1;2Hx')
    got = t.pixels()
    expect(t.text(0, 0), ' x')
    t.feed('\x1bc\x1b[?25l x')
    assert t.pixels() == got, 'half of a wide character was left behind'
    t.feed('\x1bc漢z\x1b[1;1Hy')
    expect(t.text(0, 0), 'y z')


def osc52(t):
    for text in ('copied é', 'long '*20000):
        t.feed(b'\x1b]52;c;' + base64.b64encode(text.encode()) + b'\x07')
        wait(lambda: x.XGetSelectionOwner(t.d, t.clipboard) == t.win)
        expect(request_text(t.d, t.requester, t.clipboard).decode(), text)
    t.feed('\x1b]52;c;?\x07')         # reading is refused, and changes nothing
    expect(request_text(t.d, t.requester, t.clipboard).decode(), text)


def saved_style(t):
    t.feed('\x1b[?25l\x1b[31m\x1b7\x1b[0;44m\x1b8a')
    got = t.pixels()
    t.feed('\x1bc\x1b[?25l\x1b[31ma')
    assert t.pixels() == got, 'DECRC did not restore colors'


CASES = [queries, kitty_keyboard, compose, focus, mouse, synchronized_output, text_styles,
         cursor_shapes, combining_marks, wide_overwrite, osc52, saved_style]


def main():
    failed = []
    for case in CASES:
        with tempfile.TemporaryDirectory(prefix='modern-') as tmp:
            term = Term(Path(tmp))
            try:
                case(term)
            except (AssertionError, TimeoutError, BrokenPipeError) as error:
                failed.append(case.__name__)
                print(f'FAIL {case.__name__}: {error}'[:400], flush=True)
            finally:
                x.XSync(term.d, 0)
                term.proc.kill()
                term.proc.wait()
                wait(lambda: not find_window())
                x.XCloseDisplay(term.d)
                os.close(term.fifo)
    if failed:
        sys.exit(f'{len(failed)}/{len(CASES)} modern feature cases failed')
    print(f'PASS: {len(CASES)} keyboard protocol, input, query, clipboard and rendering cases')


if __name__ == '__main__':
    main()
