#!/usr/bin/env python3
"""Real Settings flow with signed QA app, fictional routes, and a disposable profile snapshot."""
import json
import subprocess
import sys

import seed_settings as seed
import session_checks as qa

PATH = qa.FILES / 'Settings.json'
QA_ENV = qa.QA / 'engines'


def tree():
    return qa.tool('dump', qa.ID, 20, check=False).split('AXMenuBar')[0]


def see(*needles):
    def match():
        current = tree()
        return current if all(s in current for s in needles) else None
    return qa.wait(match, f'Expected {needles}, got {tree()}')


def press(name):
    # Programmatic NSRunningApplication activation can become stale if another
    # app takes focus. AXPress does not depend on pointer position.
    qa.tool('perform', qa.ID, name)


def choose(picker, option):
    try:
        qa.tool('choose', qa.ID, picker, option)
    except subprocess.CalledProcessError as error:
        raise AssertionError((error.stderr, error.stdout, tree())) from error


def settings():
    return json.loads(PATH.read_text())


def write_settings(value):
    PATH.write_text(json.dumps(value))


def fixture(extra=()):
    qa.stop()
    subprocess.run([sys.executable, str(qa.ROOT / 'scripts/qa/seed_settings.py'), '--recording-mode', 'pressStartStop', *extra], check=True)
    return settings()


def wait_for_launch():
    qa.wait(lambda: 'Settings' in qa.tool('windows', qa.ID, check=False).splitlines(), 'QA Settings missing')
    page = see('settings.section.workflows', 'settings.section.plugins')
    assert 'settings.section.engines' not in page, page


def launch():
    qa.reopen(environment=True)
    wait_for_launch()


def record_toggle(code=18):
    return qa.key(code, hold=380)


def assignments_and_current():
    saved = fixture()
    saved['shortcuts'][1]['enabled'] = False
    write_settings(saved)
    launch()
    press('settings.section.workflows')
    see('Dictation shortcuts', 'Apple Speech · Standard')
    assert 'Current dictation' not in tree()
    now = record_toggle()
    qa.event('recording', now)
    see('Current dictation', 'Recording', 'Apple Speech · Standard · English (United States)')
    record_toggle()
    qa.event('result', now)
    qa.wait(lambda: 'Current dictation' not in tree(), 'Live status stayed visible')
    press('Edit Apple QA')
    see('workflow.primary', 'Ready offline', 'Save Workflow')
    choose('workflow.language', 'Turkish')
    see('Turkish', 'Unavailable', 'Choose a different model or language.', 'Save Disabled')
    assert 'Save Workflow' not in tree() and settings() == saved
    choose('workflow.language', 'English')
    see('Save Workflow')
    press('workflow.advanced')
    choose('workflow.backup', 'Apple Speech · Extended Languages')
    press('workflow.doneOptions')
    press('Save Workflow')
    changed = settings()
    assert changed['shortcuts'][0]['id'].lower() == saved['shortcuts'][0]['id'].lower()
    assert changed['shortcuts'][0]['key'] == saved['shortcuts'][0]['key']
    assert changed['shortcuts'][0]['backup'] == seed.choice(seed.APPLE, 'dictation')
    press('settings.section.workflows')
    see('AXCheckBox | Apple QA')
    qa.activate(qa.ID)
    qa.tool('click', qa.ID, 'Apple QA')
    qa.wait(lambda: not settings()['shortcuts'][0]['enabled'], 'The enabled workflow did not turn off')
    print('Workflows owns assignments, language, live status, backup, and Apple Speech readiness.')


def active_backup():
    work = QA_ENV / 'loopback'
    work.mkdir(exist_ok=True)
    (work / 'port').unlink(missing_ok=True)
    (work / 'config.json').write_text(json.dumps({'primary': {'status': 503, 'delay': 1.6},
                                                   'backup': {'text': 'QA backup text', 'delay': 1.6}}))
    with subprocess.Popen([sys.executable, str(qa.ROOT / 'scripts/qa/api_fixture.py'), str(work)]) as server:
        try:
            port = qa.wait(lambda: (work / 'port').read_text() if (work / 'port').exists() else None, 'API fixture did not start')
            endpoint = f'http://127.0.0.1:{port}/v1'
            fixture(('--primary-endpoint', endpoint + '/primary', '--backup', 'api', '--backup-endpoint', endpoint + '/backup'))
            launch()
            press('settings.section.workflows')
            see('Dictation shortcuts', 'Primary QA API · qa-api')
            now = record_toggle(19)
            qa.event('recording', now)
            see('Current dictation', 'Recording', 'Primary QA API · qa-api · English (United States)')
            record_toggle(19)
            see('Transcribing…', 'Primary QA API · qa-api · English (United States)')
            see('Trying Backup QA API', 'Backup QA API · qa-api · English (United States)')
            result = qa.event('result', now)
            assert result['route'] == 'Backup QA API · qa-api (backup)' and result['text'] == 'QA backup text'
            qa.wait(lambda: 'Current dictation' not in tree(), 'Live status stayed visible')
            print('Live status switched from recording to backup and cleared when it finished.')
        finally:
            qa.stop()
            server.terminate()
            server.wait(timeout=5)


if __name__ == '__main__':
    qa.EVIDENCE = QA_ENV / 'events'
    qa.EVIDENCE.mkdir(parents=True, exist_ok=True)
    qa.stop()
    previous = PATH.read_bytes() if PATH.exists() else None
    try:
        if '--backup-only' in sys.argv:
            active_backup()
        else:
            assignments_and_current()
    finally:
        qa.stop()
        if previous is None:
            PATH.unlink(missing_ok=True)
        else:
            PATH.write_bytes(previous)
