#!/usr/bin/env python3
"""Capture the signed QA Settings window and verify focus using real key events.

Called from plugin_detail_checks with the Cohere detail page open and the model ready.
Changes system appearance temporarily and restores the previous value even on failure.
"""
import subprocess
import time

import engine_settings_checks as engine
import session_checks as qa

DISCOVER_ROW = 'catalog.detail.156B8506-FD90-481B-AD38-49D1EB6B2890'
COHERE = '61d6bab4-98bc-406a-b0fe-698df6d58419'
BACK = 'plugins.detail.back'
REMOVE = 'officialModel.remove.cohere-transcribe-2-nano-q8_0'


def script(statement):
    return subprocess.check_output(['osascript', '-e', statement], text=True).strip()


def capture(work, label):
    pid = qa.running().split()[0]
    windows = subprocess.check_output([qa.QA / 'indicator-evidence/windows', pid], text=True)
    window_id = next(line.split()[0] for line in windows.splitlines() if float(line.split()[3]) >= 700)
    subprocess.run(['screencapture', '-x', '-o', '-l', window_id, work / f'{label}.png'], check=True)
    (work / f'{label}.ax.txt').write_text(engine.tree())


def key(code, modifiers=''):
    # System Events delivers native keys even when the invoking terminal has no HID posting access.
    suffix = f' using {modifiers} down' if modifiers else ''
    script(f'tell application "System Events" to key code {code}{suffix}')
    time.sleep(.15)


def tab_to(identifier):
    for _ in range(24):
        if identifier in qa.tool('focused', qa.ID, check=False):
            return
        key(48)


def focus_log(work, label, identifier):
    read = lambda: qa.tool('focused', qa.ID, check=False)
    state = qa.wait(lambda: value if identifier in (value := read()) else None,
                    f'{identifier} is not focused: {read()}')
    (work / f'{label}-focus.txt').write_text(state)


def check(work):
    qa.require_desktop()
    work.mkdir(parents=True, exist_ok=True)
    env = 'tell application "System Events" to tell appearance preferences to '
    prior = script(env + 'get dark mode')
    qa.activate(qa.ID)
    qa.tool('size', qa.ID, 'Settings', 790, 600)
    size = qa.tool('frame', qa.ID, 'Settings')
    assert float(size.split()[2]) == 790 and float(size.split()[3]) >= 600, size
    (work / 'minimum-size.txt').write_text(size + '\n')
    try:
        for name, dark in [('light', 'false'), ('dark', 'true')]:
            script(env + 'set dark mode to ' + dark)
            assert script(env + 'get dark mode') == dark
            time.sleep(0.35)
            engine.see('plugins.detail.title', 'Ready offline', REMOVE)
            capture(work, f'cohere-{name}-minimum')
    finally:
        script(env + 'set dark mode to ' + prior)

    cohere = next(c for c in engine.settings()['connections'] if c.get('manifest', {}).get('id') == COHERE)
    card = 'plugins.detail.' + cohere['id'].upper()
    # Give the QA window keyboard ownership again after the system appearance change.
    qa.activate(qa.ID)
    qa.tool('click', qa.ID, 'plugins.detail.title')
    tab_to(BACK)
    focus_log(work, 'detail-back', BACK)
    key(49)
    engine.see(card, 'Installed Plugins')
    tab_to(card)
    focus_log(work, 'installed-card', card)
    key(49)
    engine.see('plugins.detail.title', REMOVE)
    tab_to(REMOVE)
    focus_log(work, 'model-control', REMOVE)
    key(49)
    engine.see('Remove model download?')
    cancel = 'AXDescription: Cancel'
    tab_to(cancel)
    focus_log(work, 'confirmation-cancel', cancel)
    key(49)
    qa.wait(lambda: 'Remove model download?' not in engine.tree(), 'Remove confirmation did not close')
    engine.see('Ready offline')
    tab_to(BACK)
    key(49)
    engine.see(card)
    qa.tool('click', qa.ID, 'plugins.tab.discover')
    page = engine.see(DISCOVER_ROW)
    assert 'catalog.detail.' + COHERE.upper() not in page, page
    capture(work, 'discover-minimum')
    qa.tool('size', qa.ID, 'Settings', 1000, 690)
    capture(work, 'discover-wide')
    qa.tool('size', qa.ID, 'Settings', 790, 600)
    qa.tool('click', qa.ID, 'plugins.tab.installed')
    engine.see(card)
    engine.press(card)
    engine.see('Ready offline')
    print('Signed native light/dark and narrow/wide captures; keyboard Back, focus, navigation, confirmation and cancellation.', flush=True)
