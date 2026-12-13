#!/usr/bin/env python3
"""Signed native Plugins detail QA. Run from the repo in a clean .qa profile.

Uses only loopback fixtures and local files. The parent owns builds, profile
backup/restore, and non-loopback egress policy. By default the parent’s visual
check runs while Cohere's Discover detail is open; use --skip-visuals to omit it.
"""
import argparse
from contextlib import contextmanager
from dataclasses import dataclass, field
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import threading
import time

import engine_settings_checks as engine
import session_checks as qa
from settings_helpers import plugin_title

COHERE = '61d6bab4-98bc-406a-b0fe-698df6d58419'
FIXED = '4a4f28f0-680c-4248-9238-a8a9aaad941d'
COMPATIBLE = '156b8506-fd90-481b-ad38-49d1eb6b2890'
CATALOG = '/catalog.json'
BACK = 'plugins.detail.back'
TITLE = 'plugins.detail.title'
DISCOVER = 'plugins.tab.discover'
INSTALLED = 'plugins.tab.installed'
CHUNK = 256 * 1024


def read_json(path):
    return json.loads(path.read_bytes())


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def check_bytes(path, metadata):
    assert path.stat().st_size == metadata['bytes'], f'Wrong size: {path}'
    assert digest(path) == metadata['sha256'], f'Wrong SHA-256: {path}'


@dataclass(frozen=True)
class Release:
    entry: dict
    file: Path
    route: str

    @property
    def name(self):
        return plugin_title(self.entry)

    @property
    def uuid(self):
        return self.entry['id'].upper()


def fixtures(app, model):
    releases = []
    for folder, identifier in ((qa.ROOT / 'build/cohere-local/signed-qa', COHERE),
                               (qa.QA / 'catalog', FIXED), (qa.QA / 'official-catalog', COMPATIBLE)):
        feed = read_json(folder / 'qa-catalog.json')
        entry, = [entry for entry in feed['plugins'] if entry['id'] == identifier]
        version = entry['version']
        name = f'{identifier}-{version}-arm64'
        file = folder / name
        check_bytes(file, entry)
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(file)], check=True)
        releases.append(Release(entry, file, f'/releases/download/plugin-{identifier}-v{version}/{name}'))
    definition = 'cohere-model-files.json'
    source = qa.ROOT / 'PluginRegistry/plugins/cohere-local' / definition
    pin, = read_json(source)
    packaged = read_json(app / 'Contents/Resources' / definition)
    assert packaged == [pin], 'Signed QA app uses a different model pin'
    check_bytes(model, pin)
    return releases, pin


@dataclass
class Transfer:
    route: str
    mode: str
    size: int
    sent: int = 0
    tail: threading.Event = field(default_factory=threading.Event)
    done: threading.Event = field(default_factory=threading.Event)
    disconnected: bool = False


class Fixture(ThreadingHTTPServer):
    def __init__(self, releases, model, pin):
        super().__init__(('127.0.0.1', 0), Handler)
        self.catalog = json.dumps({'schemaVersion': 1, 'plugins': [r.entry for r in releases]}).encode()
        self.model_route = f'/models/{COHERE}/{Path(pin["path"]).stem}/{pin["path"]}'
        self.files = {**{r.route: r.file for r in releases}, self.model_route: model}
        self.modes = {releases[0].route: 'paced', releases[1].route: 'corrupt', self.model_route: 'cancel'}
        self.online = False
        self.requests = []
        self.transfers = []

    def transfer(self, route, number):
        def find():
            items = [t for t in self.transfers if t.route == route]
            return items[number - 1] if len(items) >= number else None
        return qa.wait(find, f'No request #{number} for {route}')

    def count(self, route):
        return sum(t.route == route for t in self.transfers)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *unused):
        pass

    def do_POST(self):
        self.server.requests.append(('POST', self.path))
        self.send_error(503)

    def do_GET(self):
        self.server.requests.append(('GET', self.path))
        if not self.server.online:
            self.send_error(503)
            return
        if self.path == CATALOG:
            data = self.server.catalog
            self.send_response(200)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        source = self.server.files.get(self.path)
        if source is None:
            self.send_error(404)
            return
        mode = self.server.modes.get(self.path, 'valid')
        transfer = Transfer(self.path, mode, source.stat().st_size)
        self.server.transfers.append(transfer)
        self.connection.settimeout(8)
        try:
            self.send_response(200)
            self.send_header('Content-Length', str(transfer.size))
            self.end_headers()
            with source.open('rb') as stream:
                size = 64 * 1024 if mode == 'paced' else CHUNK
                while block := stream.read(size):
                    if transfer.sent == 0 and mode == 'corrupt':
                        block = bytes([block[0] ^ 1]) + block[1:]
                    if transfer.size - transfer.sent <= 2 * 1024 * 1024:
                        transfer.tail.set()
                    self.wfile.write(block)
                    transfer.sent += len(block)
                    if mode in ('paced', 'cancel'):
                        time.sleep(.07)
        except (BrokenPipeError, ConnectionResetError):
            transfer.disconnected = True
        finally:
            transfer.done.set()


