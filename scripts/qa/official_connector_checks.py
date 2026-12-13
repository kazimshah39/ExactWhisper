#!/usr/bin/env python3
"""Signed QA connector lifecycle against fictional loopback endpoints only."""
import argparse
import json
import re
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import engine_settings_checks as engine
import session_checks as qa
from local_plugin_checks import take

ID = '156b8506-fd90-481b-ad38-49d1eb6b2890'
OUT = qa.QA / 'official-catalog'
KEY = 'fictional-catalog-qa-key'


def set_field(ax, value):
    # AX value changes don't always reach SwiftUI bindings. A real edit at the end commits them.
    qa.activate(qa.ID)
    qa.tool('set', qa.ID, ax, value + ' ')
    qa.tool('click', qa.ID, ax)
    qa.tool('focus', qa.ID, ax)
    subprocess.run([str(qa.QA / 'native'), 'key', '125', '1048576', '60'], check=True)  # Command-Down: end of text
    subprocess.run([str(qa.QA / 'native'), 'key', '51', '0', '60'], check=True)   # Delete


def press(ax):
    try:
        engine.press(ax)
    except subprocess.CalledProcessError:
        qa.activate(qa.ID)
        qa.tool('click', qa.ID, ax)


def approve():
    engine.see('workflow.uploadNotice', 'Save Workflow')
    press('workflow.save')


