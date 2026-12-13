#!/usr/bin/env python3
"""Exercise recording controls and Settings on the signed, disposable native QA app."""
import subprocess
import time
from pathlib import Path

import session_checks as qa

SETTINGS = 'Settings'
HUD = 'ExactWhisper Dictation'


def frame(title):
    return tuple(map(float, qa.tool('frame', qa.ID, title).split()))


def has_panel():
    return HUD in qa.tool('windows', qa.ID)


def notice(title, after):
    return next((item for item in qa.events(after) if item.get('title') == title), None)


def controls():
    # No recordingMode in settings: verify migration to the new default.
    qa.launch(mode=None)
    original = qa.text()
    start = time.time()
    try:
        qa.tool('down', 19, qa.FLAGS)
        qa.event('recording', start)
        qa.wait(has_panel, 'Recording panel missing')
        assert qa.tool('front') == qa.TEXT
        sx, sy, sw, sh = map(float, qa.tool('screen', 'cursor').split())
        x, y, width, height = frame(HUD)
        assert sx <= x <= sx + sw - width and abs(y - sy - 20) <= 1 and y + height <= sy + sh, (x, y, width, height)
        assert abs((x + width / 2) - (sx + sw / 2)) <= 1
        for _ in range(5):
            qa.tool('repeatKey', 19, qa.FLAGS)
    finally:
        qa.tool('up', 19, qa.FLAGS)
    qa.key(18)
    qa.key(20)
    assert has_panel() and qa.text() == original and not notice('Transcribing…', start + 0.01)
    assert [e['event'] for e in qa.events(start)].count('recording') == 1
    assert qa.tool('front') == qa.TEXT, 'Another desktop app took focus during the active take'
    qa.key()
    result = qa.event('result', start)
    assert result['inserted'] and qa.text() == original + result['text'], (result, qa.tool('front'))
    assert not notice('Pasted', start)
    qa.wait(lambda: not has_panel(), 'Panel stayed after successful paste')
    repeat = qa.key(20)
    assert qa.event('repeat', repeat)['inserted'] and not notice('Pasted', repeat)
    assert qa.text() == original + result['text'] * 2
    cancel = qa.key()
    qa.event('recording', cancel)
    qa.activate('com.apple.finder')
    qa.tool('click', qa.ID, 'Cancel')
    qa.event('cancelled', cancel)
    assert qa.tool('front') == 'com.apple.finder'
    qa.no_working_wav()
    print('Toggle default migration, repeat and unrelated keys, top-center HUD, cancel without focus loss, silent paste and repeat passed.', flush=True)

    qa.launch('--no-auto-paste')
    original = qa.text()
    start = time.time()
    try:
        qa.tool('down', 19, qa.FLAGS)
        qa.event('recording', start)
        qa.key(18)
        assert has_panel() and not notice('Transcribing…', start)
    finally:
        qa.tool('up', 19, qa.FLAGS)
    assert not qa.event('result', start)['inserted'] and qa.text() == original
    assert not notice('Ready to paste', start)
    qa.wait(lambda: not has_panel(), 'Skipped paste left an indicator')
    qa.activate('com.apple.finder')
    attempt = qa.key(20)
    assert not qa.event('repeat', attempt)['inserted']
    assert not notice('Can’t paste here', attempt) and not has_panel()
    qa.activate(qa.TEXT)
    assert qa.event('repeat', qa.key(20))['inserted']
    assert qa.text() == original + qa.event('result', start)['text']
    qa.launch('--no-paste-shortcut', mode='pressStartStop')
    start = qa.key()
    qa.event('recording', start)
    qa.activate('com.apple.finder')
    qa.key()
    assert not qa.event('result', start)['inserted']
    assert not notice('Ready to paste', start)
    qa.wait(lambda: not has_panel(), 'Focus change left an indicator')
    qa.activate(qa.TEXT)
    assert qa.text() == original + qa.event('result', start)['text']
    print('Hold to Talk, silent no-target paste, later successful paste, and changed-focus refusal passed.', flush=True)


def settings_size():
    qa.launch(close=False)
    qa.activate(qa.ID)
    initial = frame(SETTINGS)
    _, _, w, h = initial
    assert w == 790 and h >= 600, initial
    qa.tool('size', qa.ID, SETTINGS, 910, 712)
    larger = qa.wait(lambda: current if (current := frame(SETTINGS))[2] > w and current[3] > h else None, 'Could not grow Settings')
    qa.tool('size', qa.ID, SETTINGS, 570, 410)
    qa.wait(lambda: frame(SETTINGS)[2:] == initial[2:], 'Resize did not clamp at the opening size')
    print(f'Settings resized from {initial[2:]} to {larger[2:]} and clamps at the opening size (frame includes title bar).', flush=True)


def main():
    qa.EVIDENCE = qa.QA / 'controls-evidence'
    qa.EVIDENCE.mkdir(exist_ok=True)
    before = qa.tool('clip')
    document = qa.open_disposable_document()
    try:
        controls()
        settings_size()
        assert qa.tool('clip') == before, 'Dictation changed the clipboard'
        print('Clipboard is byte-for-byte unchanged.', flush=True)
    finally:
        qa.stop()
        qa.tool('close', qa.TEXT, document.name, check=False)
        document.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
