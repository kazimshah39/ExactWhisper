#!/usr/bin/env python3
"""Test the real HTTPS catalog in an isolated signed app, with fictional audio and API credentials."""
import argparse
import json
import os
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import engine_settings_checks as engine
import session_checks as qa
from local_plugin_checks import DEFINITIONS, take
from official_connector_checks import approve, press, set_field
from settings_helpers import plugin_title


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--wav', type=Path, required=True)
    parser.add_argument('--connector-only', action='store_true', help='Rerun the connector check without repeating model downloads')
    args = parser.parse_args()
    qa.APP = args.app.resolve()
    qa.EVIDENCE = qa.ROOT / 'build/public-plugin-launch/native-events'
    qa.EVIDENCE.mkdir(parents=True, exist_ok=True)
    entries = json.loads((qa.ROOT / 'PluginRegistry/full-models/catalog-v1.json').read_bytes())['plugins']
    connector = 'OpenAI Compatible'
    assert any(plugin_title(entry) == connector for entry in entries)
    if args.connector_only:
        entries = [entry for entry in entries if plugin_title(entry) == connector]
    profile = engine.fixture()
    profile['connections'] = []
    profile['shortcuts'] = profile['shortcuts'][:1]
    engine.write_settings(profile)
    document = qa.open_disposable_document()
    models = qa.FILES / 'Models/Plugins'
    key = 'fictional-public-catalog-qa'
    requests = []
    token = None

    class Fixture(BaseHTTPRequestHandler):
        def log_message(self, *unused):
            pass

        def do_POST(self):
            body = self.rfile.read(int(self.headers['Content-Length']))
            requests.append((self.path, self.headers.get('Authorization') == f'Bearer {key}',
                             b'fixture-model' in body, b'RIFF' in body))
            result = b'{"text":"Public connector fixture passed."}'
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(result)))
            self.end_headers()
            self.wfile.write(result)

    with ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            # Launch with an explicit environment: no localhost catalog or model overrides.
            env = {k: v for k, v in os.environ.items() if not k.startswith('EXACTWHISPER_QA_')}
            subprocess.run(['open', '--env', 'EXACTWHISPER_QA_CATALOG_PORT=', '--env', 'EXACTWHISPER_QA_MODEL_ASSET_PORT=',
                            '--env', f'EXACTWHISPER_QA_EVIDENCE={qa.EVIDENCE}',
                            '--env', f'EXACTWHISPER_QA_WAV={args.wav.resolve()}', str(qa.APP)], env=env, check=True)
            engine.wait_for_launch()
            qa.activate(qa.ID)
            press('settings.section.plugins')
            engine.see(*(plugin_title(entry) for entry in entries))
            installed_details = {}
            for entry in entries:
                name, identifier = plugin_title(entry), entry['id']
                detail = 'catalog.detail.' + identifier.upper()
                install = 'catalog.install.' + identifier.upper()
                engine.see(detail)
                press(detail)
                engine.see('plugins.detail.title', name, 'Audio destination', install)
                press(install)
                installed = qa.wait(
                    lambda: next((c for c in engine.settings()['connections'] if c.get('manifest', {}).get('id') == identifier), None),
                    f'{name}: public installation did not complete', timeout=75)
                engine.see('plugins.detail.title', f"Catalog · {entry['version']}")
                press('plugins.detail.back')
                installed_details[identifier] = 'plugins.detail.' + installed['id'].upper()
                engine.see('Installed Plugins', installed_details[identifier])
                qa.tool('click', qa.ID, 'plugins.tab.discover')
                assert detail not in engine.see('catalog.search')
                assert installed['catalogSHA256'] == entry['sha256'] and installed['catalogVersion'] == entry['version']
                subprocess.run(['codesign', '--verify', '--strict', '--check-notarization', '-R=notarized', installed['manifest']['executable']], check=True)
                assert not (models / identifier).exists() and not requests
                print(f'{name}: installed from Discover and verified Apple notarization; no model or network transcription started.', flush=True)
            qa.tool('click', qa.ID, 'plugins.tab.installed')
            for entry in entries:
                name, identifier = plugin_title(entry), entry['id']
                detail = installed_details[identifier]
                engine.see('Installed Plugins', detail)
                press(detail)
                engine.see('plugins.detail.title', name)
                if name == connector:
                    press('connector.add')
                    engine.see('connector.name')
                    set_field('connector.name', 'Public Fixture')
                    set_field('connector.endpoint', f'http://127.0.0.1:{server.server_port}/v1/audio/transcriptions')
                    set_field('connector.models', 'fixture-model')
                    set_field('connector.key', key)
                    press('connector.save')
                    engine.see('Public Fixture')
                    token = next(c['tokenReference'] for c in engine.settings()['connections'] if c['kind'] == 'connector')
                    press('plugins.detail.back')
                    continue
                if entry.get('destination') is not None:
                    assert 'model.download.' not in engine.tree()
                    press('plugins.detail.back')
                    continue  # Check public install and notarization, but never call a real remote provider.
                model = next((model for model in entry['models'] if model in DEFINITIONS), None)
                assert model is not None, f'{name}: no known model for the local transcription fixture'
                model_name = DEFINITIONS[model][1]
                action = f'model.download.{model}'
                engine.see('Download Model', action)
                press(action)

                def model_is_ready():
                    tree = engine.tree()
                    if 'Download failed' in tree:
                        raise AssertionError(f'{name}: model transfer failed\n{tree}')
                    return (models / identifier / model).is_dir() and 'Ready offline' in tree

                qa.wait(model_is_ready, f'{name}: real pinned model did not become ready', timeout=2400)
                press('plugins.detail.back')
                engine.see('Installed Plugins')
                press('settings.section.workflows')
                press('Edit Apple QA')
                engine.choose('workflow.primary', f'{name} · {model_name}')
                engine.see('Save Workflow')
                press('Save Workflow')
                engine.see(f'{name} · {model_name}')
                result = take()
                assert name in result['route'] and 'dictation works without an internet connection' in result['text'].lower(), result
                assert not requests
                print(f'{name}: real model download verified and local WAV transcribed: {result["text"]}', flush=True)
                qa.activate(qa.ID)
                press('settings.section.plugins')
                engine.see('Installed Plugins')
            press('settings.section.workflows')
            press('Edit Apple QA')
            engine.choose('workflow.primary', 'Public Fixture · fixture-model')
            approve()
            engine.see('Public Fixture · fixture-model')
            assert take()['text'] == 'Public connector fixture passed.'
            assert requests == [('/v1/audio/transcriptions', True, True, True)], requests
            assert key not in engine.PATH.read_text()
            print('Publicly installed OpenAI Compatible sent one WAV and its Keychain key only to the approved loopback endpoint.', flush=True)
        except BaseException:
            (qa.EVIDENCE.parent / 'native-failure.ax.txt').write_text(engine.tree())
            raise
        finally:
            qa.stop()
            if token:
                subprocess.run(['security', 'delete-generic-password', '-s', qa.ID, '-a', token], capture_output=True, check=False)
            qa.tool('close', qa.TEXT, document.name, check=False)
            document.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