def ax_line(page, identifier):
    return next((line.strip() for line in page.splitlines()
                 if identifier.casefold() in (field.strip().casefold() for field in line.split(' | ')[1:])), '')


def contains(page, marker):
    if re.fullmatch(r'[a-z]+(?:\.[a-z0-9_-]+)+', marker, re.I):
        return bool(ax_line(page, marker))
    return marker.casefold() in page.casefold()


def see(*markers, absent=(), timeout=10):
    def match():
        page = engine.tree()
        return page if all(contains(page, m) for m in markers) and not any(contains(page, m) for m in absent) else None
    try:
        return qa.wait(match, f'Expected {markers}; not {absent}', timeout)
    except AssertionError as error:
        raise AssertionError(f'{error}\n{engine.tree()}') from error


def press(label, *, click=False):
    see(label)
    if not click:
        try:
            engine.press(label)
            return
        except subprocess.CalledProcessError:
            pass
    qa.activate(qa.ID)
    qa.tool('click', qa.ID, label)


def fill(identifier, value):
    see(identifier)
    qa.activate(qa.ID)
    if identifier == 'catalog.search':
        qa.tool('focus', qa.ID, identifier)
    else:
        qa.tool('click', qa.ID, identifier)
    qa.wait(lambda: identifier in qa.tool('focused', qa.ID, check=False),
            f'Could not focus {identifier}')
    # Use real keystrokes so SwiftUI updates the binding, not just the AX value.
    qa.tool('key', 0, 1048576, 60)  # Command-A
    qa.tool('key', 51, 0, 60)
    if value:
        qa.tool('type', value)
        time.sleep(.15)
        if qa.tool('state', qa.ID, identifier, check=False) != value:
            # System Events also delivers real keyboard input if the virtual Unicode event is dropped.
            subprocess.run(['osascript', '-e', f'tell application "System Events" to keystroke {json.dumps(value)}'], check=True)
    try:
        qa.wait(lambda: qa.tool('state', qa.ID, identifier, check=False) == value,
                f'Text did not commit in {identifier}')
    except AssertionError as error:
        raise AssertionError(f'{error}: {qa.tool("focused", qa.ID, check=False)}; frontmost={qa.tool("front")}') from error


def proof(out, name, page):
    (out / f'{name}.ax.txt').write_text(page + '\n')


def progress(out, name, *, different=None, model=None):
    prefix = f'plugin.{name}.{model}' if model else f'plugin.{name}'
    bytes_id = f'{prefix}.bytes'
    progress_id = f'{prefix}.progress'

    def measured():
        page = engine.tree()
        line = ax_line(page, bytes_id)
        if not line or line == different or not ax_line(page, progress_id):
            return None
        if not all(word in line for word in (' of ', ' left')):
            return None
        return line, page

    sample, page = qa.wait(measured, f'No advancing {name} bytes and progress in AX', 12)
    proof(out, f'{name}-{"advanced" if different else "progress"}', page)
    return sample


