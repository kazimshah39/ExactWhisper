#!/usr/bin/env python3
"""Native app session checks, using an isolated signed build and a local API fixture.

Requires permission for the QA app and the invoking terminal, a focused disposable TextEdit
window, and previously downloaded Apple English SpeechTranscriber assets. Never runs against
the normal app, uploads to the internet, changes network settings, or edits existing documents.
"""
import json
import os
import signal
import uuid
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / 'build/qa'
APP = ROOT / 'build/QAData/Build/Products/Debug/ExactWhisper QA.app'
ID = 'com.kazim.exactwhisper.qa'
TEXT = 'com.apple.TextEdit'
FILES = Path.home() / 'Library/Application Support' / ID
FLAGS = '786432'
VOICE = QA / 'fixtures/voice.wav'
API_DIR = QA / 'session-api'
EVIDENCE = QA / 'session-evidence'
LOG = API_DIR / 'requests.jsonl'
CONFIG = API_DIR / 'config.json'


def require_desktop():
    if os.environ.get('EXACTWHISPER_DESKTOP_QA') != '1':
        raise SystemExit('Desktop QA is off. Use a dedicated QA Mac or an agreed test window. See docs/macos-testing.md.')


def tool(*args, check=True):
    require_desktop()
    return subprocess.run([str(QA / 'native'), *map(str, args)], check=check, capture_output=True, text=True).stdout.strip()


def wait(fn, statement, timeout=8):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := fn():
            return result
        time.sleep(0.08)
    raise AssertionError(statement)


def running():
    return tool('policy', ID, check=False)


def activate(bundle):
    tool('activate', bundle)
    wait(lambda: tool('front') == bundle, f'{bundle} did not activate')
    if bundle == TEXT:
        wait(lambda: 'AXRole: AXTextArea' in tool('focused', TEXT, check=False), 'TextEdit has no focused text area')


def stop():
    if process := running():
        os.kill(int(process.split()[0]), signal.SIGTERM)
        wait(lambda: not running(), 'QA app is still running')


def launch(*settings, close=True, mode='holdToTalk'):
    stop()
    recording = ['--recording-mode', mode] if mode else []
    subprocess.run([sys.executable, str(ROOT / 'scripts/qa/seed_settings.py'), *recording, *settings], check=True)
    reopen(environment=True)
    wait(lambda: 'Settings' in tool('windows', ID, check=False), 'Settings did not appear')
    if close:
        tool('close', ID)
        wait(lambda: running().endswith(' 1'), 'QA app did not enter background mode')
        activate(TEXT)


def reopen(*, environment=False):
    require_desktop()
    args = ['open']
    if environment:
        args += ['--env', f'EXACTWHISPER_QA_WAV={VOICE}', '--env', f'EXACTWHISPER_QA_EVIDENCE={EVIDENCE}']
    subprocess.run([*args, str(APP)], check=True)


def events(after=0):
    return sorted((event for path in EVIDENCE.glob('*.json')
                   if (event := json.loads(path.read_bytes()))['at'] >= after), key=lambda e: e['at'])


def event(name, after):
    return wait(lambda: next((e for e in events(after) if e['event'] == name), None),
                f'Expected event {name}, got {events(after)}')


def requests(after=0):
    return [r for line in LOG.read_text().splitlines() if (r := json.loads(line))['at'] >= after] if LOG.exists() else []


def key(code=19, hold=260):
    now = time.time()
    tool('key', code, FLAGS, hold)
    # NativeQA's synthetic key pair carries these flags on both events.
    # Restore neutral key state for the next action.
    tool('modifier', 59, 0)
    tool('modifier', 58, 0)
    return now


def text():
    return tool('value', TEXT)


