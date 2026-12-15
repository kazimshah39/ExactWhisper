#!/usr/bin/env python3
"""Accept the shipped ExactWhisper DMG on the disposable atartqa macOS guest.

--local-dmg tests an exact, unpublished candidate through first launch only.
The default uses the anonymous GitHub release and real public Discover + Deepgram.
No app build, profile reset, permission grants, or VM operations are done here.
"""

import argparse
import hashlib
import json
import os
import plistlib
import pwd
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import contextmanager
from pathlib import Path

from deepgram_checks import DESTINATION, NOVA2, NOVA3, PLUGIN_ID, is_wav, require, wait_for

APP_ID = 'com.kazim.exactwhisper'
APP = Path('/Applications/ExactWhisper.app')
OWNER = 'kazimshah39/ExactWhisper'
CATALOG = f'https://raw.githubusercontent.com/{OWNER}/main/PluginRegistry/full-models/catalog-v1.json'
TEAM = 'FF33RHF3AX'
QUARANTINE = 'com.apple.quarantine'
KEY_VAR = 'DEEPGRAM_API_KEY'
APP_BINARY = APP / 'Contents/MacOS/ExactWhisper'
TRANSLOCATION = re.compile(r'/private/var/folders/[^/]+/[^/]+/[A-Za-z0-9]+/AppTranslocation/'
                           r'[0-9A-Fa-f-]{36}/d/ExactWhisper\.app/Contents/MacOS/ExactWhisper')
PHRASE = 'Please move the meeting to tomorrow.'
SHA256 = re.compile(r'[a-f0-9]{64}')
SEMVER = re.compile(r'(?:0|[1-9][0-9]{0,3})(?:\.(?:0|[1-9][0-9]{0,3})){2}')


def command(*args, timeout=20, check=True, **kwargs):
    try:
        result = subprocess.run(args, capture_output=True, timeout=timeout, **kwargs)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise AssertionError(f'{Path(args[0]).name} could not run or timed out') from error
    require(not check or result.returncode == 0,
            f'{Path(args[0]).name} failed (exit {result.returncode})')
    return result


def text(*args, **kwargs):
    return command(*args, **kwargs).stdout.decode().strip()


def require_guest():
    require(sys.platform == 'darwin' and os.environ.get('EXACTWHISPER_PUBLIC_DMG_QA') == '1',
            'Release QA must be opted in inside the disposable atartqa macOS guest')
    require(text('/usr/sbin/sysctl', '-n', 'kern.hv_vmm_present', check=False) == '1',
            'Refusing to run outside a macOS virtual machine')
    uid = os.getuid()
    user = pwd.getpwuid(uid)
    require(uid != 0 and user.pw_name == 'atartqa' and user.pw_dir == str(Path.home()) and
            os.stat('/dev/console').st_uid == uid, 'Run as the logged-in atartqa guest desktop user')
    require(text('/usr/bin/uname', '-m') == 'arm64' and
            int(text('/usr/bin/sw_vers', '-productVersion').split('.')[0]) >= 26, 'Requires Apple Silicon macOS 26+')


def download(url, path, limit, timeout):
    # -q first disables ~/.curlrc; no login, cookies, weak TLS, or non-HTTPS redirects.
    command('/usr/bin/curl', '-q', '--silent', '--show-error', '--fail', '--location', '--max-redirs', '4', '--noproxy', '*',
            '--proto', '=https', '--proto-redir', '=https', '--connect-timeout', '20',
            '--max-time', str(timeout), '--max-filesize', str(limit), '--output', path, url, timeout=timeout + 5)
    require(0 < path.stat().st_size <= limit, 'Downloaded file exceeded its limit or was empty')


def signer(identifier):
    return (f'=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
            f'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
            f'and certificate leaf[subject.OU] = "{TEAM}" and identifier "{identifier}"')


def verify_staple_if_available(path):
    if (command('/usr/bin/xcode-select', '-p', check=False).returncode == 0 and
            command('/usr/bin/xcrun', '--find', 'stapler', check=False).returncode == 0):
        command('/usr/bin/xcrun', 'stapler', 'validate', path, timeout=60)


def gatekeeper(kind, path, *options):
    assessment = command('/usr/sbin/spctl', '--assess', '--type', kind, '--verbose=2', *options, path, timeout=60)
    require(b'source=Notarized Developer ID' in assessment.stdout + assessment.stderr,
            f'Gatekeeper did not confirm Notarized Developer ID for {kind}')