def launch(port):
    subprocess.run(['open', '--env', f'EXACTWHISPER_QA_CATALOG_PORT={port}',
                    '--env', f'EXACTWHISPER_QA_WAV={qa.VOICE}', '--env', f'EXACTWHISPER_QA_EVIDENCE={qa.EVIDENCE}', str(qa.APP)], check=True)
    engine.wait_for_launch()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, default=qa.APP)
    args = parser.parse_args()
    qa.APP = args.app.resolve()
    qa.EVIDENCE = OUT / 'connector-events'
    qa.EVIDENCE.mkdir(parents=True, exist_ok=True)
    entry, = json.loads((OUT / 'qa-catalog.json').read_bytes())['plugins']
    name = f"{ID}-{entry['version']}-arm64"
    artifact = OUT / name
    data = artifact.read_bytes()
    catalog = (OUT / 'qa-catalog.json').read_bytes()
    asset = f"/releases/download/plugin-{ID}-v{entry['version']}/{name}"
    requests = []
    get = []
    state = {'available': False}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *unused):
            pass

        def send(self, body):
            self.send_response(200)
            self.send_header('Content-Length', len(body))
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            get.append(self.path)
            if state['available'] and self.path == '/catalog.json':
                self.send(catalog)
            elif state['available'] and self.path == asset:
                self.send(data)
            else:
                self.send_error(503)

        def do_POST(self):
            body = self.rfile.read(int(self.headers['Content-Length']))
            model = re.search(rb'name="model"\r\n\r\n([^\r]+)', body).group(1).decode()
            auth_ok = self.headers.get('Authorization') == f'Bearer {KEY}'
            requests.append((self.path, model, auth_ok))
            assert b'RIFF' in body and b'filename="dictation.wav"' in body
            self.send(json.dumps({'text': f'Fixture heard {model}.'}).encode())

    document = qa.open_disposable_document()
    token_ids = set()
    with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        endpoint = f'http://127.0.0.1:{server.server_port}/v1/audio/transcriptions'
        try:
            saved = engine.fixture(['--primary-endpoint', endpoint, '--backup', 'api', '--backup-endpoint', endpoint])
            legacy, = [e for e in saved['connections'] if e['kind'] == 'api' and e['name'] == 'Primary QA API']
            route = saved['shortcuts'][1]['primary']
            saved['shortcuts'][0]['backup'] = route
            saved['shortcuts'][0]['backupPermission'] = {'route': route, 'destination': endpoint}
            engine.write_settings(saved)
            launch(server.server_port)
            assert 'Fixture heard qa-api.' == take(19)['text']
            qa.activate(qa.ID)
            press('settings.section.plugins')
            engine.see('catalog.retry')
            state['available'] = True
            press('catalog.retry')
            engine.see('OpenAI Compatible', 'Official', 'Configurable server')
            set_field('catalog.search', 'nothing-will-match')
            engine.see('No Matching Plugins')
            set_field('catalog.search', 'gpt-transcribe')
            detail = 'catalog.detail.' + ID.upper()
            engine.see(detail)
            qa.activate(qa.ID)
            qa.tool('click', qa.ID, 'catalog.location.on-device')
            assert detail not in engine.see('No Matching Plugins')
            network = 'catalog.location.network'
            qa.tool('click', qa.ID, network)
            engine.see(detail)
            assert qa.tool('state', qa.ID, network) == '1'
            press(detail)
            install = 'catalog.install.' + ID.upper()
            engine.see('plugins.detail.title', 'OpenAI Compatible', install, 'Transcription server you configure')
            assert asset not in get
            press(install)
            engine.see('plugins.detail.title', 'connector.add')
            installed = next(c for c in engine.settings()['connections'] if c.get('manifest', {}).get('id') == ID)
            installed_detail = 'plugins.detail.' + installed['id'].upper()
            press('plugins.detail.back')
            engine.see('Installed Plugins', installed_detail)
            qa.tool('click', qa.ID, 'plugins.tab.discover')
            assert detail not in engine.see('All Available Plugins Installed')
            assert qa.tool('state', qa.ID, 'catalog.search') == 'gpt-transcribe'
            assert qa.tool('state', qa.ID, network) == '1'
            press('catalog.openInstalled')
            engine.see('Installed Plugins', installed_detail, 'Existing API Connections')
            assert len(requests) == 1
            assert saved['shortcuts'][1]['primary'] == engine.settings()['shortcuts'][1]['primary']
            press('Edit Primary QA API')
            engine.see('legacyConnection.key')
            set_field('legacyConnection.key', KEY)
            press('Save Connection')
            def legacy_token():
                return next((c.get('tokenReference') for c in engine.settings()['connections'] if c['id'] == legacy['id']), None)
            existing_key = qa.wait(legacy_token, 'Legacy Keychain reference was not saved')
            token_ids.add(existing_key)
            press(installed_detail)
            engine.see('plugins.detail.title', 'connector.add')
            press('connector.move.' + legacy['id'].upper())
            engine.see('Move Connection')
            press('Move Connection')
            qa.wait(lambda: any(c['kind'] == 'connector' and c['id'].lower() == legacy['id'].lower() for c in engine.settings()['connections']), 'Connection was not moved')
            moved = engine.settings()
            assert moved['shortcuts'][1]['primary'] == saved['shortcuts'][1]['primary']
            assert moved['shortcuts'][1]['primaryPermission'] == saved['shortcuts'][1]['primaryPermission']
            assert moved['shortcuts'][0]['backupPermission'] == saved['shortcuts'][0]['backupPermission']
            assert legacy_token() == existing_key
            assert take(19)['text'] == 'Fixture heard qa-api.'
            assert requests[-1] == ('/v1/audio/transcriptions', 'qa-api', True)
            qa.activate(qa.ID)
            print('Offline retry, search/filter, verified install and migration preserving primary and backup consent and Keychain reference passed.', flush=True)

            press('connector.edit.' + legacy['id'].upper())
            engine.see('connector.models', 'connector.key')
            set_field('connector.models', 'qa-api\nqa-second')
            press('connector.save')
            qa.wait(lambda: any(c.get('connectorModels') == ['qa-api', 'qa-second'] for c in engine.settings()['connections']), 'Models not saved')
            profile = next(c for c in engine.settings()['connections'] if c['kind'] == 'connector')
            token_ids.add(profile['tokenReference'])
            assert profile['connectorModels'] == ['qa-api', 'qa-second'], profile['connectorModels']
            assert KEY not in engine.PATH.read_text()
            press('connector.add')
            engine.see('connector.models')
            set_field('connector.name', 'Second Fixture')
            set_field('connector.endpoint', endpoint + '-second')
            set_field('connector.models', 'qa-api')
            press('connector.save')
            engine.see('Second Fixture')
            press('plugins.remove.' + installed['id'].upper())
            engine.see('Installed connections: 2', 'Primary QA API', 'Second Fixture', 'plugins.confirmRemove')
            assert qa.tool('enabled', qa.ID, 'plugins.confirmRemove') == 'false'
            press('Cancel')
            press('plugins.detail.back')
            engine.see('Installed Plugins', installed_detail)
            press('settings.section.workflows')
            press('Edit Fixed QA')
            for option in ('Primary QA API · qa-api', 'Second Fixture · qa-api'):
                engine.choose('workflow.primary', option)
            engine.choose('workflow.primary', 'Primary QA API · qa-second')
            approve()
            engine.see('Primary QA API · qa-second')
            assert take(19)['text'] == 'Fixture heard qa-second.'
            assert requests[-1] == ('/v1/audio/transcriptions', 'qa-second', True), requests
            assert qa.text().endswith('Fixture heard qa-second.'), qa.text()
            print('Two named profiles and overlapping model IDs appeared independently; only the selected model and Keychain key went to the fixture.', flush=True)

            qa.activate(qa.ID)
            press('settings.section.plugins')
            engine.see('Installed Plugins', installed_detail)
            press(installed_detail)
            engine.see('plugins.detail.title', 'connector.add')
            press('connector.edit.' + profile['id'].upper())
            engine.see('connector.endpoint')
            set_field('connector.endpoint', endpoint + '-changed')
            press('connector.save')
            qa.wait(lambda: any(c.get('endpoint') == endpoint + '-changed' for c in engine.settings()['connections']), 'Changed endpoint not saved')
            assert not engine.settings()['shortcuts'][1].get('primaryPermission')
            assert not engine.settings()['shortcuts'][0].get('backupPermission')
            updated = next(c for c in engine.settings()['connections'] if c['id'] == profile['id'])
            assert not updated.get('tokenReference')
            press('plugins.detail.back')
            engine.see('Installed Plugins', installed_detail)
            press('settings.section.workflows')
            press('Edit Fixed QA')
            engine.see('This shortcut sends recordings to:')
            approve()
            assert take(19)['text'] == 'Fixture heard qa-second.'
            assert requests[-1] == ('/v1/audio/transcriptions-changed', 'qa-second', False)
            qa.activate(qa.ID)
            press('settings.section.plugins')
            engine.see('Installed Plugins', installed_detail)
            press(installed_detail)
            engine.see('plugins.detail.title', 'connector.add')
            press('connector.edit.' + profile['id'].upper())
            engine.see('connector.models')
            set_field('connector.models', 'qa-api')
            press('connector.save')
            engine.see('Some workflows use a model you’re removing', 'Save and Remove Models')
            press('Cancel')
            assert engine.settings()['shortcuts'][1]['primary']['model'] == 'qa-second'
            changed = len(requests)
            binary = Path(installed['manifest']['executable'])
            binary.chmod(0o700)
            binary.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
            qa.activate(qa.TEXT)
            start = qa.key(19, hold=420)
            qa.event('recording', start)
            qa.key(19, hold=110)
            qa.wait(lambda: any(e['event'] == 'result' or e.get('title', '').startswith(('Recording saved', 'Trying')) for e in qa.events(start)),
                    'Tampered connector produced no outcome', timeout=20)
            time.sleep(2)
            assert all(path != '/v1/audio/transcriptions-changed' for path, *_ in requests[changed:]), requests
            assert all(model != 'qa-second' for _, model, _ in requests[changed:]), requests
            assert all(KEY not in path.read_text() for path in qa.EVIDENCE.glob('*.json'))
            print('Endpoint changes cleared consent and the key; model removal warned and uninstall was blocked; a tampered executable sent nothing.', flush=True)
        except BaseException:
            (OUT / 'connector-failure.ax.txt').write_text(engine.tree())
            raise
        finally:
            qa.stop()
            for token in token_ids:
                subprocess.run(['security', 'delete-generic-password', '-s', qa.ID, '-a', token], capture_output=True, check=False)
            qa.tool('close', qa.TEXT, document.name, check=False)
            document.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