def open_disposable_document():
    require_desktop()
    docs = QA / 'native-docs'
    docs.mkdir(exist_ok=True)
    path = docs / f'ExactWhisper QA {uuid.uuid4()}.txt'
    path.write_text('')
    subprocess.run(['open', '-a', 'TextEdit', str(path)], check=True)
    wait(lambda: path.name in tool('windows', TEXT, check=False), 'Disposable TextEdit document did not open')
    activate(TEXT)
    wait(lambda: tool('value', TEXT, check=False) == '', 'Disposable TextEdit document did not receive focus')
    return path


def no_working_wav():
    wait(lambda: not list((FILES / 'Working').glob('*.wav')), 'Working WAV remained after completion')


def takes():
    return sorted((FILES / 'Recovery').glob('*/Take.json'))


def configuration(**routes):
    CONFIG.write_text(json.dumps(routes))


def check_background():
    launch(close=False)
    activate(ID)
    first = running()
    assert first.endswith(' 0'), first
    wait(lambda: 'AXDockItem | ExactWhisper QA' in tool('dump', 'com.apple.dock', 4), 'QA Dock item did not appear')
    tool('close', ID)
    wait(lambda: running().endswith(' 1'), 'Settings close did not change policy')
    wait(lambda: 'AXDockItem | ExactWhisper QA' not in tool('dump', 'com.apple.dock', 4), 'QA Dock item did not disappear')
    activate(TEXT)
    original = text()
    fixed = event('result', key())
    assert fixed['inserted'] and 'Fixed Reply Sample' in fixed['route']
    assert text() == original + fixed['text']
    start = time.time()
    tool('down', 20, FLAGS)
    try:
        assert event('repeat', start)['inserted']
        assert text() == original + fixed['text'] * 2
        tool('repeatKey', 20, FLAGS)
    finally:
        tool('up', 20, FLAGS)
        tool('modifier', 59, 0)
        tool('modifier', 58, 0)
    assert text() == original + fixed['text'] * 2
    assert [e['event'] for e in events(start)] == ['repeat']
    activate(TEXT)
    started = key(18)
    apple = event('result', started)
    assert apple['inserted'] and 'Apple Speech' in apple['route'], (events(started), tool('front'))
    assert text().endswith(apple['text'])
    reopen()
    wait(lambda: running() == first and 'Settings' in tool('windows', ID), 'Reopen did not restore same process')
    wait(lambda: 'AXDockItem | ExactWhisper QA' in tool('dump', 'com.apple.dock', 4), 'QA Dock item did not return')
    activate(ID)
    tool('key', 12, 1048576)  # Command–Q uses the app menu, not the Settings sidebar.
    wait(lambda: not running(), 'Quit did not stop QA app')
    launch('--no-auto-paste')
    original = text()
    fixed = event('result', key())
    assert not fixed['inserted'] and text() == original
    activate(TEXT)
    repeated = event('repeat', key(20))
    assert repeated['inserted'] and text() == original + fixed['text'], (repeated, tool('front'))
    no_working_wav()
    print('Settings/Dock/quit, independent background hotkeys, real TextEdit insertion, auto-paste off, and repeat paste passed.', flush=True)