def digest(path):
    sha = hashlib.sha256()
    with path.open('rb') as data:
        for chunk in iter(lambda: data.read(1024 * 1024), b''):
            sha.update(chunk)
    return sha.hexdigest()


def public_entry(scratch):
    feed = scratch / 'catalog.json'
    download(CATALOG, feed, 256 * 1024, 50)
    data = json.loads(feed.read_bytes())
    require(data.get('schemaVersion') == 1, 'Unexpected public catalog schema')
    require(not any(entry.get('id') == PLUGIN_ID for entry in data['plugins']),
            'Deepgram must not appear in the catalog used by older app versions')
    matches = [entry for entry in data.get('hostPlugins', []) if entry.get('id') == PLUGIN_ID]
    require(len(matches) == 1, 'Deepgram is not yet present exactly once in the public catalog')
    entry = matches[0]
    require(entry['name'] == 'Deepgram' and entry['architecture'] == 'arm64' and
            set(entry['models']) == {'nova-2', 'nova-3'} and entry['destination'] == DESTINATION and
            SEMVER.fullmatch(entry['version']) and SHA256.fullmatch(entry['sha256']) and
            1 <= entry['bytes'] <= 16 * 1024 * 1024, 'Unexpected Deepgram public catalog metadata')
    return entry


def read_key(stdin):
    value = sys.stdin.buffer.readline(4098).rstrip(b'\r\n') if stdin else os.environ.pop(KEY_VAR, '').encode()
    require(1 <= len(value) <= 4096 and all(33 <= byte <= 126 for byte in value),
            'Supply a real Deepgram key as a single line on stdin or via DEEPGRAM_API_KEY')
    return value


def absent(path):
    return not os.path.lexists(path)


