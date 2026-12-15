#!/usr/bin/env python3
"""One native smoke session for Workflows, Plugins and General."""
import json
import time

import engine_settings_checks as engine
import session_checks as qa

WORK = qa.QA / 'compact-settings'
SAMPLE = 'Fixed Reply Sample'


def main():
    qa.EVIDENCE = WORK / 'events'
    qa.EVIDENCE.mkdir(parents=True, exist_ok=True)
    settings = engine.fixture(('--primary-endpoint', 'http://127.0.0.1:1/v1/qa'))
    settings['connections'] = [entry for entry in settings['connections'] if entry['kind'] == 'api']
    engine.write_settings(settings)
    manifest = WORK / 'compact-sample.json'
    sample = json.loads((qa.ROOT / 'Examples/fixed-reply.manifest.json').read_text())
    sample['executable'] = str((qa.ROOT / 'Examples/fixed-reply.sh').resolve())
    sample['models'].append('second-qa-model')
    manifest.write_text(json.dumps(sample))
    try:
        start = time.time()
        engine.launch()
        page = engine.see('Dictation shortcuts', 'Edit Apple QA')
        assert 'Current dictation' not in page
        assert all(name not in page for name in ('Escape cancels dictation', 'Review Permissions', 'Copy Last Dictation'))
        engine.press('settings.section.general')
        engine.see('Escape cancels dictation', 'Paste Last Dictation', 'Copy Last Dictation', 'general.permissions', '⌃⌥3')
        qa.activate(qa.ID)
        qa.tool('click', qa.ID, 'general.escapeCancelsDictation')
        qa.wait(lambda: engine.settings().get('escapeCancelsDictation') is False, 'Escape preference did not save')
        qa.tool('click', qa.ID, 'general.escapeCancelsDictation')
        qa.wait(lambda: engine.settings().get('escapeCancelsDictation') is True, 'Escape preference did not restore')
        engine.press('general.permissions')
        engine.see('Microphone', 'Paste at cursor')
        page = engine.tree()
        engine.press('Not Now' if 'Not Now' in page else 'Done')
        qa.wait(lambda: 'Paste at cursor' not in engine.tree(), 'Permission sheet did not close')
        assert engine.settings()['pasteLastKey'] == settings['pasteLastKey']
        print('General holds Escape, the unchanged Paste Last shortcut, Copy, and the working permission sheet; Workflows stays focused.')

        engine.press('settings.section.plugins')
        qa.tool('click', qa.ID, 'plugins.tab.installed')
        engine.see('Existing API Connections', 'plugins.detail.appleSpeech', 'Primary QA API')
        engine.press('plugins.detail.appleSpeech')
        detail = engine.see('plugins.appleSpeech.model', 'plugins.appleSpeech.language', 'Built in')
        assert 'Install Plugin' not in detail and 'Remove Plugin' not in detail, detail
        engine.press('plugins.appleSpeech.moreOptions')
        engine.see('Apple Speech languages')
        engine.press('plugins.appleSpeech.doneLanguages')
        engine.press('plugins.detail.back')
        engine.see('plugins.detail.appleSpeech', 'plugins.installFromFile')
        engine.press('Edit Primary QA API')
        engine.see('Edit Existing Connection', 'http://127.0.0.1:1/v1/qa')
        engine.press('Cancel')
        engine.press('Remove Primary QA API')
        engine.see('Remove Connection', 'saved API key', 'Affected workflows')
        engine.press('Cancel')
        assert engine.settings()['connections'] == settings['connections']

        engine.press('plugins.installFromFile')
        qa.wait(lambda: 'AXSheet' in engine.tree() or 'Open' in qa.tool('windows', qa.ID), 'Manifest picker did not open')
        qa.activate(qa.ID)
        qa.tool('key', 5, 1179648)
        engine.see('PathTextField')
        qa.tool('set', qa.ID, 'PathTextField', manifest)
        qa.tool('key', 36, 0, 220)
        qa.wait(lambda: 'PathTextField' not in engine.tree(), 'Go to Folder did not close')
        qa.tool('key', 36, 0, 170)
        engine.see('Only install a program you trust', 'Audio destination')
        engine.press('plugins.confirmInstall')
        engine.see(f'Settings for {SAMPLE}')
        engine.press('settings.section.workflows')
        unchanged = engine.settings()
        engine.press('Edit Apple QA')
        engine.see('Apple Speech · Standard', 'Ready offline')
        engine.choose('workflow.language', 'Turkish')
        engine.see('Unavailable', 'Choose a different model or language.')
        engine.choose('workflow.language', 'English')
        engine.see('Ready offline')
        engine.choose('workflow.primary', f'{SAMPLE} · fixed-reply')
        engine.choose('workflow.primary', f'{SAMPLE} · second-qa-model')
        engine.press('workflow.moreModels')
        engine.see('Back to Workflow')
        engine.press('workflow.backFromModels')
        engine.see(f'{SAMPLE} · second-qa-model', 'Save Workflow')
        engine.press('Cancel')
        assert engine.settings() == unchanged
        assert not [e for e in qa.events(start) if e['event'] in ('recording', 'result', 'fallback')]
        print('Plugins owns setup; Workflows shows Apple language readiness and keeps the selected model after visiting Plugins.')
    finally:
        qa.stop()
        manifest.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