def check_recovery(endpoint):
    configuration(primary={'disconnect': True})
    launch('--primary-endpoint', endpoint + '/primary')
    original = text()
    start = key()
    event('saved', start)
    assert [r['route'] for r in requests(start)] == ['primary']
    assert all(r['wav'] and r['model'] and not r['hasVocabulary'] for r in requests(start))
    assert text() == original and len(takes()) == 1
    no_working_wav()
    stop()
    configuration(primary={'text': 'Retry result'})
    start = time.time()
    reopen(environment=True)
    wait(lambda: 'Settings' in tool('windows', ID, check=False), 'Restart did not show Settings')
    activate(ID)
    tool('perform', ID, 'Recovery')
    assert len(takes()) == 1 and not requests(start)
    tool('perform', ID, 'Retry')
    wait(lambda: not takes(), 'Retry did not remove the saved WAV')
    assert [r['route'] for r in requests(start)] == ['primary']
    tool('close', ID)
    activate(TEXT)
    assert text() == original, 'Recovery unexpectedly pasted'
    assert event('repeat', key(20))['inserted'] and text() == original + 'Retry result'

    configuration(primary={'status': 503})
    event('saved', key())
    reopen()
    activate(ID)
    tool('perform', ID, 'Recovery')
    offline = time.time()
    take_path, = takes()
    take_id = json.loads(take_path.read_text())['id'].upper()
    tool('choose', ID, f'recovery.rowEngine.{take_id}', 'Apple Speech · Standard')
    assert not requests(offline) and len(takes()) == 1, 'Changing the row engine started a retry'
    tool('perform', ID, f'recovery.retry.{take_id}')
    wait(lambda: not takes(), 'Use Offline did not remove failed audio')
    assert not requests(offline)
    tool('close', ID)
    activate(TEXT)
    assert text() == original + 'Retry result'

    event('saved', key())
    reopen()
    activate(ID)
    tool('perform', ID, 'Recovery')
    take_path, = takes()
    take_id = json.loads(take_path.read_text())['id'].upper()
    tool('perform', ID, f'recovery.discard.{take_id}')
    wait(lambda: not takes(), 'Discard did not delete the saved WAV')
    tool('close', ID)
    activate(TEXT)
    event('saved', key())
    stop()
    path, = takes()
    expired = json.loads(path.read_text())
    expired['createdAt'] -= 24 * 60 * 60 + 1
    path.write_text(json.dumps(expired))
    now = time.time()
    reopen(environment=True)
    wait(lambda: not takes(), 'Expired recording was retained')
    assert not requests(now)
    print('Network/provider failure, working-WAV cleanup, persisted Recovery, explicit API/local retry, no auto-paste/upload, Discard, and expiry passed.', flush=True)


def check_quiet_empty(endpoint, *, launch_mode=True):
    primary, backup = endpoint + '/primary', endpoint + '/backup'
    if launch_mode:
        launch('--primary-endpoint', primary, '--backup', 'api', '--backup-endpoint', backup)
        configuration(primary={'text': 'Kept result'})
        assert event('result', key())['inserted']
    before = text()
    configuration(primary={'text': ''}, backup={'text': 'Should not happen'})
    start = key()
    event('emptyResult', start)
    no_working_wav()
    assert [r['route'] for r in requests(start)] == ['primary'] and not takes()
    assert text() == before and 'ExactWhisper Dictation' not in tool('windows', ID)
    assert not any(e.get('title') == 'Nothing to paste' for e in events(start))
    if launch_mode:
        assert event('repeat', key(20))['inserted'] and text() == before + 'Kept result'


def check_quick_toggle(endpoint):
    primary = endpoint + '/primary'
    launch('--primary-endpoint', primary, mode='pressStartStop')
    before = text()
    configuration(primary={'text': 'Normal stop'})
    start = time.time()
    tool('doubleKey', 19, FLAGS)
    event('recording', start)
    event('cancelled', start)
    no_working_wav()
    assert 'ExactWhisper Dictation' not in tool('windows', ID) and text() == before and not takes()
    assert not requests(start) and not any(e.get('title') == 'Transcribing…' for e in events(start))
    start = key(19, hold=460)
    key()
    assert event('result', start)['inserted'] and text() == before + 'Normal stop'
    assert [r['route'] for r in requests(start)] == ['primary']
    print('Quick toggle cancelled before upload; a normal stop still transcribed. No HUD, audio file or Recovery left on cancel.', flush=True)