class Guest:
    def __init__(self, native):
        self.native = native
        self.profile = Path.home() / 'Library/Application Support' / APP_ID
        self.pid = None
        self.executable = None
        self.install = None
        self.env = {k: v for k, v in os.environ.items() if k != KEY_VAR and not k.startswith(
            ('EXACTWHISPER_QA_', 'EXACTWHISPER_RELEASE_QA_', 'DYLD_', 'DITTO', 'HTTP_PROXY',
             'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy', 'CURL_CA_BUNDLE', 'SSL_CERT_'))}
        self.env['EXACTWHISPER_DESKTOP_QA'] = '1'

    def ax(self, action, *args, target=True, check=True, data=None):
        env = self.env.copy()
        if target:
            require(self.pid is not None, 'No harness-owned release app')
            env['EXACTWHISPER_RELEASE_QA_PID'] = str(self.pid)
            env['EXACTWHISPER_RELEASE_QA_EXECUTABLE'] = self.executable
        result = command(self.native, action, *((APP_ID,) if target else ()), *map(str, args),
                         check=False, env=env, input=data)
        require(not check or not result.returncode, f'NativeQA {action} failed (exit {result.returncode})')
        return result.stdout.decode(errors='replace').strip() if not result.returncode else ''

    def process(self):
        parts = self.ax('releaseProcess', target=False).splitlines()
        require(not parts or len(parts) == 2, 'Unexpected release process response')
        return (int(parts[0]), parts[1]) if parts else None

    def tree(self):
        return self.ax('dump', 24).split('\n  AXMenuBar', 1)[0]

    def see(self, *markers, timeout=20):
        return wait_for(lambda: self.match(markers), f'Missing UI markers: {markers}', timeout)

    def match(self, markers):
        page = self.tree()
        return page if all(marker in page for marker in markers) else None

    def foreground(self):
        if self.ax('front', target=False) != APP_ID:
            self.ax('activate')
        wait_for(lambda: self.ax('front', target=False) == APP_ID, 'Release app did not come to the front')

    def press(self, control):
        try:
            self.ax('perform', control)
        except AssertionError:
            self.foreground()
            self.ax('click', control)

    def key(self, code, flags=0):
        self.foreground()
        self.ax('releaseKey', code, flags)

    @contextmanager
    def clean_profile(self):
        """Preserve both the previous profile and the run's data/Keychain references."""
        parent = self.profile.parent
        require(parent.is_dir() and parent.resolve() == parent, 'Invalid Application Support directory')
        lock = parent / f'.{APP_ID}.release-qa.lock'
        lock.mkdir(mode=0o700)
        archive = None
        original = None
        saved_preferences = None
        moved = False
        created = False
        try:
            require(not self.process() and absent(APP), 'Quit and remove any existing release app before QA; nothing was replaced')
            require(absent(self.profile) or (self.profile.is_dir() and not self.profile.is_symlink()),
                    'Existing profile must be a regular directory')
            preferences = command('/usr/bin/defaults', 'export', APP_ID, '-', check=False)
            if preferences.returncode == 0:
                plistlib.loads(preferences.stdout)
                saved_preferences = preferences.stdout
            else:
                require(b'does not exist' in preferences.stderr, 'Could not read existing release preferences')
            archive = Path(tempfile.mkdtemp(prefix=f'.{APP_ID}.release-qa-', dir=parent))
            print(f'Guest profile archive: {archive}', flush=True)
            original = archive / 'original-profile'
            if saved_preferences is not None:
                (archive / 'original-preferences.plist').write_bytes(saved_preferences)
            # Creating an empty root stops the production app from migrating a legacy profile.
            if not absent(self.profile):
                self.profile.rename(original)
                moved = True
            self.profile.mkdir(mode=0o700)
            created = True
            yield
        finally:
            if moved or created:
                # NSWorkspace can briefly retain an app whose translocated bundle has disappeared.
                old_pid_gone = self.pid is None or command('/bin/kill', '-0', str(self.pid), check=False).returncode != 0
                require(old_pid_gone and not APP.exists(), f'Release still running or installed; original profile remains at {original}')
                if created:
                    self.profile.rename(archive / 'test-profile')
                if moved:
                    original.rename(self.profile)
                if saved_preferences is not None:
                    command('/usr/bin/defaults', 'import', APP_ID, '-', input=saved_preferences)
            lock.rmdir()

    def stage_candidate(self, args, scratch):
        name = f'ExactWhisper-{args.version}-arm64.dmg'
        url = f'https://github.com/{OWNER}/releases/download/v{args.version}/{name}'
        dmg = scratch / name
        if args.local_dmg:
            require(args.local_dmg.is_file(), 'Local candidate DMG is missing')
            shutil.copyfile(args.local_dmg, dmg)  # Independent of any already mounted image.
        else:
            download(url, dmg, 100 * 1024 * 1024, 180)
        require(not args.sha256 or digest(dmg) == args.sha256, 'App DMG SHA-256 does not match the release pin')
        self.ax('releaseQuarantine', dmg, url, target=False)
        require(text('/usr/bin/xattr', '-p', QUARANTINE, dmg), 'DMG is not quarantined')
        command('/usr/bin/codesign', '--verify', '--strict', '-R', signer(f'{APP_ID}.dmg'), dmg)
        verify_staple_if_available(dmg)
        require(text('/usr/sbin/spctl', '--status') == 'assessments enabled', 'Gatekeeper assessments must be enabled')
        gatekeeper('open', dmg, '--context', 'context:primary-signature')
        print('PASS DMG SHA-256:', digest(dmg), '(pinned)' if args.sha256 else '(local candidate)', flush=True)
        return dmg, url

    def install_app(self, args, scratch):
        dmg, url = self.stage_candidate(args, scratch)
        mount = scratch / 'mounted'
        command('/usr/bin/hdiutil', 'attach', '-readonly', '-nobrowse', '-noautoopen', '-mountpoint', mount, dmg,
                timeout=60)
        try:
            require((mount / 'Applications').readlink() == APP.parent, 'DMG Applications alias is missing or wrong')
            bundled = mount / APP.name
            info = plistlib.loads((bundled / 'Contents/Info.plist').read_bytes())
            require(info.get('CFBundleIdentifier') == APP_ID and info.get('CFBundleDisplayName') == APP.stem and
                    info.get('CFBundleExecutable') == APP.stem and info.get('CFBundleShortVersionString') == args.version and
                    (not args.build or info.get('CFBundleVersion') == args.build), 'Unexpected release bundle identity or version')
            require(info.get('ExactWhisperPluginRepository') == OWNER and info.get('ExactWhisperPluginCatalogURL') == CATALOG,
                    'App is not configured for the public plugin catalog')
            executable = bundled / 'Contents/MacOS' / APP.stem
            require(not list(executable.parent.glob('*.debug.dylib')) and
                    b'EXACTWHISPER_QA_CATALOG_PORT' not in executable.read_bytes(), 'Refusing a Debug build')
            require(absent(APP), 'An app appeared in Applications; refusing to replace it')
            # Copy the mounted bundle as for a drag install, retaining all macOS metadata.
            # Reserve the exact destination so ditto cannot merge with another install.
            APP.mkdir()
            state = APP.stat()
            self.install = state.st_dev, state.st_ino
            command('/usr/bin/ditto', '--qtn', bundled, APP, timeout=60)
            if not text('/usr/bin/xattr', '-p', QUARANTINE, APP, check=False):
                self.ax('releaseQuarantine', APP, url, target=False)
            require(text('/usr/bin/xattr', '-p', QUARANTINE, APP), 'Installed app lost its quarantine')
            command('/usr/bin/codesign', '--verify', '--deep', '--strict', '-R', signer(APP_ID), APP)
            verify_staple_if_available(APP)
            command('/usr/bin/syspolicy_check', 'distribution', APP, timeout=60)
            gatekeeper('execute', APP)
            print('PASS drag-equivalent copy and Gatekeeper assessment:', args.version, info['CFBundleVersion'], flush=True)
        finally:
            command('/usr/bin/hdiutil', 'detach', mount, timeout=30)

    def launch(self):
        require(not self.process(), 'Refusing to open over an already-running release app')
        print('Opening through LaunchServices. If macOS shows its normal first-open confirmation, choose Open in the guest.',
              flush=True)
        command('/usr/bin/open', APP, env=self.env, timeout=30)
        def started():
            if process := self.process():
                pid, path = process
                require(path == str(APP_BINARY) or TRANSLOCATION.fullmatch(path), 'Unexpected release executable path')
                require(digest(Path(path)) == digest(APP_BINARY), 'Running app differs from the installed release')
                return pid, path
            return None
        self.pid, self.executable = wait_for(started,
            'First launch did not complete; inspect Gatekeeper in the guest (no override)', 90)
        print('PASS LaunchServices launched the verified release' +
              (' (macOS App Translocation).' if self.executable != str(APP_BINARY) else ' from Applications.'), flush=True)
        page = self.see('settings.section.workflows', 'settings.section.plugins', 'settings.section.transcribeFile', timeout=90)
        self.foreground()
        if 'Get Started' not in page:
            # First-launch sheet and the Settings window may not appear in the same run-loop turn.
            try:
                page = self.see('Get Started', 'Not Now', timeout=4)
            except AssertionError:
                pass
        if 'Get Started' in page:
            self.see('Microphone', 'Paste at cursor', 'Not Now')
            self.press('Not Now')
            wait_for(lambda: 'Not Now' not in self.tree(), 'Onboarding sheet did not close')
            self.see('Dictation shortcuts')
            print('PASS first-run onboarding and Settings; no microphone or paste permission requested.', flush=True)
        else:
            self.press('settings.section.general')
            self.see('Dictation controls', 'Permissions')
            print('PASS Settings opened; no onboarding sheet (existing guest permission state, not reset).', flush=True)

    def remove_test_key(self):
        connection = self.connection()
        if not connection or not (reference := connection.get('tokenReference')):
            return
        item = ('-s', APP_ID, '-a', str(uuid.UUID(reference)).upper())
        removed = command('/usr/bin/security', 'delete-generic-password', *item, check=False, env=self.env)
        remaining = command('/usr/bin/security', 'find-generic-password', *item, check=False, env=self.env)
        require(removed.returncode in (0, 44) and remaining.returncode == 44, 'Guest test key remains in Keychain')
        print('PASS removed the temporary guest Keychain item.', flush=True)

    def cleanup_app(self):
        if self.install is None:
            return
        process = self.process()
        if process:
            require(process == (self.pid, self.executable), 'Unrecognized process; not quitting it or deleting its app')
            self.ax('releaseQuit')
            # During App Translocation teardown NSWorkspace can briefly report a process
            # without a usable executable URL. Wait on the exact PID checked above instead.
            wait_for(lambda: command('/bin/kill', '-0', str(self.pid), check=False).returncode != 0,
                     'Release app did not quit; preserving the install', 30)
        state = APP.lstat()
        require(not APP.is_symlink() and (state.st_dev, state.st_ino) == self.install,
                'Install no longer belongs to this run; refusing to remove it')
        shutil.rmtree(APP)

    @property
    def settings(self):
        return self.profile / 'Settings.json'

    def connection(self):
        if not self.settings.exists():
            return None
        items = json.loads(self.settings.read_bytes())['connections']
        return next((item for item in items if item.get('manifest', {}).get('id') == PLUGIN_ID), None)

    def discover(self, entry):
        self.press('settings.section.plugins')
        detail = f'catalog.detail.{PLUGIN_ID.upper()}'
        action = f'catalog.install.{PLUGIN_ID.upper()}'
        self.see(detail, timeout=70)
        self.press(detail)
        # Assert Official on the detail page, not from another plugin's badge in the grid.
        self.see('plugins.detail.title', 'Deepgram', 'Official', 'Network', DESTINATION, action)
        require(self.connection() is None, 'Deepgram was already installed before explicit Install')
        self.press(action)
        item = wait_for(self.connection, 'Public Deepgram install did not finish', 195)
        self.see('Plugin installed.')
        manifest = item['manifest']
        require(item['kind'] == 'plugin' and item['catalogVersion'] == entry['version'] and
                item['catalogSHA256'] == entry['sha256'] and not item.get('tokenReference') and
                manifest['destination'] == DESTINATION and manifest['models'] == entry['models'],
                'Installed Deepgram metadata differs from the public catalog')
        path = self.profile / 'Plugins/Catalog' / str(uuid.UUID(item['id'])) / 'plugin'
        require(Path(manifest['executable']) == path and path.resolve(strict=True) == path and
                path.stat().st_size == entry['bytes'] and digest(path) == entry['sha256'],
                'Installed Deepgram worker path, size or SHA-256 differs from the catalog')
        # The release command separately verifies Apple notarization on the downloaded asset.
        command('/usr/bin/codesign', '--verify', '--strict', '-R',
                signer(f'{APP_ID}.plugin.{PLUGIN_ID}'), path, timeout=60)
        self.press('plugins.detail.back')
        self.see('plugins.tab.installed')
        self.foreground()
        self.ax('click', 'plugins.tab.installed')
        installed_detail = f"plugins.detail.{item['id'].upper()}"
        self.see('Installed Plugins', installed_detail)
        self.press(installed_detail)
        self.see('plugins.detail.title', 'Deepgram', 'Official', f"Catalog · {entry['version']}")
        print(f"PASS public Discover and Installed: Official Deepgram {entry['version']} SHA-256 {entry['sha256']}", flush=True)

    def configure_key(self, key):
        if 'deepgram.addKey' in self.tree():
            self.press('deepgram.addKey')
        self.see('deepgram.key', 'deepgram.saveKey')
        self.foreground()
        self.ax('click', 'deepgram.key')
        self.ax('releaseSetKey', data=key)
        wait_for(lambda: self.ax('enabled', 'deepgram.saveKey') == 'true', 'Secure key input did not reach SwiftUI')
        self.press('deepgram.saveKey')
        self.see('deepgram.keySaved', 'API key saved.')
        ref = str(uuid.UUID(self.connection()['tokenReference'])).upper()
        # No -w/-g: check only whether the item exists, never read its password.
        command('/usr/bin/security', 'find-generic-password', '-s', APP_ID, '-a', ref, env=self.env)
        require(key not in self.settings.read_bytes(), 'Settings contain the plaintext API key')
        print('PASS secure key setup; key is in the guest Keychain, not Settings.', flush=True)

    def file_checks(self, scratch):
        wav = scratch / 'synthetic-speech.wav'
        command('/usr/bin/say', '-v', 'Samantha', '--file-format=WAVE', '--data-format=LEI16@16000',
                '-o', wav, PHRASE, timeout=30)
        original = wav.read_bytes()
        require(is_wav(original) and len(original) < 1_000_000, 'Could not synthesize the test WAV')
        history = self.profile / 'History/History.json'
        baseline_history = history.read_bytes() if history.exists() else None
        self.press('settings.section.transcribeFile')
        self.see('file.choose', 'file.transcribe', 'Apple Speech')
        require(self.ax('enabled', 'file.transcribe') == 'false', 'Transcribe is enabled before selecting a file')
        self.press('file.choose')
        self.see('open-panel')
        self.key(5, 1179648)  # Command–Shift–G in the file chooser.
        self.see('PathTextField')
        self.ax('set', 'PathTextField', wav)
        time.sleep(.45)  # Allow the native path sheet to resolve its selection before Return.
        self.key(36)
        wait_for(lambda: self.ax('enabled', 'OKButton', check=False) == 'true', 'File chooser did not resolve the WAV')
        self.press('OKButton')
        self.see(f'file.selected | {wav.name}')
        for model, language in ((NOVA3, 'Automatic / Multilingual'), (NOVA2, 'Automatic / English & Spanish')):
            self.foreground()
            wait_for(lambda: self.ax('enabled', 'file.engine', check=False) == 'true', 'Engine menu not ready')
            # On this VM Apple Speech may not be ready, so the same ID can be a Menu instead of a Picker.
            self.ax('choose', 'file.engine', model)
            self.see(f'file.engine | {model}', language, 'file.uploadNotice', DESTINATION)
            wait_for(lambda: self.ax('enabled', 'file.transcribe') == 'true', f'{model} is not ready')
            self.press('file.transcribe')  # One explicit upload to the displayed HTTPS endpoint.

            def completed():
                page = self.tree()
                if 'Transcription complete.' not in page:
                    require(not any(marker in page for marker in ('Error:', 'No speech was found in this file.')),
                            f'{model} provider or file processing failed (see guest Settings)')
                    return None
                transcript = next((line.split('file.transcript | ', 1)[1] for line in page.splitlines()
                                   if 'file.transcript | ' in line), '')
                words = set(re.findall(r'[a-z]+', transcript.lower()))
                require({'meeting', 'tomorrow'}.issubset(words) and model in page,
                        f'{model} did not return the expected synthetic speech')
                return True

            wait_for(completed, f'{model} did not complete the live file transcription', 85)
            require(wav.read_bytes() == original, 'The source WAV changed')
            require((history.read_bytes() if history.exists() else None) == baseline_history, 'File changed dictation History')
            require(not list((self.profile / 'Recovery').iterdir()) and not list((self.profile / 'Working').iterdir()),
                    'File left a Recovery item or a temporary WAV')
            self.press('file.clear')
            self.see('Transcript cleared.', f'file.selected | {wav.name}', f'file.engine | {model}')
            require('file.transcript' not in self.tree(), 'Clear left a transcript')
            print(f'PASS {model}: live HTTPS transcription, source unchanged, result and working audio cleared.', flush=True)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--native', type=Path, required=True, help='Guest-local compiled NativeQA.swift (not the app)')
    parser.add_argument('--version', required=True, help='App release version, e.g. 0.2.2')
    parser.add_argument('--build', help='Expected app build number')
    parser.add_argument('--sha256', help='Expected app release SHA-256 (required for public mode)')
    parser.add_argument('--local-dmg', type=Path, help='Unpublished DMG: run candidate first-launch checks only')
    parser.add_argument('--key-stdin', action='store_true', help='Read a real API key from stdin instead of DEEPGRAM_API_KEY')
    args = parser.parse_args()
    if not SEMVER.fullmatch(args.version) or (args.build and not re.fullmatch(r'[1-9][0-9]*', args.build)):
        parser.error('Use a numeric app version and build number')
    if (args.sha256 and not SHA256.fullmatch(args.sha256)) or (not args.local_dmg and not args.sha256):
        parser.error('Public mode requires the 64-character lowercase release SHA-256')
    if args.local_dmg and args.key_stdin:
        parser.error('First launch does not use a Deepgram key')
    return args


