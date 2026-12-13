#!/usr/bin/env python3
"""Exercise signed local releases and real reviewed weights in the isolated QA app.

Usage: clean QA profile (including Models); supply --plugin PACKAGE_DIR=MODEL_DIRECTORY
for each release. For a multi-model package, the directory must contain every listed model's files.
The HTTP fixture only serves the exact pinned model data from disk.
"""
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
from settings_helpers import plugin_title

OUT = qa.QA / 'official-catalog'
DEFINITIONS = {
    'parakeet-tdt-0.6b-v3': ('parakeet/model-files.json', 'TDT v3'),
    'cohere-transcribe-2-nano-q8_0': ('cohere-local/cohere-model-files.json', 'Transcribe 2 Nano'),
    'cohere-transcribe-2-q5_k': ('cohere-local/cohere-transcribe-2-model-files.json', 'Transcribe 2'),
}


def take(code=18):
    qa.activate(qa.TEXT)
    start = qa.key(code, hold=420)
    qa.event('recording', start)
    qa.key(code, hold=110)
    return qa.wait(lambda: next((event for event in qa.events(start) if event['event'] == 'result'), None),
                   'No dictation result', timeout=65)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--plugin', action='append', required=True)
    parser.add_argument('--wav', type=Path, required=True)
    parser.add_argument('--app', type=Path, default=qa.APP)
    parser.add_argument('--transcript', required=True, help='Case-insensitive regexp expected in each real take')
    args = parser.parse_args()
    qa.APP = args.app.resolve()
    entries = []
    payloads = {}
    assets = {}
    for spec in args.plugin:
        package, weights = map(Path, spec.split('=', 1))
        entry, = json.loads((package / 'qa-catalog.json').read_bytes())['plugins']
        entries.append(entry)
        identifier, version = entry['id'], entry['version']
        name = f'{identifier}-{version}-arm64'
        payloads[f'/releases/download/plugin-{identifier}-v{version}/{name}'] = package / name
        for model in entry['models']:
            definition, _ = DEFINITIONS[model]
            for asset in json.loads((qa.ROOT / 'PluginRegistry/plugins' / definition).read_bytes()):
                path = weights / asset['path']
                assert path.stat().st_size == asset['bytes'], path
                assets[f'/models/{identifier}/{model}/{asset["path"]}'] = path

    flags = {'model': 'slow', 'catalog': True}
    transfers = []
    downloads = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *unused):
            pass

        def do_GET(self):
            if self.path == '/catalog.json' and flags['catalog']:
                data = json.dumps({'schemaVersion': 1, 'plugins': entries}).encode()
                self.send_response(200)
                self.send_header('Content-Length', len(data))
                self.end_headers()
                self.wfile.write(data)
                return
            source = payloads.get(self.path) or assets.get(self.path)
            if source is None:
                self.send_error(503)
                return
            is_model = self.path in assets
            state = flags['model'] if is_model else 'valid'
            (transfers if is_model else downloads).append(self.path)
            self.send_response(200)
            self.send_header('Content-Length', source.stat().st_size)
            self.end_headers()
            try:
                with source.open('rb') as handle:
                    first = True
                    while chunk := handle.read(524288):
                        if first and state == 'corrupt':
                            chunk = bytes([chunk[0] ^ 1]) + chunk[1:]
                        first = False
                        self.wfile.write(chunk)
                        if state == 'slow':
                            time.sleep(.3)
            except (BrokenPipeError, ConnectionResetError):
                pass

    saved = engine.fixture()
    saved['connections'] = []
    saved['shortcuts'][1]['primary'] = saved['shortcuts'][0]['primary']
    untouched = saved['shortcuts'][1].copy()
    engine.write_settings(saved)
    qa.EVIDENCE = OUT / 'local-model-events'
    qa.EVIDENCE.mkdir(parents=True, exist_ok=True)
    document = qa.open_disposable_document()
    managed = qa.FILES / 'Models/Plugins'
    with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            subprocess.run(['open', '--env', f'EXACTWHISPER_QA_CATALOG_PORT={server.server_port}',
                            '--env', f'EXACTWHISPER_QA_MODEL_ASSET_PORT={server.server_port}',
                            '--env', f'EXACTWHISPER_QA_EVIDENCE={qa.EVIDENCE}',
                            '--env', f'EXACTWHISPER_QA_WAV={args.wav.resolve()}', str(qa.APP)], check=True)
            engine.wait_for_launch()
            engine.press('settings.section.plugins')
            for index, entry in enumerate(entries):
                identifier = entry['id']
                model, *alternatives = entry['models']
                model_name = DEFINITIONS[model][1]
                name = plugin_title(entry)
                if index:
                    qa.tool('click', qa.ID, 'plugins.tab.discover')
                detail = f'catalog.detail.{identifier.upper()}'

                def discover_state():
                    page = engine.tree()
                    return page if detail in page or 'catalog.retry' in page else None

                if 'catalog.retry' in qa.wait(discover_state, f'{name}: catalog did not load'):
                    engine.press('catalog.retry')
                store = engine.see(detail, name, 'Official', 'On-device')
                (OUT / 'local-discover.ax.txt').write_text(store)
                install = f'catalog.install.{identifier.upper()}'
                before = len(downloads), len(transfers)
                engine.press(detail)
                engine.see('plugins.detail.title', install, 'Audio destination', 'On this Mac')
                assert before == (len(downloads), len(transfers))
                engine.press(install)
                action = f'model.download.{model}'
                engine.see('plugins.detail.title', 'Download Model', action)
                assert len(downloads) == before[0] + 1 and len(transfers) == before[1]
                engine.press('plugins.detail.back')
                installed = next(c for c in engine.settings()['connections'] if c['manifest']['id'] == identifier)
                installed_detail = f"plugins.detail.{installed['id'].upper()}"
                engine.see('Installed Plugins', installed_detail)
                engine.press(installed_detail)
                engine.see('plugins.detail.title', 'Download Model', action)
                if index == 0:
                    engine.press(action)
                    engine.see(f'model.cancel.{model}')
                    engine.press(f'model.cancel.{model}')
                    engine.see(action)
                    assert not (managed / identifier / model).exists()
                    flags['model'] = 'corrupt'
                    engine.press(action)
                    qa.wait(lambda: 'integrity check' in engine.tree(), 'Corrupt model was not rejected', timeout=70)
                    engine.see('Retry Download', action)
                    assert not (managed / identifier / model).exists()
                    print('Install did not download models. Cancel and same-size model corruption left nothing ready.', flush=True)
                flags['model'] = 'valid'
                engine.press(action)
                ready = qa.wait(lambda: page if 'Ready offline' in (page := engine.tree()) else None,
                                'Verified model did not become ready', timeout=120)
                assert 'Automatic' not in ready, ready
                assert (managed / identifier / model).is_dir()
                for other in alternatives:
                    engine.press(f'model.download.{other}')
                    qa.wait(lambda: f'officialModel.remove.{other}' in engine.tree(),
                            f'{other} did not become ready', timeout=180)
                    assert (managed / identifier / other).is_dir()
                engine.press('plugins.detail.back')
                engine.see('Installed Plugins', installed_detail)
                engine.press('settings.section.workflows')
                engine.press('Edit Apple QA')
                engine.choose('workflow.primary', f'{name} · {model_name}')
                engine.see('Save Workflow')
                qa.activate(qa.ID)
                try:
                    engine.press('Save Workflow')
                except subprocess.CalledProcessError:
                    qa.tool('click', qa.ID, 'Save Workflow')
                engine.see(f'{name} · {model_name}')
                if alternatives:
                    other = alternatives[0]
                    engine.press('Edit Fixed QA')
                    engine.choose('workflow.primary', f'{name} · {DEFINITIONS[other][1]}')
                    engine.press('Save Workflow')
                    assert engine.settings()['shortcuts'][1]['primary']['model'] == other
                count = len(transfers), len(downloads)
                flags['catalog'] = False
                result = take()
                assert name in result['route'] and re.search(args.transcript, result['text'], re.I), result
                if alternatives:
                    sibling = take(19)
                    assert sibling['route'] == f'{name} · {DEFINITIONS[alternatives[0]][1]}' and re.search(args.transcript, sibling['text'], re.I), sibling
                assert (len(transfers), len(downloads)) == count
                if result['inserted']:
                    assert re.search(args.transcript, qa.text(), re.I), qa.text()
                else:
                    # A focus change during inference can intentionally prevent insertion.
                    # The controller's exact result and route still prove local transcription.
                    print('The app retained the result because the insertion target was no longer safe.', flush=True)
                print(f'{name} transcribed real speech without any catalog or model requests: {result["text"]}', flush=True)
                qa.activate(qa.ID)
                engine.press('settings.section.plugins')
                engine.see('Installed Plugins', installed_detail)
                engine.press(installed_detail)
                engine.see('plugins.detail.title', f'officialModel.remove.{model}')
                engine.press(f'officialModel.remove.{model}')
                engine.see('Workflows keep their model choice', 'Apple QA')
                engine.press('officialModel.confirmRemove')
                engine.see('Download Model', action)
                engine.press('plugins.detail.back')
                engine.see('Installed Plugins', installed_detail)
                assert not (managed / identifier / model).exists()
                assert all((managed / identifier / other).is_dir() for other in alternatives)
                assert engine.settings()['shortcuts'][0]['primary']['connectionID'] == installed['id']
                assert not list(managed.glob('.staging-*'))
                if alternatives:
                    sibling = take(19)
                    assert sibling['route'] == f'{name} · {DEFINITIONS[alternatives[0]][1]}' and re.search(args.transcript, sibling['text'], re.I), sibling
                    assert (len(transfers), len(downloads)) == count
                    qa.activate(qa.ID)
                flags['catalog'] = True
            if not any(len(entry['models']) > 1 for entry in entries):
                assert engine.settings()['shortcuts'][1] == untouched
            assert len(downloads) == len(entries)
            print('Removed each selected download without changing its workflow or breaking a sibling model.', flush=True)
        except BaseException:
            (OUT / 'local-failure.ax.txt').write_text(engine.tree())
            raise
        finally:
            qa.stop()
            qa.tool('close', qa.TEXT, document.name, check=False)
            document.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
