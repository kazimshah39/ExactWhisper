#!/usr/bin/env python3
"""Manual Codex install and workflow approval in the signed macOS QA build.

Run with a clean QA profile and the fake-transport Checks.swift executable.
The app and child run without network access. No real credentials are read.
"""
import argparse
import json
import shutil
import subprocess
import time
import uuid
from pathlib import Path

import settings_helpers as ui
import session_checks as qa


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--manifest', type=Path, required=True)
    parser.add_argument('--fixture', type=Path, required=True)
    args = parser.parse_args()
    qa.APP = args.app.resolve()
    out = qa.QA / 'codex-dictation'
    qa.EVIDENCE = out / 'events'
    qa.EVIDENCE.mkdir(parents=True, exist_ok=True)
    home = out / 'fictional-home'
    home.mkdir(exist_ok=True)
    (home / 'auth.json').write_text(json.dumps({'auth_mode': 'chatgpt', 'tokens': {
        'access_token': 'fictional-qa-token', 'account_id': 'fictional-qa-account'}}))
    manifest = json.loads(args.manifest.read_bytes())
    manifest['executable'] = str(args.fixture.resolve())
    fixture_manifest = out / 'fixture-manifest.json'
    fixture_manifest.write_text(json.dumps(manifest))
    document = qa.open_disposable_document()
    process = None
    try:
        ui.seed(configure=lambda settings: settings.update(connections=[]))
        process = ui.settings(offline=True)
        ui.section('plugins')
        qa.tool('click', qa.ID, 'plugins.tab.installed')
        qa.wait(lambda: 'plugins.installFromFile' in ui.dump(), 'Installed tab did not open')
        qa.tool('perform', qa.ID, 'plugins.installFromFile')
        qa.wait(lambda: 'AXSheet' in ui.dump(), 'Open panel did not appear')
        qa.tool('key', 5, 1179648)  # ⇧⌘G
        qa.wait(lambda: 'PathTextField' in ui.dump(), 'Go to Folder did not open')
        qa.tool('set', qa.ID, 'PathTextField', fixture_manifest)
        qa.tool('key', 36, 0, 215)
        qa.wait(lambda: 'PathTextField' not in ui.dump(), 'Go to Folder did not close')
        qa.tool('key', 36, 0, 165)
        review = qa.wait(lambda: (tree if 'Only install a program you trust' in (tree := ui.dump()) else ''), 'No trust review')
        assert all(term in review for term in ('Experimental', manifest['destination'], 'Installing it does not')), review
        (out / 'trust.ax.txt').write_text(review)
        qa.tool('perform', qa.ID, 'plugins.confirmInstall')
        detail = qa.wait(lambda: (tree if 'codex.signIn.missing' in (tree := ui.dump()) else ''), 'Expected no default sign-in')
        assert all(term in detail for term in ('Codex Dictation', 'Experimental', 'View Sign-In Steps', 'codex.signIn.chooseFolder')), detail
        assert not any(term in detail for term in ('Plugin Settings', 'More Options', 'Set Up Workflow', 'codex.signIn.useDefault')), detail

        def select_home():
            qa.tool('perform', qa.ID, 'codex.signIn.chooseFolder')
            qa.wait(lambda: 'AXSheet' in ui.dump(), 'Folder picker did not appear')
            qa.tool('key', 5, 1179648)  # ⇧⌘G
            qa.wait(lambda: 'PathTextField' in ui.dump(), 'Go to Folder did not open')
            qa.tool('set', qa.ID, 'PathTextField', home)
            qa.tool('key', 36, 0, 215)
            qa.wait(lambda: 'PathTextField' not in ui.dump(), 'Go to Folder did not close')
            qa.tool('key', 36, 0, 165)
            return qa.wait(lambda: (tree if 'codex.signIn.found' in (tree := ui.dump()) else ''), 'Custom sign-in was not found')

        select_home()
        qa.tool('perform', qa.ID, 'codex.signIn.useDefault')
        qa.wait(lambda: 'codex.signIn.missing' in ui.dump(), 'Reset did not use the default folder')
        detail = select_home()
        assert all(term in detail for term in ('Codex sign-in found', 'codex.signIn.chooseFolder', 'codex.signIn.useDefault')), detail
        assert not any(term in detail for term in ('Set Up Workflow', 'More Options', 'View Sign-In Steps')), detail
        (out / 'detail.ax.txt').write_text(detail)
        pid = qa.running().split()[0]
        windows = subprocess.check_output([qa.QA / 'indicator-evidence/windows', pid], text=True)
        window_id = next(line.split()[0] for line in windows.splitlines() if float(line.split()[3]) >= 700)
        subprocess.run(['/usr/sbin/screencapture', '-x', '-o', '-l', window_id, out / 'detail.png'], check=True)
        saved = json.loads(ui.SETTINGS.read_bytes())
        plugin, = saved['connections']
        assert plugin['pluginSettings'] == {'codexHome': str(home)}
        assert not any(item.get('primaryPermission') or item.get('backupPermission') for item in saved['shortcuts'])
        print('Codex setup found the selected sign-in and reset to default without approving uploads.', flush=True)
        qa.stop()
        process.wait(timeout=6)
        route = {'connectionID': plugin['id'], 'model': manifest['models'][0]}
        workflow = saved['shortcuts'][1]
        workflow.update(primary=route, primaryPermission=None)
        ui.SETTINGS.write_text(json.dumps(saved))
        # Simulate a take saved by an older build before the pre-recording approval check.
        take_id = str(uuid.uuid4()).upper()
        take_dir = qa.FILES / 'Recovery' / take_id
        take_dir.mkdir(parents=True)
        now = time.time() - 978307200
        (take_dir / 'Take.json').write_text(json.dumps({'id': take_id, 'routeName': 'Codex Dictation',
            'shortcut': workflow, 'createdAt': now, 'expiresAt': now + 3600}))
        shutil.copyfile(qa.VOICE, take_dir / 'Recording.wav')
        process = ui.settings(offline=True)
        ui.section('workflows')
        page = ui.dump()
        assert 'Finish setup to use this shortcut' in page and 'Current dictation' not in page, page
        qa.tool('close', qa.ID)
        qa.wait(lambda: qa.running().endswith(' 1'), 'Settings did not close')
        qa.activate(qa.TEXT)
        before = qa.text()
        start = qa.key(19)
        qa.event('setupRequired', start)
        assert qa.text() == before and len(qa.takes()) == 1
        assert not any(e['event'] in ('recording', 'result', 'saved') for e in qa.events(start))
        qa.no_working_wav()
        print('Manual import granted no consent; the unapproved shortcut did not record or transcribe.', flush=True)
        qa.reopen()
        qa.wait(lambda: 'Settings' in qa.tool('windows', qa.ID, check=False), 'Settings did not reopen')
        ui.section('recovery')
        qa.tool('perform', qa.ID, f'recovery.retry.{take_id}')
        qa.wait(lambda: 'Send & Retry' in ui.dump(), 'Original remote route was not preselected for Retry')
        assert manifest['destination'] in ui.dump()
        start = time.time()
        qa.tool('perform', qa.ID, 'recovery.transcribe')
        qa.wait(lambda: not qa.takes(), 'Retry did not remove recovered audio')
        qa.wait(lambda: any(e.get('title') == 'Recovered' for e in qa.events(start)), 'Retry did not succeed')
        assert qa.text() == before
        assert not json.loads(ui.SETTINGS.read_bytes())['shortcuts'][1].get('primaryPermission')
        print('Retry preselected Codex and sent one saved take without pasting or approving future uploads.', flush=True)
        ui.section('workflows')
        qa.tool('perform', qa.ID, f"shortcut.edit.{workflow['id'].upper()}")
        action = 'workflow.save'
        qa.wait(lambda: 'workflow.uploadNotice' in ui.dump() and 'Save Workflow' in ui.dump(), 'Save and destination notice missing')
        tree = ui.dump()
        assert manifest['destination'] in tree and 'workflow.backup' not in tree and 'More Options' in tree
        qa.tool('perform', qa.ID, 'workflow.advanced')
        qa.wait(lambda: 'workflow.backup' in ui.dump(), 'More Options did not show backup settings')
        qa.tool('perform', qa.ID, 'workflow.doneOptions')
        qa.wait(lambda: action in ui.dump(), 'Back to Workflow did not restore Save')
        start = time.time()
        qa.tool('perform', qa.ID, action)
        expected = {'route': route, 'destination': manifest['destination']}
        qa.wait(lambda: json.loads(ui.SETTINGS.read_bytes())['shortcuts'][1].get('primaryPermission') == expected,
                'Exact route/destination approval was not stored')
        assert not any(e['event'] in ('recording', 'result') for e in qa.events(start))
        qa.tool('perform', qa.ID, f"shortcut.edit.{workflow['id'].upper()}")
        qa.wait(lambda: 'Save Workflow' in ui.dump(), 'Already approved route did not show normal Save')
        assert action in ui.dump() and 'workflow.uploadNotice' not in ui.dump()
        qa.tool('perform', qa.ID, 'Cancel')
        qa.tool('close', qa.ID)
        qa.wait(lambda: qa.running().endswith(' 1'), 'Settings did not close')
        qa.activate(qa.TEXT)
        start = qa.key(19)
        result = qa.event('result', start)
        assert result['text'] == 'Codex fixture heard this.' and result['inserted'], result
        assert qa.text() == before + result['text']
        qa.no_working_wav()
        assert not qa.takes()
        print('Explicit approval enabled the real v1 shortcut, fixture multipart transport, and TextEdit insertion.', flush=True)
    finally:
        qa.stop()
        if process is not None:
            process.wait(timeout=6)
        qa.tool('close', qa.TEXT, document.name, check=False)
        document.unlink(missing_ok=True)
        (home / 'auth.json').unlink(missing_ok=True)
        fixture_manifest.unlink(missing_ok=True)


if __name__ == '__main__':
    main()