@contextmanager
def observe_verification(out, name, transfer, kind='model'):
    stop = threading.Event()

    def sample():
        while not stop.is_set() and not transfer.tail.wait(.04):
            pass
        while not stop.is_set():
            page = engine.tree()
            label = 'model' if kind == 'model' else 'plugin'
            if f'Verifying {label}' in page and ax_line(page, f'plugin.{kind}.progress'):
                proof(out, f'{name}-verifying', page)
                return
            stop.wait(.025)

    observer = threading.Thread(target=sample, daemon=True)
    observer.start()
    try:
        yield
    finally:
        stop.set()
        observer.join(timeout=5)
        print(f'{name}: verification AX frame ' + ('captured' if (out / f'{name}-verifying.ax.txt').exists()
                                                     else 'not observed (transient)'), flush=True)


def listing(release):
    return f'catalog.detail.{release.uuid}'


def install_button(release, destination):
    button = f'catalog.install.{release.uuid}'
    see('Audio destination', destination, 'Installing doesn’t approve uploads', button)
    return button


def open_detail(card, name, *markers):
    press(card)
    page = see(TITLE, name, BACK, *markers, absent=(card,))
    assert name in ax_line(page, TITLE), f'Unexpected plugin detail: {ax_line(page, TITLE)}'
    return page


def installed(release):
    return next((c for c in engine.settings()['connections']
                 if c.get('manifest', {}).get('id') == release.entry['id']), None)


def verified_install(release):
    profile = qa.wait(lambda: installed(release), f'{release.name} was not installed', 35)
    assert profile['catalogVersion'] == release.entry['version']
    assert profile['catalogSHA256'] == release.entry['sha256']
    path = Path(profile['manifest']['executable'])
    assert path == qa.FILES / 'Plugins/Catalog' / profile['id'].lower() / 'plugin', path
    check_bytes(path, release.entry)
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(path)], check=True)
    return f'plugins.detail.{profile["id"].upper()}'


def storefront(server, cohere, fixed, compatible, out):
    press('settings.section.plugins')
    see('catalog.retry', 'The plugin catalog is unavailable')
    assert ('GET', CATALOG) in server.requests, 'The app did not use the loopback catalog override'
    server.online = True
    press('catalog.retry')
    see(listing(cohere), listing(fixed), listing(compatible))
    fill('catalog.search', 'nothing-will-match-qa')
    see('No Matching Plugins', absent=(listing(cohere), listing(fixed), listing(compatible)))
    fill('catalog.search', cohere.entry['models'][0])
    see(listing(cohere), absent=(listing(fixed), listing(compatible)))
    press('catalog.location.network', click=True)
    see('No Matching Plugins', absent=(listing(cohere),))
    press('catalog.location.on-device', click=True)
    see(listing(cohere), absent=(listing(fixed), listing(compatible)))
    open_detail(listing(cohere), cohere.name, 'Official', 'On-device', 'Audio destination', 'On this Mac')
    press(BACK)
    see(listing(cohere), 'catalog.search', absent=(TITLE, listing(fixed), listing(compatible)))
    assert qa.tool('state', qa.ID, 'catalog.search') == cohere.entry['models'][0]
    press('catalog.location.network', click=True)
    see('No Matching Plugins')
    press('Clear Search and Filters')
    see(listing(cohere), listing(fixed), listing(compatible))
    open_detail(listing(fixed), fixed.name, 'Community', 'No server declared')
    install = install_button(fixed, 'No server declared')
    assert not server.transfers and not engine.settings()['connections']
    press(install)
    see('plugins.detail.message', 'failed verification', install)
    invalid = server.transfer(fixed.route, 1)
    assert invalid.done.wait(6) and invalid.sent == invalid.size and not installed(fixed)
    assert not list((qa.FILES / 'Plugins/Catalog').glob('*'))
    server.modes[fixed.route] = 'valid'
    press(install)
    verified_install(fixed)
    see('Settings for ' + fixed.name, 'Plugin installed.', absent=(install,))
    assert server.count(fixed.route) == 2
    press(BACK)
    see('Installed Plugins')
    press(DISCOVER, click=True)
    see(listing(cohere), listing(compatible), absent=(listing(fixed),))

    open_detail(listing(cohere), cohere.name)
    press(install_button(cohere, 'On this Mac'))
    first = progress(out, 'package')
    press(BACK)
    see(listing(cohere), 'Installing plugin')
    open_detail(listing(cohere), cohere.name)
    progress(out, 'package', different=first)
    transfer = server.transfer(cohere.route, 1)
    with observe_verification(out, 'cohere-package', transfer, kind='package'):
        card = verified_install(cohere)
    assert server.count(cohere.route) == 1 and not server.count(server.model_route)
    press(BACK)
    see('Installed Plugins', card, absent=(TITLE,))
    press(DISCOVER, click=True)
    see(listing(compatible), absent=(listing(cohere), listing(fixed)))
    press(INSTALLED, click=True)
    see('Installed Plugins', card)
    return card


