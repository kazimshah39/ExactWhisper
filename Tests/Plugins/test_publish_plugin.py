"""Test plugin publishing against a local Git remote and simulated release downloads."""
import argparse
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import plugin_catalog as catalog

ID = 'e8b67f38-10e4-4e93-a26d-bde1d541c250'
OTHER = '61d6bab4-98bc-406a-b0fe-698df6d58419'
VERSION = '1.0.3'
ASSET = f'{ID}-{VERSION}-arm64'
REPO = Path(__file__).resolve().parents[2]


class PublishTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)
        self.remote = self.work / 'remote'
        self.repo = self.work / 'author'
        catalog.run('git', 'init', '--quiet', '--bare', str(self.remote))
        catalog.run('git', 'init', '--quiet', str(self.repo))
        recipe = self.repo / catalog.LOCAL_RECIPES[ID]
        recipe.parent.mkdir(parents=True)
        for name in ('LICENSE', 'README.md'):
            (recipe.parent / name).write_text(name)
        source_path = Path('PluginRegistry/community-v1') / f'{ID}.json'
        (self.repo / source_path).parent.mkdir()
        (self.repo / source_path).write_bytes((REPO / source_path).read_bytes())
        feed = self.repo / catalog.FEED
        feed.parent.mkdir()
        self.before = catalog.read_feed((REPO / catalog.FEED).read_bytes())
        self.before.pop(ID, None)
        feed.write_bytes(catalog.feed_bytes(self.before))
        self.git('add', '.')
        self.git('commit', '-m', 'Reviewed source')
        self.git('push', str(self.remote), 'HEAD:refs/heads/main')
        self.revision = self.git('rev-parse', 'HEAD')
        self.args = argparse.Namespace(entry=ID, version=VERSION, revision=self.revision,
                                       identity='test', notary_profile='test', binary=self.work / 'unsigned')
        self.info = None
        self.events = []
        self.corrupt = False
        self.unsigned = b'local fixture for SHA-256 checks, not executable'
        self.args.binary.write_bytes(self.unsigned)
        for name, value in [('REMOTE', str(self.remote)), ('gh', self.gh), ('public_fetch', self.download),
                            ('package', self.package), ('audit_release', self.audit)]:
            stub = patch.object(catalog, name, value)
            stub.start()
            self.addCleanup(stub.stop)

    def git(self, *args):
        return catalog.run('git', '-C', str(self.repo), '-c', 'user.name=QA', '-c', 'user.email=qa@example.invalid', *args)

    def live(self):
        return catalog.read_feed(catalog.run('git', '--git-dir', str(self.remote), 'show',
                                            f'refs/heads/main:{catalog.FEED}').encode())

    def gh(self, group, action, tag, *args):
        assert group == 'release'
        if action == 'view':
            if self.info is None:
                raise catalog.subprocess.CalledProcessError(1, 'gh', output='release not found')
            return json.dumps(self.info)
        self.events.append(action)
        if action == 'create':
            assert '--draft' in args and '--latest=false' in args and '--verify-tag' in args
            self.info = dict(tagName=tag, isDraft=True, isPrerelease=False, assets=[])
        elif action == 'upload':
            for arg in args:
                p = Path(arg)
                self.info['assets'].append(dict(name=p.name, state='uploaded',
                                                digest='sha256:' + hashlib.sha256(p.read_bytes()).hexdigest()))
        elif action == 'download':
            (Path(args[args.index('--dir') + 1]) / ASSET).write_bytes(self.unsigned)
        elif action == 'edit':
            assert '--latest=false' in args
            self.info['isDraft'] = False
        return ''

    def package(self, args, _):
        self.events.append('package')
        (args.out / ASSET).write_bytes(args.binary.read_bytes())

    def audit(self, _feed, _paths, _root):
        self.events.append('audit')

    def download(self, url, path, _limit):
        if url == catalog.FEED_URL:
            self.events.append('read-live')
            path.write_bytes(catalog.feed_bytes(self.live()))
        else:
            self.events.append('public-download')
            assert self.info and not self.info['isDraft']
            path.write_bytes(b'wrong bytes' if self.corrupt else self.unsigned)

    def test_verifies_public_download_before_listing_and_resumes(self):
        self.corrupt = True
        with self.assertRaisesRegex(ValueError, 'public download differs'):
            catalog.publish(self.args)
        self.assertEqual(self.live(), self.before)
        self.assertEqual(self.events, ['package', 'audit', 'create', 'upload', 'edit', 'public-download'])
        self.events.clear()
        self.corrupt = False
        catalog.publish(self.args)
        after = self.live()
        self.assertEqual(after[ID]['version'], VERSION)
        self.assertEqual(after[OTHER], self.before[OTHER])
        raw = json.loads(catalog.feed_bytes(after))
        self.assertEqual(raw['hostPlugins'], [after[ID]])
        self.assertEqual(raw['plugins'], json.loads(catalog.feed_bytes(self.before))['plugins'])
        raw['plugins'].append(raw['hostPlugins'].pop())
        with self.assertRaisesRegex(ValueError, 'Wrong catalog section'):
            catalog.read_feed(json.dumps(raw).encode())
        self.assertEqual(self.events, ['public-download', 'audit', 'read-live'])
        self.events.clear()
        catalog.publish(self.args)
        self.assertEqual(self.live(), after)
        self.assertEqual(self.events, ['public-download', 'audit', 'read-live'])

    def test_old_version_is_rejected_before_build_or_upload(self):
        catalog.publish(self.args)
        before = self.live()
        self.events.clear()
        self.info = None
        self.args.version = '1.0.2'
        with self.assertRaisesRegex(ValueError, 'Use a new version'):
            catalog.publish(self.args)
        self.assertEqual(self.live(), before)
        self.assertEqual(self.events, [])


if __name__ == '__main__':
    unittest.main()
