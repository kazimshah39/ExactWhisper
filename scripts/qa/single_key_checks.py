#!/usr/bin/env python3
"""Signed QA app only. Run via an isolated QA profile; uses synthetic HID input, not physical keys."""
import json
import subprocess
import sys
import time

import session_checks as qa

FUNCTION = 1 << 23
OPTION = (1 << 19) | 0x40
COMMAND = (1 << 20) | 0x08
RIGHT_COMMAND = (1 << 20) | 0x10


def binding(code, label):
    return {'keyCode': code, 'keyLabel': label, 'modifiers': 0}


def setup(mode, routes, paste):
    qa.stop()
    subprocess.run([sys.executable, str(qa.ROOT / 'scripts/qa/seed_settings.py'), '--recording-mode', mode], check=True)
    path = qa.FILES / 'Settings.json'
    settings = json.loads(path.read_text())
    for row, trigger in zip(settings['shortcuts'], routes, strict=True):
        row['key'] = trigger
    settings['pasteLastKey'] = paste
    path.write_text(json.dumps(settings))
    qa.reopen(environment=True)
    qa.wait(lambda: 'Settings' in qa.tool('windows', qa.ID, check=False).splitlines(), 'Missing QA Settings')
    qa.tool('close', qa.ID)
    qa.activate(qa.TEXT)


def key(code, flags=0, duration=130):
    qa.tool('key', code, flags, duration)


def toggle():
    qa.activate(qa.TEXT)
    start = time.time()
    key(105, FUNCTION)
    qa.event('recording', start)
    key(105, FUNCTION)
    first = qa.event('result', start)
    assert first['inserted'] and 'Apple Speech' in first['route'], first
    start = time.time()
    qa.tool('modifier', 61, OPTION, 115)
    qa.event('recording', start)
    qa.tool('modifier', 61, OPTION, 115)
    second = qa.event('result', start)
    assert second['inserted'] and 'Fixed Reply' in second['route'], second
    before = qa.text()
    start = time.time()
    key(107, FUNCTION)
    assert qa.event('repeat', start)['inserted'] and qa.text() == before + second['text']
    print('F13 and Right Option started and stopped independent workflows; F14 pasted the last result.')


def hold_and_typing():
    setup('holdToTalk', (binding(55, 'Left Command'), binding(7, 'X')), binding(54, 'Right Command'))
    qa.activate(qa.TEXT)
    start = time.time()
    before = qa.text()
    key(0)  # A passes through; only the registered bare X is taken over.
    assert qa.text() == before + 'a', qa.text()
    assert not qa.events(start), qa.events(start)
    start = time.time()
    qa.tool('down', 7, 0)
    qa.event('recording', start)
    qa.tool('repeatKey', 7, 0)
    qa.tool('up', 7, 0)
    finished = qa.event('result', start)
    assert finished['inserted'] and qa.text() == before + 'a' + finished['text']
    assert sum(e['event'] == 'recording' for e in qa.events(start)) == 1
    start = time.time()
    qa.tool('modifier', 55, COMMAND, 760)
    assert qa.event('result', start)['inserted'], qa.events(start)
    start = time.time()
    qa.tool('modifier', 55, COMMAND)
    key(8, COMMAND)
    qa.tool('modifier', 55, 0)
    assert not qa.events(start), qa.events(start)
    before = qa.text()
    start = time.time()
    qa.tool('modifier', 54, RIGHT_COMMAND, 100)
    assert qa.event('repeat', start)['inserted'] and len(qa.text()) > len(before)
    start = time.time()
    qa.tool('modifier', 55, COMMAND)
    qa.tool('modifier', 54, COMMAND | RIGHT_COMMAND)
    qa.tool('modifier', 55, RIGHT_COMMAND)
    qa.tool('modifier', 54, 0)
    qa.tool('modifier', 55, 0)  # An orphaned release cannot arm either side.
    assert not qa.events(start), qa.events(start)
    print('Bare X Hold to Talk, typing, Left Command hold, Right Command paste, and no trigger from Cmd+C or overlapping sides passed.')


def conflict_and_fn():
    setup('pressStartStop', (binding(63, 'Fn / Globe'), binding(61, 'Right Option')), binding(61, 'Right Option'))
    qa.reopen()
    qa.wait(lambda: 'This key combination is used by another ExactWhisper shortcut.' in qa.tool('dump', qa.ID, 15),
            'Duplicate single-key conflict was not visible')
    qa.tool('close', qa.ID)
    qa.activate(qa.TEXT)
    start = time.time()
    qa.tool('modifier', 61, OPTION, 110)
    assert not qa.events(start), qa.events(start)
    start = time.time()
    qa.tool('modifier', 63, FUNCTION, 110)
    qa.event('recording', start)
    qa.tool('modifier', 63, FUNCTION, 110)
    assert qa.event('result', start)['inserted'], qa.events(start)
    print('Duplicate Right Option was rejected; an independently delivered Fn event triggered the Apple workflow.')


if __name__ == '__main__':
    qa.EVIDENCE = qa.QA / 'workflows/key-evidence'
    qa.EVIDENCE.mkdir(parents=True, exist_ok=True)
    document = qa.open_disposable_document()
    clipboard = qa.tool('clip')
    try:
        setup('pressStartStop', (binding(105, 'F13'), binding(61, 'Right Option')), binding(107, 'F14'))
        toggle()
        hold_and_typing()
        conflict_and_fn()
        assert qa.tool('clip') == clipboard
    finally:
        qa.stop()
        qa.tool('close', qa.TEXT, document.name, check=False)
        document.unlink(missing_ok=True)
        if qa.tool('clip') != clipboard:
            subprocess.run([str(qa.QA / 'native'), 'clipRestore'], input=clipboard, text=True, check=True)