def check_model(server, release, card, pin, out, visuals, shortcut):
    model = release.entry['models'][0]
    store = qa.FILES / 'Models/Plugins'
    target = store / COHERE / model
    download, cancel = f'model.download.{model}', f'model.cancel.{model}'
    remove = f'officialModel.remove.{model}'
    choice = f'{release.name} · Transcribe 2 Nano'

    def clean():
        assert not target.exists() and not list(store.glob('.staging-*')), 'Model data remained'

    press('settings.section.workflows')
    press(f'shortcut.edit.{shortcut.upper()}')
    # Confirm the menu actually opens, then check its entries before closing it.
    press('workflow.primary')
    menu = see('AXMenuItem | Apple Speech · Extended Languages')
    assert choice not in menu, menu
    qa.tool('key', 53, 0, 60)  # Escape closes the open menu, not the workflow editor.
    press('workflow.moreModels')
    see('Installed Plugins', card, 'workflow.backFromModels')
    press('workflow.backFromModels')
    see('workflow.primary')
    press('Cancel')
    press('settings.section.plugins')
    open_detail(card, release.name, download, 'Download required')
    clean()
    press(download)
    transfer = server.transfer(server.model_route, 1)
    first = progress(out, 'model', model=model)
    press(BACK)
    compact = see('Installed Plugins', card, 'Downloading model', absent=(TITLE, cancel, f'plugin.model.{model}.progress'))
    proof(out, 'installed-compact-progress', compact)
    open_detail(card, release.name, cancel)
    progress(out, 'model', different=first, model=model)
    assert server.count(server.model_route) == 1, 'Reopening reissued the model request'
    press(cancel)
    see(download, 'Download required', absent=(cancel, 'Download failed', 'Ready offline'))
    assert transfer.done.wait(6) and transfer.disconnected and 0 < transfer.sent < transfer.size, transfer
    clean()

    server.modes[server.model_route] = 'corrupt'
    press(download)
    transfer = server.transfer(server.model_route, 2)
    with observe_verification(out, 'corrupt-model', transfer):
        failure = see(download, 'Download failed', 'integrity check', absent=('Ready offline',), timeout=120)
    proof(out, 'model-rejected', failure)
    assert transfer.done.wait(6) and transfer.sent == transfer.size == pin['bytes']
    clean()

    server.modes[server.model_route] = 'valid'
    press(download)
    transfer = server.transfer(server.model_route, 3)
    with observe_verification(out, 'valid-model', transfer):
        ready = see(TITLE, 'Ready offline', remove, absent=(download, cancel), timeout=120)
    proof(out, 'model-ready', ready)
    assert transfer.done.wait(6) and transfer.sent == transfer.size == pin['bytes']
    check_bytes(target / pin['path'], pin)
    if visuals:
        import plugin_detail_visuals

        plugin_detail_visuals.check(out / 'visuals')
        see(TITLE, release.name, 'Ready offline', remove, 'Back to Installed')

    route = {'connectionID': installed(release)['id'], 'model': model}
    press('settings.section.workflows')
    press(f'shortcut.edit.{shortcut.upper()}')
    qa.activate(qa.ID)
    for _ in range(3):
        engine.choose('workflow.primary', choice)
        if qa.tool('state', qa.ID, 'workflow.primary', check=False) == choice:
            break
    assert qa.tool('state', qa.ID, 'workflow.primary', check=False) == choice, engine.tree()
    see('Save Workflow')
    press('Save Workflow')
    see(choice, absent=('workflow.primary',))
    assert engine.settings()['shortcuts'][0]['primary'] == route
    server.online = False
    qa.stop()
    launch(server)
    press('settings.section.plugins')
    see('catalog.retry', 'The plugin catalog is unavailable')
    press(INSTALLED, click=True)
    open_detail(card, release.name, 'Ready offline', remove)
    baseline = list(server.requests)
    document = qa.open_disposable_document()
    try:
        start = qa.key(18, hold=420)
        qa.event('recording', start)
        qa.key(18, hold=110)
        result = qa.wait(lambda: next((e for e in qa.events(start) if e['event'] == 'result'), None),
                         'No offline result from Cohere', 65)
        assert release.name in result['route'] and re.search(r'dictation works without an internet connection',
                                                            result['text'], re.I), result
        assert server.requests == baseline, 'Offline dictation made a fixture request'
        qa.no_working_wav()
    finally:
        qa.tool('close', qa.TEXT, document.name, check=False)
        document.unlink(missing_ok=True)
    qa.activate(qa.ID)
    press('settings.section.plugins')
    see(TITLE, release.name, 'Ready offline', remove)
    press(remove)
    warning = see('Remove model download?', 'Workflows keep their model choice', 'officialModel.confirmRemove')
    proof(out, 'model-removal', warning)
    press('officialModel.confirmRemove')
    see(download, 'Download required', absent=(remove, 'Ready offline', 'officialModel.confirmRemove'))
    clean()
    assert installed(release) and engine.settings()['shortcuts'][0]['primary'] == route
    press('settings.section.workflows')
    see('Download required', choice)
    press(f'shortcut.edit.{shortcut.upper()}')
    see(f'{choice} (Download needed)', f'model.download.{model}')
    press('Cancel')
    assert engine.settings()['shortcuts'][0]['primary'] == route
    assert server.count(server.model_route) == 3
    print('Cohere: reopened the same transfer, cancelled it, rejected same-size corruption, '
          'relaunched offline and transcribed, then removed only the model.', flush=True)