def main():
    args = parse_args()
    require_guest()
    key = None if args.local_dmg else read_key(args.key_stdin)
    os.environ.pop(KEY_VAR, None)  # Do not pass the key to curl, open, or other child processes.
    os.umask(0o077)
    guest = Guest(args.native.resolve(strict=True))
    # A release-only command validates the updated helper and guest before any install change.
    require(not guest.process(), 'Quit any running release app before QA')
    require(guest.ax('trusted', target=False) == 'true', 'Grant the compiled NativeQA Accessibility inside the guest')
    with tempfile.TemporaryDirectory(prefix='exactwhisper-public-dmg-') as directory:
        scratch = Path(directory)
        entry = None if args.local_dmg else public_entry(scratch)
        with guest.clean_profile():
            try:
                guest.install_app(args, scratch)
                guest.launch()
                if entry is None:
                    print('PASS unpublished candidate first launch only; public Discover and Deepgram were not tested.', flush=True)
                else:
                    guest.discover(entry)
                    guest.configure_key(key)
                    guest.file_checks(scratch)
            finally:
                try:
                    guest.remove_test_key()
                finally:
                    guest.cleanup_app()
    print('PASS removed the test app and restored original guest profile and preferences.', flush=True)


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    try:
        main()
    except (AssertionError, OSError, ValueError, plistlib.InvalidFileException) as error:
        sys.exit(f'Public DMG QA failed: {error}')