def check_fallback(endpoint):
    primary, backup = endpoint + '/primary', endpoint + '/backup'
    configuration(primary={'status': 503, 'delay': 0.5}, backup={'text': 'Backup outcome', 'delay': 0.9})
    launch('--primary-endpoint', primary, '--backup', 'api', '--backup-endpoint', backup)
    start = key()
    wait(lambda: any(e.get('title', '').startswith('Trying Backup QA API') for e in events(start)), 'Backup indicator missing')
    indicator = tool('dump', ID, 17)
    assert 'Trying Backup QA API' in indicator and 'English (United States)' in indicator, indicator.split('AXMenuBar')[0]
    result = event('result', start)
    assert 'backup' in result['route'] and result['inserted'], result
    calls = requests(start)
    assert [r['route'] for r in calls] == ['primary', 'backup'] and calls[1]['at'] - calls[0]['at'] >= 0.49, calls
    assert text().endswith('Backup outcome')
    start = key(18)
    assert 'backup' not in event('result', start)['route'] and not requests(start)

    check_quiet_empty(endpoint, launch_mode=False)
    configuration(primary={'status': 503, 'delay': 1.1})
    start = key()
    wait(lambda: requests(start), 'Primary request did not start')
    tool('perform', ID, 'Cancel')
    event('cancelled', start)
    assert [r['route'] for r in requests(start)] == ['primary'] and not takes()
    no_working_wav()

    configuration(primary={'status': 503}, backup={'status': 503})
    start = key()
    event('saved', start)
    assert [r['route'] for r in requests(start)] == ['primary', 'backup'] and len(takes()) == 1
    for approved, extra in [('unapproved', []), ('api', ['--wrong-destination'])]:
        launch('--primary-endpoint', primary, '--backup', approved, '--backup-endpoint', backup, *extra)
        start = key()
        event('saved', start)
        assert [r['route'] for r in requests(start)] == ['primary']
    assert len(takes()) == 3
    event('notSaved', key())
    assert len(takes()) == 3
    no_working_wav()
    print('Separate API outage, sequential remote backup exactly once, independent settings, cancel/silence, failed backup, missing/changed consent, and capacity passed.', flush=True)

    # A slow primary gives the user time to change focus during transcription.
    configuration(primary={'status': 503, 'delay': 0.9}, backup={'text': 'Held fallback'})
    launch('--primary-endpoint', primary, '--backup', 'api', '--backup-endpoint', backup)
    original = text()
    start = key()
    wait(lambda: requests(start), 'Primary never started')
    activate('com.apple.finder')
    result = event('result', start)
    assert 'backup' in result['route'] and not result['inserted']
    activate(TEXT)
    assert text() == original
    print('Changing focus during automatic fallback held the result and left the original field unchanged.', flush=True)


