#!/usr/bin/env python3
"""Signed native catalog smoke test with a local, maintainer-signed sample."""
import hashlib
import json
from pathlib import Path
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import engine_settings_checks as engine
import session_checks as qa

OUT = qa.QA / 'catalog'
SAMPLE = 'Catalog Fixed Reply'
MANUAL = 'Fixed Reply Sample'


def main():
    release = json.loads((OUT / 'qa-catalog.json').read_bytes())
    entry = release['plugins'][0]
    asset = f"{entry['id']}-{entry['version']}-arm64"
    payload = (OUT / asset).read_bytes()
    asset_path = f"/releases/download/plugin-{entry['id']}-v{entry['version']}/{asset}"
    wrong_signed = (OUT / 'wrong-identifier').read_bytes()
    wrong_digest = hashlib.sha256(wrong_signed).hexdigest()
    requests = []
    state = {'response': 'offline'}

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            if self.path == '/catalog.json':
                if state['response'] == 'offline':
                    self.send_error(503)
                    return
                incompatible = dict(entry, id='7d287197-f152-49bc-ad5a-3065993c0162', name='Future macOS', minimumMacOS='999.0.0')
                visible = (dict(entry, bytes=len(wrong_signed), sha256=wrong_digest)
                           if state['response'] == 'wrong-signature' else entry)
                data = json.dumps(dict(release, plugins=[visible, incompatible])).encode()
            elif self.path == asset_path:
                if state['response'] == 'wrong-signature':
                    data = wrong_signed
                else:
                    data = payload if state['response'] == 'valid' else payload[:-1] + bytes([payload[-1] ^ 1])
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header('Content-Length', len(data))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):
            pass

    settings = engine.fixture()
    settings['connections'] = []
    engine.write_settings(settings)
    qa.EVIDENCE = OUT / 'events'
    qa.EVIDENCE.mkdir(parents=True, exist_ok=True)
    document = qa.open_disposable_document()
    path = OUT / 'manual.json'
    template = json.loads((qa.ROOT / 'Examples/fixed-reply.manifest.json').read_bytes())
    template['executable'] = str((qa.ROOT / 'Examples/fixed-reply.sh').resolve())
    path.write_text(json.dumps(template))
    catalog = qa.FILES / 'Plugins/Catalog'
    with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            subprocess.run(['open', '--env', f'EXACTWHISPER_QA_CATALOG_PORT={server.server_port}',
                            '--env', f'EXACTWHISPER_QA_WAV={qa.VOICE}', '--env', f'EXACTWHISPER_QA_EVIDENCE={qa.EVIDENCE}', str(qa.APP)], check=True)
            engine.wait_for_launch()
            engine.press('settings.section.plugins')
            engine.see('The plugin catalog is unavailable.', 'catalog.retry')
            state['response'] = 'tampered'
            engine.press('catalog.retry')
            detail = f"catalog.detail.{entry['id'].upper()}"
            install = f"catalog.install.{entry['id'].upper()}"
            page = engine.see(detail, SAMPLE, 'ExactWhisper sample')
            assert 'Future macOS' not in page
            (OUT / 'discover.ax.txt').write_text(page)
            engine.press(detail)
            engine.see('plugins.detail.title', SAMPLE, 'fixed-reply', install, 'Audio destination', 'No server declared by the plugin', 'No account')
            assert requests == ['/catalog.json', '/catalog.json'], requests
            assert not engine.settings()['connections']
            engine.press(install)
            engine.see('plugins.detail.message', 'failed verification', 'Nothing was installed', install)
            assert not engine.settings()['connections'] and not list(catalog.glob('*'))
            engine.press('plugins.detail.back')
            print('Offline retry, compatibility, review on detail, and tampered bytes rejection passed.', flush=True)

            state['response'] = 'wrong-signature'
            engine.press('settings.section.workflows')
            engine.see('Dictation shortcuts')
            engine.press('settings.section.plugins')
            engine.see(detail)
            engine.press(detail)
            engine.see(install)
            engine.press(install)
            engine.see('plugins.detail.message', 'publisher signature could not be verified', install)
            assert not engine.settings()['connections'] and not list(catalog.glob('*'))
            engine.press('plugins.detail.back')
            print('A matching hash with a valid Developer ID signature for the wrong identifier was rejected.', flush=True)

            state['response'] = 'valid'
            engine.press('settings.section.workflows')
            engine.see('Dictation shortcuts')
            engine.press('settings.section.plugins')
            engine.see(detail)
            engine.press(detail)
            engine.see(install)
            started = time.time()
            engine.press(install)
            engine.see('plugins.detail.title', f'Settings for {SAMPLE}', f"Catalog · {entry['version']}")
            engine.see('Back to Installed')
            engine.press('plugins.detail.back')
            persisted = engine.settings()
            plugin = persisted['connections'][0]
            installed_detail = f"plugins.detail.{plugin['id'].upper()}"
            engine.see('Installed Plugins', installed_detail)
            qa.tool('click', qa.ID, 'plugins.tab.discover')
            assert detail not in engine.see('All Available Plugins Installed', 'catalog.openInstalled')
            engine.press('catalog.openInstalled')
            engine.see('Installed Plugins', installed_detail)
            binary = Path(plugin['manifest']['executable'])
            assert binary == catalog / plugin['id'].lower() / 'plugin' and binary.read_bytes() == payload
            assert persisted['shortcuts'][0]['primary'] == settings['shortcuts'][0]['primary']
            assert not any(e['event'] == 'recording' for e in qa.events(started))
            engine.press('settings.section.workflows')
            engine.press('Edit Apple QA')
            engine.choose('workflow.primary', f'{SAMPLE} · fixed-reply')
            engine.see('Save Workflow')
            engine.press('Save Workflow')
            engine.see(f'{SAMPLE} · fixed-reply')
            qa.activate(qa.TEXT)
            now = qa.key(18, hold=420)
            qa.event('recording', now)
            qa.key(18, hold=120)
            outcome = qa.event('result', now)
            assert outcome['text'] == 'ExactWhisper catalog sample is working.' and SAMPLE in outcome['route'], outcome
            if outcome['inserted']:
                assert outcome['text'] in qa.text()
            else:
                qa.activate(qa.TEXT)
                repeat = qa.key(20)
                qa.event('repeat', repeat)
                assert outcome['text'] in qa.text()
            print('Signed install did not run or assign the plugin. A manually selected workflow returned the fixture sentence to TextEdit.', flush=True)

            qa.activate(qa.ID)
            state['response'] = 'offline'
            engine.press('settings.section.plugins')
            engine.see('Installed Plugins', installed_detail)
            qa.tool('click', qa.ID, 'plugins.tab.discover')
            engine.see('The plugin catalog is unavailable.')
            qa.tool('click', qa.ID, 'plugins.tab.installed')
            engine.see('Installed Plugins', installed_detail)
            engine.press(installed_detail)
            engine.see('plugins.detail.title', f'Settings for {SAMPLE}')
            engine.press(f"plugins.remove.{plugin['id'].upper()}")
            engine.see('Affected workflows', 'Apple QA', 'its executable')
            engine.press('plugins.confirmRemove')
            qa.wait(lambda: not binary.exists() and not engine.settings()['connections'], 'Managed plugin not removed')
            assert engine.settings()['shortcuts'][0]['primary']['connectionID'] == plugin['id']
            page = engine.see('plugins.detail.appleSpeech', 'plugins.installFromFile')
            assert installed_detail not in page, page
            engine.press('plugins.installFromFile')
            engine.see('open-panel', 'OKButton')
            qa.activate(qa.ID)
            qa.tool('key', 5, 1179648, 180)
            engine.see('PathTextField')
            qa.tool('set', qa.ID, 'PathTextField', path)
            qa.tool('key', 36, 0, 220)
            qa.wait(lambda: 'PathTextField' not in engine.tree(), 'Go to Folder did not close')
            qa.tool('key', 36, 0, 170)
            engine.see('Only install a program you trust', 'Audio destination')
            engine.press('plugins.confirmInstall')
            engine.see('plugins.detail.title', f'Settings for {MANUAL}')
            assert 'catalogVersion' not in engine.settings()['connections'][0]
            assert Path(template['executable']).is_file()
            print('Installed item stayed available offline. Removal deleted only its managed file, kept the workflow, and manual import still worked.', flush=True)
        finally:
            qa.stop()
            server.shutdown()
            path.unlink(missing_ok=True)
            qa.tool('close', qa.TEXT, document.name, check=False)
            document.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
