#!/usr/bin/env python3
"""Run the esctest2 conformance suite, limited to what current programs use.

esctest2 (Nachman/Dickey) is the maintained automatic xterm conformance suite.
Run through `make check-conformance`, which fetches it and builds a variant of
fasterm with DECRQCRA, the screen checksum esctest reads the screen with.
Usage: xvfb-run -a python3 tests/run_esctest.py TERMINAL ESCTEST_DIR [REGEX]
"""
import ast
import re
import subprocess
import sys
import tempfile
from pathlib import Path

# Test classes for sequences that shells, editors, multiplexers and TUIs emit.
CLASSES = ('APC BS CBT CHA CHT CNL CPL CR CUB CUD CUF CUP CUU DA DA2 DCH DCS DECDSR DECRC DECRQM '
           'DECSET DECSETTiteInhibit DECSTBM DECSTR DL ECH ED EL FF HPA HPR HTS HVP ICH IL IND LF NEL PM '
           'REP RI RIS RM SCORC SD SM SOS SU TBC VPA VPR VT').split()

# Tests are skipped when their code uses a feature nothing current depends on:
# left/right margins, origin mode, protected cells, 132 columns, reverse wrap,
# newline mode, and the 47/1047 alternate screens that 1049 replaced.
LEGACY_CODE = re.compile(r'DECLRMM|DECSLRM|DECOM\b|DECSCA|DECSASD|DECRLM|DECNCSM|DECCOLM|MoreFix|SM_Title|'
                         r'ReverseWrap|\bLNM|esccmd\.ALTBUF|OPT_ALTBUF\b|SPA|use8BitControls')
LEGACY_NAME = re.compile(
    r'8bit|InLRM|_LNM|Reverse|WrappedInline|WrapsInWraparound|DECDSR_(?!DECXCPR)|'
    r'DECRQM_ANSI_(?!IRM)|DECRQM_DEC_(?!DECCKM|DECAWM|DECTCEM)|'
    r'test_DA2?_')                    # these expect xterm's own identity


def current_tests(suite):
    names = set()
    for path in (suite/'tests').glob('*.py'):
        for cls in ast.parse(source := path.read_text()).body:
            if isinstance(cls, ast.ClassDef) and cls.name.removesuffix('Tests') in CLASSES:
                for method in cls.body:
                    if (isinstance(method, ast.FunctionDef) and method.name.startswith('test_')
                            and not LEGACY_NAME.search(method.name)
                            and not LEGACY_CODE.search(ast.get_source_segment(source, method))):
                        names.add(method.name)
    return names


def main():
    terminal, suite = str(Path(sys.argv[1]).resolve()), Path(sys.argv[2]).resolve()/'esctest'
    chosen = sys.argv[3] if len(sys.argv) > 3 else None
    include = chosen or rf'^({"|".join(CLASSES)})Tests\.({"|".join(sorted(current_tests(suite)))})$'
    with tempfile.TemporaryDirectory(prefix='esctest-') as tmp:
        log = Path(tmp, 'log')
        command = [sys.executable, '-B', str(suite/'esctest.py'), '--expected-terminal=xterm',
                   '--xterm-checksum=400', '--max-vt-level=4', '--timeout=1', '--no-print-logs',
                   f'--logfile={log}', f'--include={include}']
        subprocess.run([terminal, '-e', *command], cwd=tmp, timeout=180, stderr=subprocess.DEVNULL)
        text = log.read_text(errors='replace')
    summary = re.search(r'\*\*\* .*passed.*\*\*\*', text)
    if not summary or 'FAILED' in summary[0] or ' 0 tests passed' in summary[0]:
        if chosen:
            print(text)
        print('\n'.join(re.findall(r'^\*\*\* TEST (\S+) FAILED', text, re.M)))
        sys.exit(f'FAIL: {summary[0] if summary else "esctest did not finish: " + text[-800:]}')
    print(f'PASS: esctest2 {summary[0]}')


if __name__ == '__main__':
    main()