def check_slow_retry(endpoint):
    def retries_for(start):
        return [e for e in events(start) if e['event'] == 'retry']

    def wait_for_offer(start):
        offer = wait(lambda: next((e for e in events(start) if e.get('title') == 'Still transcribing…'), None),
                     'Retry offer did not appear')
        processing = next(e for e in events(start) if e.get('title') == 'Transcribing…')
        assert 4.8 <= offer['at'] - processing['at'] < 6.5, (offer, processing)
        wait(lambda: 'Retry Now' in tool('dump', ID, 14, check=False), 'Missing Retry Now button')

    def require_attempts(start, *routes):
        received = requests(start)
        assert [r['route'] for r in received] == list(routes), received
        assert len({r['audioSHA256'] for r in received}) == 1, received

    # A normal take stays compact. A slow take can finish without a second request.
    configuration(untouched={'delay': 6, 'text': 'Original result'}, fast={'text': 'Fast result'})
    launch('--primary-endpoint', endpoint + '/fast')
    start = key()
    assert event('result', start)['inserted'] and not retries_for(start)
    assert not any(e.get('title') == 'Still transcribing…' for e in events(start))
    launch('--primary-endpoint', endpoint + '/untouched')
    start = key()
    wait_for_offer(start)
    assert event('result', start)['text'] == 'Original result'
    require_attempts(start, 'untouched')
    assert not retries_for(start)

    # Click the actual nonactivating control, not just the accessibility action.
    configuration(slow=[{'delay': 8, 'text': 'Stale result'}, {'delay': 5.5, 'text': 'Retried result'}])
    launch('--primary-endpoint', endpoint + '/slow')
    original = text()
    start = key()
    wait_for_offer(start)
    tool('click', ID, 'dictation.retry')
    assert tool('front') == TEXT
    retry = event('retry', start)
    assert retry['at'] - start < 8, retry
    result = event('result', start)
    assert result['inserted'] and text() == original + 'Retried result', (result, text())
    assert len([e for e in events(start) if e.get('title') == 'Still transcribing…']) == 1
    assert len(retries_for(start)) == 1
    require_attempts(start, 'slow', 'slow')
    no_working_wav()

    # A prior click is not “forgiven” along with the Retry Now click.
    configuration(moved=[{'delay': 8}, {'text': 'Held result'}])
    launch('--primary-endpoint', endpoint + '/moved')
    original = text()
    start = key()
    wait_for_offer(start)
    other = open_disposable_document()
    try:
        tool('click', ID, 'dictation.retry')
        result = event('result', start)
        assert not result['inserted'] and not text() and result['text'] == 'Held result', result
        require_attempts(start, 'moved', 'moved')
    finally:
        tool('close', TEXT, other.name, check=False)
        other.unlink(missing_ok=True)
    wait(lambda: text() == original, 'The original target text changed after switching documents')

    configuration(primary=[{'delay': 12}, {'status': 503}], backup={'text': 'Backup result'},
                  failed=[{'delay': 12}, {'status': 503}], cancelled={'delay': 12})
    launch('--primary-endpoint', endpoint + '/primary', '--backup', 'api', '--backup-endpoint', endpoint + '/backup')
    start = key()
    wait_for_offer(start)
    tool('perform', ID, 'dictation.retry')
    assert event('result', start)['text'] == 'Backup result'
    require_attempts(start, 'primary', 'primary', 'backup')
    launch('--primary-endpoint', endpoint + '/cancelled')
    start = key()
    wait_for_offer(start)
    tool('perform', ID, 'Cancel')
    event('cancelled', start)
    assert not takes() and not retries_for(start)
    require_attempts(start, 'cancelled')
    launch('--primary-endpoint', endpoint + '/failed')
    start = key()
    wait_for_offer(start)
    tool('perform', ID, 'dictation.retry')
    event('saved', start)
    require_attempts(start, 'failed', 'failed')
    assert len(takes()) == 1
    no_working_wav()
    print('Slow retry: five-second offer, no automatic retry, same WAV once, original-target paste, late-result rejection, cancel, backup and Recovery passed.', flush=True)


def main():
    require_desktop()
    focused = sys.argv[1:] == ['--quiet-stop']
    assert VOICE.is_file() and APP.is_dir(), 'Prepare the signed QA build and fixture audio first.'
    assert tool('trusted') == 'true', 'Terminal needs Accessibility permission.'
    assert not takes(), 'Clear previous recordings from the isolated QA build before running.'
    document = open_disposable_document()
    for path in [EVIDENCE, API_DIR]:
        path.mkdir(exist_ok=True)
    for path in [API_DIR / 'port', LOG, CONFIG]:
        path.unlink(missing_ok=True)
    with subprocess.Popen([sys.executable, str(ROOT / 'scripts/qa/api_fixture.py'), str(API_DIR)]) as server:
        try:
            port = wait(lambda: (API_DIR / 'port').read_text() if (API_DIR / 'port').exists() else None,
                        'Local API fixture did not start')
            endpoint = 'http://127.0.0.1:' + port + '/v1'
            if focused:
                check_quick_toggle(endpoint)
                check_quiet_empty(endpoint)
                print('Empty dictation finished quietly with no fallback, no paste and Paste Last preserved.', flush=True)
            elif sys.argv[1:] == ['--slow-retry']:
                check_slow_retry(endpoint)
            else:
                check_background()
                check_recovery(endpoint)
                check_fallback(endpoint)
        finally:
            stop()
            server.terminate()
            server.wait(timeout=5)
            tool('close', TEXT, document.name, check=False)
            document.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