def check_connector(server, release, out, shortcut):
    server.online = True
    before = engine.settings()['shortcuts']
    start = time.time()
    press('settings.section.plugins')
    press(BACK)
    see('Installed Plugins', DISCOVER)
    press(DISCOVER, click=True)
    # The current process saw an unavailable catalog on its offline relaunch.
    if contains(engine.tree(), 'catalog.retry'):
        press('catalog.retry')
    open_detail(listing(release), release.name, 'Configurable server')
    install = install_button(release, 'Transcription server you configure')
    press(install)
    card = verified_install(release)
    see('connector.add', absent=(install,))
    press(BACK)
    see('Installed Plugins', card)
    open_detail(card, release.name, 'connector.add')
    model = 'qa-overlap-model'
    profiles = [('Fixture One', f'http://127.0.0.1:{server.server_port}/one'),
                ('Fixture Two', f'http://127.0.0.1:{server.server_port}/two')]
    for name, endpoint in profiles:
        press('connector.add')
        see('Add OpenAI Compatible Connection', 'connector.save')
        for identifier, value in (('name', name), ('endpoint', endpoint), ('models', model)):
            fill(f'connector.{identifier}', value)
        press('connector.save')
        see(name, 'connector.add', absent=('connector.save',))
    proof(out, 'connector-detail', see(TITLE, release.name, *(name for name, _ in profiles)))
    connections = [c for c in engine.settings()['connections'] if c['kind'] == 'connector']
    assert len(connections) == len({c['id'] for c in connections}) == 2
    assert {(c['name'], c['endpoint']) for c in connections} == set(profiles)
    assert all(c['connectorModels'] == [model] and not c.get('tokenReference') for c in connections)
    press('settings.section.workflows')
    press(f'shortcut.edit.{shortcut.upper()}')
    for name, endpoint in profiles:
        engine.choose('workflow.primary', f'{name} · {model}')
        see(endpoint, 'workflow.uploadNotice', 'Save Workflow', absent=tuple(url for _, url in profiles if url != endpoint))
    press('Cancel')
    see('Dictation shortcuts', absent=('workflow.primary',))
    assert engine.settings()['shortcuts'] == before
    assert server.count(release.route) == 1 and not any(method == 'POST' for method, _ in server.requests)
    assert not any(e['event'] in ('recording', 'result', 'saved') for e in qa.events(start))
    print('OpenAI Compatible: overlapping model IDs stayed separate; no audio or workflow changes.', flush=True)


