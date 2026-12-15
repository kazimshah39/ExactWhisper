#!/usr/bin/env python3
"""Deepgram GUI smoke for an already provisioned headless Tart guest (English UI).

Stage native (compiled NativeQA.swift), signed Debug ExactWhisper QA.app,
source.json (canonical registry entry), fixture.wav (synthetic audio), and
worker (or the versioned release asset name; override with --worker). Build the
actual worker with only its production transport URL changed to loopback below;
leave the production destination check in the worker protocol unchanged.

Run in the logged-in guest as its desktop user, with NativeQA Accessibility and
keyboard event access already granted. No build, signing, or VM setup is done here.
"""

import argparse
import hashlib
import json
import os
import plistlib
import pwd
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

QA_ID = 'com.kazim.exactwhisper.qa'
PLUGIN_ID = 'e8b67f38-10e4-4e93-a26d-bde1d541c250'
DESTINATION = 'https://api.deepgram.com/v1/listen'
HOST, PORT = '127.0.0.1', 49387
LOOPBACK = f'http://{HOST}:{PORT}/v1/listen'
VERSION = '1.0.0'
ASSET = f'{PLUGIN_ID}-{VERSION}-arm64'
ASSET_PATH = f'/releases/download/plugin-{PLUGIN_ID}-v{VERSION}/{ASSET}'
WAV_LIMIT = 24_000_000
NOVA3, NOVA2 = 'Deepgram · Nova-3', 'Deepgram · Nova-2'
LANGUAGE, LANGUAGE_TAG = 'French (Canada)', 'fr-CA'
DICTATION, FILE_TEXT = 'Deepgram heard the QA dictation.', 'Deepgram read the QA file.'
RECOVERED_TEXT = 'Deepgram recovered the QA recording.'
WORKFLOW = 'Deepgram QA'
KEY_CODE, KEY_FLAGS, KEY_LABEL = 19, 786432, '2'  # Control–Option–2


def require(ok, message):
    if not ok:
        raise AssertionError(message)


def wait_for(check, message, timeout=12):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := check():
            return result
        time.sleep(.12)
    raise AssertionError(message)


def run(*args, check=True, **kwargs):
    return subprocess.run(args, capture_output=True, check=check, timeout=12, **kwargs)


def read_json(path):
    return json.loads(path.read_bytes())


def is_wav(data):
    return len(data) > 44 and data[:4] == b'RIFF' and data[8:12] == b'WAVE'


def catalog_for(source, binary):
    require(source.get('id') == PLUGIN_ID and source.get('name') == 'Deepgram' and
            source.get('models') == ['nova-3', 'nova-2'] and source.get('destination') == DESTINATION and
            source.get('architecture') == 'arm64', 'source.json is not the canonical Deepgram registry entry')
    require(0 < len(binary) <= 16 * 1024 * 1024, 'Invalid signed plugin size')
    entry = {k: v for k, v in source.items() if k != 'sourceDirectory'}
    entry.update(version=VERSION, bytes=len(binary), sha256=hashlib.sha256(binary).hexdigest())
    return (json.dumps({'schemaVersion': 1, 'plugins': [entry]}, indent=2) + '\n').encode()


