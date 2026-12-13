#!/usr/bin/env python3
"""Drive offline Discover, Installed, manifest review, and removal in isolated macOS Settings."""
import json
import time

import settings_helpers as qa_ui
import session_checks as qa

SAMPLE = 'Fixed Reply Sample'


def main():
    qa.EVIDENCE = qa.QA / 'plugins-page-evidence'
    qa.EVIDENCE.mkdir(exist_ok=True)
    manifest = qa.EVIDENCE / 'manifest' / 'sample.json'
    manifest.parent.mkdir(exist_ok=True)
    document = qa.open_disposable_document()
    try:
        template = json.loads((qa.ROOT / 'Examples/fixed-reply.manifest.json').read_text())
        template['executable'] = str((qa.ROOT / 'Examples/fixed-reply.sh').resolve())
        manifest.write_text(json.dumps(template))

        def only_api(settings):
            settings['connections'] = [c for c in settings['connections'] if c['kind'] == 'api']
        qa_ui.seed('--primary-endpoint', 'http://127.0.0.1:1/v1/qa', configure=only_api)
        network_denied = qa_ui.settings(offline=True)
        qa_ui.section('plugins')
        start = time.time()

        def offline_discover():
            page = qa_ui.dump()
            return page if 'catalog.retry' in page or 'catalog.openInstalled' in page else None

        page = qa.wait(offline_discover, 'Offline Discover did not show the catalog fallback')
        assert 'catalog.search' in page and 'plugins.installFromFile' not in page, page
        assert 'Primary QA API' not in page, page
        qa.tool('click', qa.ID, 'plugins.tab.installed')
        qa.wait(lambda: 'plugins.installFromFile' in qa_ui.dump(), 'Installed tab did not open')
        page = qa_ui.dump()
        assert all(label in page for label in ('plugins.detail.appleSpeech', 'Existing API Connections',
                                               'Primary QA API', 'plugins.developerOptions')), page
        assert not any(e['event'] == 'recording' for e in qa.events(start))
        qa_ui.section('engines')
        assert 'Primary QA API' in qa_ui.dump() and SAMPLE not in qa_ui.dump()
        qa_ui.section('plugins')
        qa.wait(lambda: 'plugins.installFromFile' in qa_ui.dump(), 'Installed tab did not stay selected')
        qa.tool('perform', qa.ID, 'plugins.installFromFile')
        qa.wait(lambda: 'AXSheet' in qa_ui.dump() or 'Open' in qa.tool('windows', qa.ID), 'Open panel did not appear')
        qa.activate(qa.ID)
        qa.tool('key', 5, 1179648)  # ⇧⌘G
        qa.wait(lambda: 'PathTextField' in qa_ui.dump(), 'Go to Folder did not open')
        qa.tool('set', qa.ID, 'PathTextField', manifest)
        qa.tool('key', 36, 0, 220)
        qa.wait(lambda: 'PathTextField' not in qa_ui.dump(), 'Go to Folder did not close')
        qa.tool('key', 36, 0, 170)
        qa.wait(lambda: 'Only install a program you trust' in qa_ui.dump(), 'Manual import did not show trust review')
        assert 'fixed-reply.sh' in qa_ui.dump() and 'Audio destination' in qa_ui.dump(), qa_ui.dump()
        qa.tool('perform', qa.ID, 'plugins.confirmInstall')
        qa.wait(lambda: len(json.loads(qa_ui.SETTINGS.read_text())['connections']) == 2, 'Plugin was not installed')
        qa.wait(lambda: f'Settings for {SAMPLE}' in (page := qa_ui.dump()) and 'plugins.detail.title' in page,
                'Manual import did not open the installed plugin detail')
        qa.tool('perform', qa.ID, 'plugins.detail.back')
        qa.wait(lambda: 'plugins.installFromFile' in qa_ui.dump(), 'Back did not return to Installed')
        qa_ui.section('engines')
        qa.wait(lambda: 'Fixed Reply Sample · fixed-reply' in qa_ui.dump(), 'Installed plugin model did not appear in Engines')
        settings = json.loads(qa_ui.SETTINGS.read_text())
        plugin = next(c for c in settings['connections'] if c['kind'] == 'plugin')
        route = {'connectionID': plugin['id'], 'model': 'fixed-reply'}
        qa.stop()
        network_denied.wait(timeout=6)
        settings['shortcuts'][1].update(primary=route, primaryPermission=None)
        qa_ui.SETTINGS.write_text(json.dumps(settings))
        assert qa_ui.run_take(19) == 'ExactWhisper sample plugin is working.'

        qa_ui.settings()
        qa_ui.section('plugins')
        qa.tool('click', qa.ID, 'plugins.tab.installed')
        detail = f"plugins.detail.{plugin['id'].upper()}"
        qa.wait(lambda: detail in qa_ui.dump(), 'Imported plugin card did not persist after relaunch')
        qa.tool('perform', qa.ID, detail)
        qa.wait(lambda: 'plugins.detail.title' in qa_ui.dump(), 'Installed plugin detail did not open')
        qa.tool('perform', qa.ID, f"plugins.remove.{plugin['id'].upper()}")
        qa.wait(lambda: 'Affected workflows' in qa_ui.dump() and 'Fixed QA' in qa_ui.dump()
                and 'Primary' in qa_ui.dump(), 'Removal did not name the affected shortcut and route')
        qa.tool('perform', qa.ID, 'plugins.confirmRemove')
        qa.wait(lambda: detail not in qa_ui.dump() and 'plugins.detail.appleSpeech' in qa_ui.dump(),
                'Installed section did not refresh')
        updated = json.loads(qa_ui.SETTINGS.read_text())
        assert updated['shortcuts'][1]['primary'] == route and len(updated['connections']) == 1
        qa_ui.section('workflows')
        assert 'Unavailable choice' in qa_ui.dump()
        assert manifest.is_file()
        print('Offline Discover and Installed tabs, Engines separation, UI import and trust review, persisted ID, '
              'real shortcut/plugin dictation, and named removal warning with saved route left unavailable passed.', flush=True)
    finally:
        qa.stop()
        qa.tool('close', qa.TEXT, document.name, check=False)
        document.unlink(missing_ok=True)
        manifest.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