def launch(server):
    port = server.server_port
    subprocess.run(['open', '--env', f'EXACTWHISPER_QA_CATALOG_PORT={port}',
                    '--env', f'EXACTWHISPER_QA_MODEL_ASSET_PORT={port}',
                    '--env', f'EXACTWHISPER_QA_WAV={qa.VOICE}',
                    '--env', f'EXACTWHISPER_QA_EVIDENCE={qa.EVIDENCE}', str(qa.APP)], check=True)
    engine.wait_for_launch()
    qa.activate(qa.ID)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, default=qa.ROOT / 'build/DetailQA/Build/Products/Debug/ExactWhisper QA.app')
    parser.add_argument('--wav', type=Path, default=qa.ROOT / 'build/parakeet/qa.wav')
    parser.add_argument('--model', type=Path, default=qa.ROOT / 'build/cohere-local/cohere-transcribe-2-nano-q8_0.gguf')
    parser.add_argument('--evidence', type=Path, default=qa.QA / 'plugin-detail')
    parser.add_argument('--skip-visuals', action='store_true', help='Skip the screenshot and keyboard checks')
    args = parser.parse_args()
    qa.APP = args.app.resolve(strict=True)
    qa.VOICE = args.wav.resolve(strict=True)
    model = args.model.resolve(strict=True)
    plist = plistlib.loads((qa.APP / 'Contents/Info.plist').read_bytes())
    assert plist['CFBundleIdentifier'] == qa.ID, 'Refusing to run against a non-QA app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(qa.APP)], check=True)
    releases, pin = fixtures(qa.APP, model)
    assert not qa.running(), 'Stop the QA app before starting'
    assert not engine.PATH.exists(), 'Isolate the QA Settings.json before starting'
    for path in ('Plugins', 'Models/Plugins', 'Recovery', 'Working'):
        assert not any((qa.FILES / path).glob('*')), f'Isolate QA {path} before starting'
    args.evidence.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix='run-', dir=args.evidence.resolve()))
    qa.EVIDENCE = out / 'events'
    qa.EVIDENCE.mkdir()
    print(f'Evidence: {out}', flush=True)
    profile = engine.fixture(('--no-auto-paste',))
    profile['connections'] = []
    profile['shortcuts'] = profile['shortcuts'][:1]
    profile['shortcuts'][0]['autoPaste'] = False
    shortcut = profile['shortcuts'][0]['id']
    engine.write_settings(profile)
    cohere, fixed, compatible = releases
    with Fixture(releases, model, pin) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            launch(server)
            since = time.time()
            card = storefront(server, cohere, fixed, compatible, out)
            assert engine.settings()['shortcuts'][0]['primary'] == profile['shortcuts'][0]['primary']
            assert not any(e['event'] == 'recording' for e in qa.events(since))
            print('Discover: search/filter/back, review, signed retry, and measured package progress passed.', flush=True)
            check_model(server, cohere, card, pin, out, not args.skip_visuals, shortcut)
            check_connector(server, compatible, out, shortcut)
            assert all(method == 'GET' and path in {CATALOG, *server.files} for method, path in server.requests)
        except BaseException:
            proof(out, 'failure', engine.tree())
            raise
        finally:
            try:
                qa.stop()
            finally:
                server.shutdown()
                worker.join()
                (out / 'requests.json').write_text(json.dumps(server.requests, indent=2) + '\n')
                transfers = [{'route': t.route, 'mode': t.mode, 'expected': t.size, 'sent': t.sent,
                              'disconnected': t.disconnected} for t in server.transfers]
                (out / 'transfers.json').write_text(json.dumps(transfers, indent=2) + '\n')


if __name__ == '__main__':
    main()