class Fixture:
    def __init__(self, out, catalog, binary, wav, key):
        self.key, self.wav = key, wav
        self.out = out / 'requests.jsonl'
        self.out.touch()
        self.assets = {'/catalog.json': ('application/json', catalog),
                       ASSET_PATH: ('application/octet-stream', binary)}
        self.lock = threading.Lock()
        self.gets, self.posts = [], []
        self.expected = None
        self.problems = []
        self.reply = threading.Event()

    def log(self, entry):
        with self.out.open('a') as log:
            log.write(json.dumps(entry).replace(self.key, '<redacted>') + '\n')

    def arm(self, model, language, status, transcript='', *, source='dictation'):
        with self.lock:
            require(self.expected is None and not self.problems, 'Unexpected fixture state')
            self.reply.clear()
            self.expected = model, language, status, transcript, source

    def check(self, count):
        with self.lock:
            require(not self.problems, '; '.join(self.problems))
            require(len(self.posts) == count, f'Expected {count} audio POSTs, got {len(self.posts)}')
            require(self.expected is None, 'Expected audio POST did not arrive')

    def post(self, path, headers, body):
        with self.lock:
            expected, self.expected = self.expected, None
            parts = urlsplit(path)
            query = parse_qs(parts.query, keep_blank_values=True)
            auth_ok = headers.get_all('Authorization') == [f'Token {self.key}']
            wav_ok = is_wav(body)
            entry = {'method': 'POST', 'path': parts.path, 'query': query, 'at': time.time(),
                     'auth_ok': auth_ok, 'wav': wav_ok, 'bytes': len(body),
                     'content_type': headers.get('Content-Type')}
            self.posts.append(entry)
            if expected is None:
                self.problems.append('Audio POST arrived outside an approved action')
            else:
                model, language, status, transcript, source = expected
                if not (parts.path == '/v1/listen' and auth_ok and wav_ok and
                        headers.get('Content-Type') == 'audio/wav' and headers.get('Accept') == 'application/json' and
                        query == {'model': [model], 'language': [language], 'smart_format': ['true'], 'mip_opt_out': ['true']}):
                    self.problems.append(f'{source}: wrong Deepgram path, headers, query, or raw WAV')
                if source in ('dictation', 'recovery') and body != self.wav:
                    self.problems.append(f'{source}: POST did not contain the exact staged WAV')
                entry.update(source=source, response=status)
            bad = bool(self.problems)
            self.log(entry)
        if bad:
            return 400, b'{}'
        if not self.reply.wait(20):
            with self.lock:
                self.problems.append('Driver did not release fixture response')
            return 500, b'{}'
        if status != 200:
            return status, b'{"message":"Synthetic provider rejection"}'
        return 200, json.dumps({'results': {'channels': [{'alternatives': [{'transcript': transcript}]}]}}).encode()

    @contextmanager
    def serve(self):
        fixture = self

        class Handler(BaseHTTPRequestHandler):
            def setup(self):
                self.request.settimeout(8)
                super().setup()

            def log_message(self, *_):
                pass

            def respond(self, status, content_type, data):
                self.send_response(status)
                self.send_header('Content-Type', content_type)
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                try:
                    self.wfile.write(data)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def do_GET(self):
                asset = fixture.assets.get(self.path)
                with fixture.lock:
                    fixture.gets.append(self.path)
                    fixture.log({'method': 'GET', 'path': self.path, 'status': 200 if asset else 404})
                    if not asset:
                        fixture.problems.append('Unexpected fixture GET; see requests.jsonl')
                self.respond(200, *asset) if asset else self.respond(404, 'application/json', b'{}')

            def do_POST(self):
                try:
                    length = int(self.headers['Content-Length'])
                    body = self.rfile.read(length) if 0 < length <= WAV_LIMIT else b''
                    if len(body) != length:
                        body = b''
                except (TypeError, ValueError, TimeoutError):
                    body = b''
                status, data = fixture.post(self.path, self.headers, body)
                self.respond(status, 'application/json', data)

        with ThreadingHTTPServer((HOST, PORT), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                yield
            finally:
                self.reply.set()
                server.shutdown()
                thread.join()


class Smoke:
    def __init__(self, stage, app, executable, out, fixture):
        self.stage, self.app, self.executable, self.out, self.fixture = stage, app, executable, out, fixture
        self.profile = Path.home() / 'Library/Application Support' / QA_ID
        self.evidence = out / 'events'
        self.evidence.mkdir()
        self.wav = stage / 'fixture.wav'
        self.refs = set()
        self.pid = None
        self.workflow_id = str(uuid.uuid4()).upper()

    def ax(self, command, *args, check=True, target=True):
        if target and self.pid is not None:
            require(self.owns_process(), 'Launched QA app exited')
        result = run(self.stage / 'native', command, *((QA_ID,) if target else ()), *map(str, args), check=False)
        if result.returncode and check:
            error = self.redact(result.stderr.decode(errors='replace').strip())
            raise AssertionError(f'NativeQA {command} failed: {error}')
        return result.stdout.decode(errors='replace').strip() if result.returncode == 0 else ''

    def redact(self, text):
        return text.replace(self.fixture.key, '<redacted>')

    def tree(self):
        # NativeQA prints the main window (with its sheets), then menus and any HUD window.
        return self.ax('dump', 24).split('\n  AXMenuBar', 1)[0]

    def see(self, *markers, artifact=None, timeout=12):
        def match():
            page = self.tree()
            return page if all(marker in page for marker in markers) else None
        page = wait_for(match, f'Missing UI markers: {markers}', timeout)
        if artifact:
            (self.out / f'{artifact}.ax').write_text(self.redact(page) + '\n')
        return page

    def has_process(self):
        return bool(self.ax('policy', target=False, check=False, *[QA_ID]))

    def foreground(self):
        if self.ax('front', target=False) != QA_ID:
            self.ax('activate')
        wait_for(lambda: self.ax('front', target=False) == QA_ID, 'QA app did not come to the front')

    def press(self, name):
        try:
            self.ax('perform', name)
        except AssertionError:
            self.foreground()
            self.ax('click', name)

    def choose(self, field, option):
        self.see(field)
        self.foreground()
        wait_for(lambda: self.ax('enabled', field, check=False) == 'true', f'Picker {field} did not become ready')
        self.ax('choose', field, option)

    def key(self, code, flags=0, hold=100):
        require(self.ax('front', target=False) == QA_ID, 'Refusing to send input outside the QA app')
        self.ax('key', code, flags, hold, target=False)

    @property
    def settings_path(self):
        return self.profile / 'Settings.json'

    def settings(self):
        return read_json(self.settings_path)

    def workflow(self):
        return next(item for item in self.settings()['shortcuts'] if item['id'].upper() == self.workflow_id)

    def connection(self):
        return next((c for c in self.settings()['connections'] if c.get('manifest', {}).get('id') == PLUGIN_ID), None)

    def keychain(self, action, ref):
        # Tokens(service: Bundle.main.bundleIdentifier) selects a generic password by uppercase UUID.
        result = run('/usr/bin/security', f'{action}-generic-password', '-s', QA_ID, '-a', ref, check=False)
        require(result.returncode in (0, 44), f'Unexpected Keychain status for {action}: {result.returncode}')
        return result.returncode == 0

    @contextmanager
    def isolated_profile(self):
        parent = self.profile.parent
        require(parent.is_dir() and parent.resolve() == parent, 'Expected a regular guest Application Support folder')
        lock = parent / f'.{QA_ID}.deepgram-smoke'
        lock.mkdir(mode=0o700)  # A stale lock may contain the original profile. Never overwrite it.
        original = lock / 'original-profile'
        profile_created = False
        snapshot = None
        try:
            require(not self.has_process(), 'Quit the existing QA app in the guest before running this script')
            require(not self.profile.is_symlink() and (not self.profile.exists() or self.profile.is_dir()),
                    'QA profile must be a regular directory')
            snapshot = run('/usr/bin/defaults', 'export', QA_ID, '-', check=False)
            if snapshot.returncode == 0:
                plistlib.loads(snapshot.stdout)
            else:
                require(b'does not exist' in snapshot.stderr, 'Could not back up QA preferences')
            if self.profile.exists():
                self.profile.rename(original)
            self.profile.mkdir(mode=0o700)
            profile_created = True
            seed = {'connections': [], 'dictionary': {'words': [], 'corrections': [], 'packs': []},
                    'shortcuts': [{'id': self.workflow_id, 'name': WORKFLOW, 'enabled': True,
                                   'key': {'keyCode': KEY_CODE, 'modifiers': 6144, 'keyLabel': KEY_LABEL},
                                   'primary': {'connectionID': '718EA428-8F3C-4A06-A00A-000000000001', 'model': 'speech'},
                                   'language': 'en-US', 'recordingMode': 'pressStartStop',
                                   'format': 'raw', 'autoPaste': False, 'useDictionary': False}]}
            self.settings_path.write_text(json.dumps(seed))
            yield
        finally:
            if profile_created or original.exists():
                try:
                    require(not self.has_process(), 'A QA app is still running; refusing to restore over its files')
                    if profile_created:
                        shutil.rmtree(self.profile)
                    if original.exists():
                        original.rename(self.profile)
                    if snapshot.returncode == 0:
                        run('/usr/bin/defaults', 'import', QA_ID, '-', input=snapshot.stdout)
                    else:
                        current = run('/usr/bin/defaults', 'export', QA_ID, '-', check=False)
                        if current.returncode == 0:
                            run('/usr/bin/defaults', 'delete', QA_ID)
                        else:
                            require(b'does not exist' in current.stderr, 'Could not check QA preferences during cleanup')
                except BaseException:
                    print(f'QA restore failed; inspect {lock} before rerunning.', file=sys.stderr)
                    raise
            lock.rmdir()

    def launch(self):
        require(not self.has_process(), 'A QA app is already running')
        # LaunchServices opens the app in the guest desktop session, not the SSH bootstrap.
        run('/usr/bin/open', '--env', f'EXACTWHISPER_QA_CATALOG_PORT={PORT}',
            '--env', f'EXACTWHISPER_QA_WAV={self.wav}', '--env', f'EXACTWHISPER_QA_EVIDENCE={self.evidence}', self.app)
        def launched():
            policy = self.ax('policy', check=False).split()
            if policy:
                self.pid = int(policy[0])
            return self.pid is not None and self.owns_process()
        wait_for(launched, 'LaunchServices did not start the staged QA app')
        event = self.await_event('settingsOpened', 0)
        require(event['pid'] == self.pid, 'AX is not targeting the launched QA process')
        self.foreground()
        self.see('settings.section.workflows', 'settings.section.plugins')

    def owns_process(self):
        if self.pid is None:
            return False
        command = run('/bin/ps', '-p', str(self.pid), '-o', 'comm=', check=False)
        return command.stdout.decode().strip() == str(self.executable)

    def stop(self):
        if self.owns_process():
            os.kill(self.pid, signal.SIGTERM)
            wait_for(lambda: not self.owns_process(), 'Staged QA app did not exit')
        self.pid = None

    def remember_token(self):
        if (self.connection() or {}).get('tokenReference'):
            self.refs.add(str(uuid.UUID(self.connection()['tokenReference'])).upper())

    def clean_tokens(self):
        # Also pick up a reference persisted just before an earlier UI assertion failed.
        try:
            self.remember_token()
        finally:
            for ref in self.refs:
                self.keychain('delete', ref)
                require(not self.keychain('find', ref), 'Synthetic key remained in the QA Keychain')

    def events(self, after):
        return sorted((e for path in self.evidence.glob('*.json') if (e := read_json(path))['at'] >= after),
                      key=lambda e: e['at'])

    def event(self, name, after):
        return next((e for e in self.events(after) if e['event'] == name), None)

    def await_event(self, name, after, timeout=12):
        return wait_for(lambda: self.event(name, after), f'Missing DEBUG event: {name}', timeout)

    def start_take(self, count, *, artifact=None):
        self.foreground()
        started = time.time()
        self.key(KEY_CODE, KEY_FLAGS, 420)
        recording = self.await_event('recording', started)
        require(recording['route'] == NOVA3, 'Wrong recording route')
        self.see('Current dictation', 'Recording', f'{NOVA3} · {LANGUAGE}', artifact=artifact)
        self.fixture.check(count)
        return started

    def install_and_configure(self):
        self.press('settings.section.plugins')
        detail = f'catalog.detail.{PLUGIN_ID.upper()}'
        install = f'catalog.install.{PLUGIN_ID.upper()}'
        self.see(detail, 'Deepgram', 'Official', 'Network', artifact='01-discover')
        self.press(detail)
        self.see(install, DESTINATION, artifact='02-install-review')
        self.fixture.check(0)
        require('/catalog.json' in self.fixture.gets and ASSET_PATH not in self.fixture.gets, 'Unexpected downloads before Install')
        self.press(install)
        self.see('Plugin installed.', 'deepgram.addKey', timeout=30)
        require(self.fixture.gets.count(ASSET_PATH) == 1, 'Expected exactly one signed worker download')
        connection = self.connection()
        require(connection and connection['catalogVersion'] == VERSION and not connection.get('tokenReference'),
                'Expected a signed catalog install without a key')
        require(connection['manifest']['destination'] == DESTINATION and
                hashlib.sha256(Path(connection['manifest']['executable']).read_bytes()).digest() ==
                hashlib.sha256(self.fixture.assets[ASSET_PATH][1]).digest(), 'Installed artifact or destination differs from the fixture')
        self.fixture.check(0)

        self.press('plugins.detail.back')
        self.see('plugins.tab.installed')
        self.foreground()
        self.ax('click', 'plugins.tab.installed')
        self.detail = f"plugins.detail.{connection['id'].upper()}"
        self.see('Installed Plugins', self.detail)
        self.press(self.detail)
        self.press('deepgram.addKey')
        self.see('Add Deepgram API Key', 'deepgram.key', 'deepgram.saveKey')
        self.foreground()
        self.ax('click', 'deepgram.key')
        focused = self.ax('focused')
        require('deepgram.key' in focused and 'AXSecureTextField' in focused, 'API key field is not focused and secure')
        require(self.ax('front', target=False) == QA_ID, 'Refusing to type the fixture key outside the QA app')
        # Set the accessibility value in the isolated guest; never stage the key on the clipboard.
        self.ax('set', 'deepgram.key', self.fixture.key)
        wait_for(lambda: self.ax('enabled', 'deepgram.saveKey') == 'true', 'API key edit did not reach SwiftUI')
        require(self.fixture.key not in self.tree(), 'Secure field exposed the plaintext fixture key to AX')
        self.press('deepgram.saveKey')
        self.see('deepgram.keySaved', 'API key saved.', artifact='03-key-saved')
        self.remember_token()
        ref, = self.refs
        require(self.keychain('find', ref), 'QA Keychain item for the saved reference is missing')
        require(self.fixture.key not in self.settings_path.read_text(), 'Settings stored the plaintext key')
        self.fixture.check(0)

        self.press('plugins.detail.back')
        self.press('settings.section.workflows')
        self.see('Dictation shortcuts', WORKFLOW)
        self.press(f'shortcut.edit.{self.workflow_id}')
        self.choose('workflow.primary', NOVA2)
        self.see(f'workflow.primary | {NOVA2}', 'Automatic / English & Spanish' if not self.workflow()['language'] else 'workflow.language')
        self.choose('workflow.primary', NOVA3)
        self.choose('workflow.language', LANGUAGE)
        self.see('workflow.uploadNotice', DESTINATION, 'Save Workflow', f'workflow.language | {LANGUAGE}', artifact='04-workflow-approval')
        require(not self.workflow().get('primaryPermission'), 'Draft choice already persisted upload approval')
        self.fixture.check(0)
        wait_for(lambda: self.ax('enabled', 'workflow.save') == 'true', 'Save Workflow did not become ready')
        self.press('workflow.save')
        self.see('Dictation shortcuts', NOVA3)
        approved = self.workflow()
        require(approved['primary'] == {'connectionID': connection['id'], 'model': 'nova-3'} and
                approved['language'] == LANGUAGE_TAG and
                approved['primaryPermission'] == {'route': approved['primary'], 'destination': DESTINATION} and
                not approved.get('backup'), 'Saved workflow model, language or production upload permission is wrong')
        self.fixture.check(0)
        print('PASS signed Discover install and secure key setup sent no audio; both Nova models selectable.', flush=True)

    def dictation(self):
        started = self.start_take(0, artifact='05-recording')
        self.fixture.arm('nova-3', LANGUAGE_TAG, 200, DICTATION)
        self.key(KEY_CODE, KEY_FLAGS)
        self.see('Current dictation', 'Transcribing…', f'{NOVA3} · {LANGUAGE}', artifact='06-processing')
        wait_for(lambda: self.fixture.posts, 'No dictation POST', timeout=10)
        self.fixture.check(1)
        self.fixture.reply.set()
        result = self.await_event('result', started, timeout=20)
        require(result['route'] == NOVA3 and result['text'] == DICTATION and result['inserted'] is False,
                'Dictation result or route did not match the fixture')
        wait_for(lambda: 'Current dictation' not in self.tree(), 'Live dictation status did not clear')
        self.fixture.check(1)
        history = read_json(self.profile / 'History/History.json')
        require([(r['engine'], r['text']) for r in history['entries']] == [(NOVA3, DICTATION)],
                'Expected only the Nova-3 dictation in History')
        self.press('settings.section.history')
        self.see(DICTATION, NOVA3, artifact='07-history')
        print('PASS no audio while recording; exactly one Nova-3/fr-CA raw WAV POST at stop and one History entry.', flush=True)
        return history

    def transcribe_file(self, history):
        self.press('settings.section.transcribeFile')
        self.see('file.choose', 'file.transcribe')
        require(self.ax('enabled', 'file.transcribe') == 'false', 'Transcribe enabled before choosing a file')
        self.foreground()
        self.press('file.choose')
        self.see('open-panel')
        self.key(5, 1179648)  # Command–Shift–G: Go to Folder/path in the native picker.
        self.see('PathTextField')
        self.ax('set', 'PathTextField', self.wav)
        time.sleep(.45)  # Let the path sheet resolve the file before Return.
        self.key(36)
        wait_for(lambda: self.ax('enabled', 'OKButton', check=False) == 'true', 'File chooser did not resolve fixture.wav')
        self.press('OKButton')
        self.see('file.selected | fixture.wav')
        self.choose('file.engine', NOVA2)
        self.see(f'file.engine | {NOVA2}', 'Automatic / English & Spanish', 'file.uploadNotice', DESTINATION,
                 'AXButton | Transcribe | file.transcribe', artifact='08-file-approval')
        wait_for(lambda: self.ax('enabled', 'file.transcribe') == 'true', 'Deepgram file route did not become ready')
        self.fixture.check(1)
        self.fixture.arm('nova-2', 'multi', 200, FILE_TEXT, source='file')
        self.press('file.transcribe')
        self.see('file.status', 'Transcribing…')
        wait_for(lambda: len(self.fixture.posts) >= 2, 'No file POST', timeout=10)
        self.fixture.check(2)
        self.fixture.reply.set()
        self.see(f'file.transcript | {FILE_TEXT}', 'Transcription complete.', artifact='09-file-result', timeout=20)
        self.fixture.check(2)
        self.check_history(history)
        require(self.wav.read_bytes() == self.fixture.wav, 'Source WAV changed during file transcription')
        require(not list((self.profile / 'Recovery').glob('*/Take.json')), 'File transcription wrote to Recovery')
        print('PASS explicit file Transcribe sent one Nova-2/multi WAV; source and dictation History unchanged.', flush=True)

    def check_history(self, history):
        require(read_json(self.profile / 'History/History.json') == history, 'Unexpected change to dictation History')

    def provider_failure_and_remove_key(self, history):
        self.press('settings.section.workflows')
        started = self.start_take(2)
        self.fixture.arm('nova-3', LANGUAGE_TAG, 401)
        self.key(KEY_CODE, KEY_FLAGS)
        self.fixture.reply.set()
        self.await_event('saved', started, timeout=20)
        require(any(e.get('title') == 'Recording saved in Recovery' and 'Deepgram didn’t accept the API key' in e.get('message', '')
                    for e in self.events(started)), 'Provider 401 did not show the safe authentication error')
        self.fixture.check(3)
        metadata, = list((self.profile / 'Recovery').glob('*/Take.json'))
        take = read_json(metadata)
        require(take['routeName'] == NOVA3 and metadata.with_name('Recording.wav').read_bytes() == self.fixture.wav,
                'Failed dictation not retained as the original WAV and route')
        self.check_history(history)
        self.press('settings.section.recovery')
        take_id = take['id'].upper()
        retry = f'recovery.retry.{take_id}'
        engine = f'recovery.rowEngine.{take_id}'
        self.see('recovery.entries', retry, NOVA3, artifact='10-recovery')
        self.choose(engine, NOVA2)
        self.see(f'Retry with: {NOVA2} | {engine}')
        wait_for(lambda: self.ax('enabled', retry, check=False) == 'true', 'Nova-2 recovery route did not become ready')
        self.press(retry)
        self.see('Send This Recording?', 'recovery.transcribe', DESTINATION, artifact='11-recovery-approval')
        self.fixture.check(3)
        self.fixture.arm('nova-2', LANGUAGE_TAG, 200, RECOVERED_TEXT, source='recovery')
        self.fixture.reply.set()
        self.press('recovery.transcribe')
        self.see('Recording recovered. Find the transcript in History.', artifact='12-recovered', timeout=20)
        self.fixture.check(4)
        require(not metadata.exists() and not metadata.with_name('Recording.wav').exists(),
                'Successful retry did not discard the saved audio')
        recovered = read_json(self.profile / 'History/History.json')
        require(recovered['entries'][1:] == history['entries'] and
                (recovered['entries'][0]['engine'], recovered['entries'][0]['text']) == (NOVA2, RECOVERED_TEXT),
                'Retry did not add exactly one correctly labeled History entry')

        self.press('settings.section.plugins')
        self.see('Installed Plugins', self.detail)
        self.press(self.detail)
        self.see('deepgram.keySaved', 'Remove API Key…')
        self.press('Remove API Key…')
        self.see('Remove the Deepgram API key?', 'Remove API Key')
        self.press('Remove API Key')
        self.see('deepgram.addKey', 'API key removed.', artifact='13-key-removed')
        require(not self.connection().get('tokenReference') and not any(self.keychain('find', ref) for ref in self.refs),
                'Removing the Deepgram key left the reference or Keychain item')
        require(self.workflow()['primaryPermission']['destination'] == DESTINATION and self.workflow()['primary']['model'] == 'nova-3',
                'Removing the key unexpectedly changed the workflow route or approval')
        self.press('settings.section.workflows')
        self.see('Dictation shortcuts', NOVA3)
        self.foreground()
        started = time.time()
        self.key(KEY_CODE, KEY_FLAGS)
        self.await_event('setupRequired', started)
        require(not self.event('recording', started), 'Recording started without a Deepgram key')
        self.fixture.check(4)
        self.check_history(recovered)
        require(all(self.fixture.key not in p.read_text() for p in self.evidence.glob('*.json')),
                'DEBUG evidence contained the plaintext key')
        print('PASS 401 saved one take without auto-retry; approved Nova-2 retry recovered it; key removal blocked recording.', flush=True)

    def exercise(self):
        with self.fixture.serve(), self.isolated_profile():
            try:
                self.launch()
                self.install_and_configure()
                history = self.dictation()
                self.transcribe_file(history)
                self.provider_failure_and_remove_key(history)
            except BaseException:
                if self.owns_process():
                    try:
                        (self.out / 'failure.ax').write_text(self.redact(self.tree()) + '\n')
                    except (AssertionError, OSError, subprocess.SubprocessError):
                        pass  # Keep the original failure if AX is also unavailable.
                raise
            finally:
                self.fixture.reply.set()
                self.stop()
                self.clean_tokens()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('stage', type=Path, nargs='?', default=Path.cwd())
    parser.add_argument('--worker', type=Path, help='Signed QA worker path (relative paths are under stage)')
    args = parser.parse_args()
    require(os.environ.get('EXACTWHISPER_DESKTOP_QA') == '1', 'Set EXACTWHISPER_DESKTOP_QA=1 only in the isolated guest')
    require(sys.platform == 'darwin' and os.getuid() != 0 and os.stat('/dev/console').st_uid == os.getuid(),
            'Run as the logged-in macOS guest desktop user, not root')
    stage = args.stage.resolve(strict=True)
    qa_profile = Path.home() / 'Library/Application Support' / QA_ID
    require(stage != qa_profile and qa_profile not in stage.parents, 'Stage fixtures outside the QA profile')
    require(pwd.getpwuid(os.getuid()).pw_dir == str(Path.home()), 'HOME does not match the logged-in guest account')
    app = stage / 'ExactWhisper QA.app'
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    require(info.get('CFBundleIdentifier') == QA_ID and info.get('CFBundleDisplayName') == app.stem,
            'Refusing to launch anything other than ExactWhisper QA')
    executable = app / 'Contents/MacOS' / info['CFBundleExecutable']
    require(executable.resolve(strict=True).parent == (app / 'Contents/MacOS').resolve(), 'Invalid bundle executable')
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
    code = (executable, *executable.parent.glob('*.debug.dylib'))
    require(any(b'EXACTWHISPER_QA_CATALOG_PORT' in path.read_bytes() for path in code),
            'Use a Debug QA build with the catalog override')
    worker = stage / (args.worker or (ASSET if (stage / ASSET).is_file() else 'worker'))
    run('/usr/bin/codesign', '--verify', '--strict', '-R', f'=identifier "{QA_ID.removesuffix(".qa")}.plugin.{PLUGIN_ID}"', worker)
    binary = worker.read_bytes()
    require(LOOPBACK.encode() in binary and DESTINATION.encode() in binary,
            'Worker must use hardwired QA transport and still require the production wire destination')
    wav = (stage / 'fixture.wav').read_bytes()
    require(is_wav(wav) and len(wav) <= WAV_LIMIT, 'Stage a short synthetic fixture.wav')
    catalog = catalog_for(read_json(stage / 'source.json'), binary)
    out = Path(tempfile.mkdtemp(prefix='deepgram-smoke-', dir=stage))
    print(f'QA artifacts: {out}', flush=True)
    (out / 'catalog.json').write_bytes(catalog)
    key = f'fictional-deepgram-qa-{uuid.uuid4().hex}'
    fixture = Fixture(out, catalog, binary, wav, key)
    smoke = Smoke(stage, app, executable, out, fixture)
    require(smoke.ax('trusted', target=False) == 'true', 'Grant NativeQA Accessibility in the guest before running')
    smoke.exercise()
    print('PASS restored QA profile and preferences, no synthetic key left in Keychain.', flush=True)


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main()
    except (AssertionError, OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'Deepgram QA failed: {error}')
