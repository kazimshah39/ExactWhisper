#!/usr/bin/env python3
"""Validate, package, audit, or explicitly publish a reviewed ExactWhisper plugin."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
from urllib.parse import urlsplit
from uuid import UUID

TEAM = 'FF33RHF3AX'
MAX_BINARY = 16 * 1024 * 1024
MAX_FEED = 256 * 1024
SOURCE_KEYS = {'id', 'name', 'author', 'summary', 'models', 'destination', 'requirements',
               'minimumMacOS', 'architecture', 'sourceDirectory'}
RESERVED = {'718ea428-8f3c-4a06-a00a-000000000001', '718ea428-8f3c-4a06-a00a-000000000002'}
DEVELOPER_EXAMPLES = {'4a4f28f0-680c-4248-9238-a8a9aaad941d'}
REPOSITORY = 'kazimshah39/ExactWhisper'
REMOTE = f'https://github.com/{REPOSITORY}.git'
FEED = 'PluginRegistry/full-models/catalog-v1.json'
FEED_URL = f'https://raw.githubusercontent.com/{REPOSITORY}/main/{FEED}'
# These plugins need explicit host support. Old hosts only read the plugins array.
HOST_PLUGINS = {'e8b67f38-10e4-4e93-a26d-bde1d541c250'}
# Run only reviewed first-party recipes on the signing Mac. Build community code elsewhere.
LOCAL_RECIPES = {
    '156b8506-fd90-481b-ad38-49d1eb6b2890': 'PluginRegistry/plugins/openai-compatible/build.sh',
    'e8b67f38-10e4-4e93-a26d-bde1d541c250': 'PluginRegistry/plugins/deepgram/build.sh',
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def text(value, maximum):
    return isinstance(value, str) and 1 <= len(value.encode()) <= maximum and all(
        ord(ch) >= 32 and not 127 <= ord(ch) <= 159 for ch in value)


def version(value):
    require(isinstance(value, str) and re.fullmatch(r'(0|[1-9][0-9]{0,3})(\.(0|[1-9][0-9]{0,3})){2}', value),
            'Expected a numeric major.minor.patch version')
    return tuple(map(int, value.split('.')))


def source(path, root):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 16_384, f'{path}: invalid entry file')
    entry = json.loads(path.read_bytes())
    require(isinstance(entry, dict) and entry.keys() == SOURCE_KEYS, f'{path}: expected only the source entry fields')
    identifier = entry['id']
    require(isinstance(identifier, str) and str(UUID(identifier)) == identifier and identifier not in RESERVED and
            path.stem == identifier, f'{path}: filename must match the canonical, non-reserved UUID')
    for name, limit in [('name', 200), ('author', 160), ('summary', 500), ('requirements', 600)]:
        require(text(entry[name], limit), f'{path}: invalid {name}')
    models = entry['models']
    require(isinstance(models, list) and 1 <= len(models) <= 32 and all(text(m, 200) for m in models) and
            len(set(models)) == len(models), f'{path}: invalid model list')
    major, minor, patch = version(entry['minimumMacOS'])
    require(major >= 26 and minor <= 99 and patch <= 99 and entry['architecture'] == 'arm64', f'{path}: incompatible target')
    destination = entry['destination']
    if destination is not None:
        require(text(destination, 2048) and destination.isascii() and not any(c.isspace() for c in destination),
                f'{path}: invalid destination')
        url = urlsplit(destination)
        require(destination.startswith('https://') and url.hostname and url.path.startswith('/') and
                not any(c in destination for c in ('?', '#', '\\')) and url.username is None and url.password is None and
                (url.port is None or 1 <= url.port <= 65535), f'{path}: use a full HTTPS destination without credentials, query or fragment')
    directory = entry['sourceDirectory']
    require(isinstance(directory, str) and re.fullmatch(r'[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*', directory) and
            all(p not in ('.', '..') for p in directory.split('/')), f'{path}: invalid source directory')
    repo_dir = root / directory
    require(repo_dir.is_dir() and repo_dir.resolve() == repo_dir and all(
        (repo_dir / name).is_file() and not (repo_dir / name).is_symlink() for name in ('README.md', 'LICENSE')),
        f'{path}: source needs regular README.md and LICENSE files under the project')
    return entry


def validate(root):
    directory = root / 'PluginRegistry/community-v1'
    require(directory.is_dir() and directory.resolve() == directory, 'Missing or redirected source registry folder')
    entries = [source(path, root) for path in sorted(directory.glob('*.json'))]
    require(len(entries) <= 100 and len({e['id'] for e in entries}) == len(entries), 'Too many or duplicate entries')
    print(f'Validated {len(entries)} source-only submissions; no contributor code was run.')


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout.strip()


def package(args, root):
    entry = source(args.entry, root)
    require(args.qa or entry['id'] not in DEVELOPER_EXAMPLES, 'Developer examples are local QA fixtures, not public releases')
    version(args.version)
    require(args.binary.is_file() and not args.binary.is_symlink() and args.binary.stat().st_size <= MAX_BINARY,
            'Expected a regular reviewed executable within the size limit')
    require(run('/usr/bin/lipo', '-archs', str(args.binary)) == 'arm64', 'Expected a standalone Apple Silicon executable')
    details = run('/usr/bin/file', '-b', str(args.binary))
    require('Mach-O 64-bit executable arm64' in details, 'Not a standalone arm64 Mach-O executable')
    dependencies = run('/usr/bin/otool', '-L', str(args.binary)).splitlines()[1:]
    require(all(line.strip().startswith(('/usr/lib/', '/System/Library/')) for line in dependencies),
            'Do not ship plugins that depend on non-system dynamic libraries')
    identifier = f'com.kazim.exactwhisper.plugin.{entry["id"]}'
    asset = f'{entry["id"]}-{args.version}-arm64'
    tag = f'plugin-{entry["id"]}-v{args.version}'
    args.out.mkdir(parents=True, exist_ok=True)
    require(not (args.out / asset).exists(), 'Use a clean output directory or a new version; asset already exists')
    with tempfile.TemporaryDirectory(dir=args.out) as workspace:
        binary = Path(workspace) / asset
        shutil.copyfile(args.binary, binary)
        binary.chmod(0o755)
        # A local QA run is allowed to sign but cannot produce public release metadata.
        run('/usr/bin/codesign', '--force', '--options', 'runtime', '--identifier', identifier,
            '--timestamp=none' if args.qa else '--timestamp', '--sign', args.identity, str(binary))
        signer = run('/usr/bin/codesign', '-dvv', str(binary))
        require(f'TeamIdentifier={TEAM}' in signer and 'Authority=Developer ID Application:' in signer,
                'Must use ExactWhisper’s Developer ID Application certificate')
        run('/usr/bin/codesign', '--verify', '--strict', str(binary))
        if not args.qa:
            require(args.notary_profile, 'Public artifacts require --notary-profile')
            archive = Path(workspace) / (asset + '.zip')
            run('/usr/bin/ditto', '-c', '-k', '--keepParent', str(binary), str(archive))
            result = json.loads(run('/usr/bin/xcrun', 'notarytool', 'submit', str(archive), '--wait', '--timeout', '20m',
                                    '--keychain-profile', args.notary_profile, '--output-format', 'json'))
            require(result.get('status') == 'Accepted', f'Notarization was not accepted: {result.get("id", "unknown submission")}')
            (args.out / (asset + '.notary.json')).write_text(json.dumps(result, indent=2) + '\n')
        release = release_metadata(entry, args.version, binary)
        if args.qa:
            if entry['id'] in HOST_PLUGINS:
                output = feed_bytes({entry['id']: release})
            else:
                output = (json.dumps({'schemaVersion': 1, 'plugins': [release]}, indent=2) + '\n').encode()
        else:
            entries = {}
            if args.previous_feed:
                require(args.previous_feed.stat().st_size <= MAX_FEED, 'Invalid previous feed')
                entries = read_feed(args.previous_feed.read_bytes())
                check_catalog_slot(entries, entry['id'], args.version)
            entries[entry['id']] = release
            output = feed_bytes(entries)
        shutil.move(binary, args.out / asset)
        (args.out / ('qa-catalog.json' if args.qa else 'catalog-v1.json')).write_bytes(output)
    print(f'{"QA only" if args.qa else "Ready for maintainer review"}: {tag}, asset {asset}. Nothing published.')


def read_feed(data):
    require(len(data) <= MAX_FEED, 'Oversized release feed')
    contents = json.loads(data)
    require(isinstance(contents, dict) and {'schemaVersion', 'plugins'} <= contents.keys() <=
            {'schemaVersion', 'plugins', 'hostPlugins'} and type(contents['schemaVersion']) is int and
            contents['schemaVersion'] == 1, 'Invalid release feed')
    indexed = {}
    for bucket in ('plugins', 'hostPlugins'):
        entries = contents.get(bucket, [])
        require(isinstance(entries, list) and len(indexed) + len(entries) <= 100, 'Invalid release entry count')
        for entry in entries:
            require(isinstance(entry, dict) and isinstance(entry.get('id'), str), 'Invalid release entry')
            identifier = entry['id']
            require(str(UUID(identifier)) == identifier and identifier not in indexed and identifier not in DEVELOPER_EXAMPLES,
                    'Unexpected, duplicate or developer-only release ID')
            require((identifier in HOST_PLUGINS) == (bucket == 'hostPlugins'), 'Wrong catalog section for plugin')
            version(entry['version'])
            indexed[identifier] = entry
    require(indexed, 'Invalid release entry count')
    return indexed


def audit_release(feed, packages, root):
    require(feed.is_file() and feed.stat().st_size <= MAX_FEED, 'Missing or oversized release feed')
    for identifier, entry in read_feed(feed.read_bytes()).items():
        reviewed = source(root / 'PluginRegistry/community-v1' / f'{identifier}.json', root)
        metadata = {key: value for key, value in reviewed.items() if key != 'sourceDirectory'}
        require(entry.keys() == metadata.keys() | {'bytes', 'sha256', 'version'} and
                all(entry[key] == value for key, value in metadata.items()), f'{identifier}: feed differs from reviewed source')
        version(entry['version'])
        filename = f"{identifier}-{entry['version']}-arm64"
        matches = [path / filename for path in packages if (path / filename).is_file()]
        require(len(matches) == 1 and not matches[0].is_symlink(), f'{filename}: expected one regular artifact')
        binary = matches[0]
        size = binary.stat().st_size
        require(type(entry['bytes']) is int and 0 < size <= MAX_BINARY and size == entry['bytes'] and
                hashlib.sha256(binary.read_bytes()).hexdigest() == entry['sha256'], f'{filename}: size or SHA-256 mismatch')
        require(run('/usr/bin/lipo', '-archs', str(binary)) == 'arm64' and
                'Mach-O 64-bit executable arm64' in run('/usr/bin/file', '-b', str(binary)), f'{filename}: not an arm64 executable')
        details = run('/usr/bin/codesign', '-dv', '--verbose=4', str(binary))
        require(re.search(r'flags=0x[0-9a-f]+\([^)]*\bruntime\b', details), f'{filename}: missing hardened runtime')
        requirement = (f'identifier "com.kazim.exactwhisper.plugin.{identifier}" and anchor apple generic and '
                       f'certificate leaf[subject.OU] = "{TEAM}" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and '
                       'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and notarized')
        run('/usr/bin/codesign', '--verify', '--strict', '--check-notarization', '-R=' + requirement, str(binary))
        print(f"Verified {entry['name']} {entry['version']}: {size} bytes, SHA-256, publisher and notarization.")


def release_metadata(entry, version_text, binary):
    size = binary.stat().st_size
    require(0 < size <= MAX_BINARY, 'Invalid signed binary size')
    return {**{k: v for k, v in entry.items() if k != 'sourceDirectory'},
            'version': version_text, 'bytes': size, 'sha256': hashlib.sha256(binary.read_bytes()).hexdigest()}


def feed_bytes(entries):
    feed = {'schemaVersion': 1, 'plugins': [], 'hostPlugins': []}
    for key in sorted(entries):
        feed['hostPlugins' if key in HOST_PLUGINS else 'plugins'].append(entries[key])
    if not feed['hostPlugins']:
        del feed['hostPlugins']
    data = (json.dumps(feed, ensure_ascii=False, indent=2) + '\n').encode()
    read_feed(data)
    return data


def check_catalog_slot(entries, identifier, version_text, released=None):
    old = entries.get(identifier)
    if old is None or version(old['version']) < version(version_text):
        return False
    require(old == released, 'Discover already has this version with different metadata, or a newer version. Use a new version.')
    return True


def gh(*args):
    return run('gh', *args, '-R', REPOSITORY)


def release_info(tag):
    try:
        return json.loads(gh('release', 'view', tag, '--json', 'tagName,isDraft,isPrerelease,assets'))
    except subprocess.CalledProcessError as error:
        if error.output.strip() == 'release not found':
            return None
        raise


def public_fetch(url, path, limit):
    # No GitHub credentials, saved curl options or non-HTTPS redirects.
    run('/usr/bin/curl', '-q', '--fail', '--silent', '--show-error', '--location', '--proto', '=https',
        '--proto-redir', '=https', '--retry', '3', '--retry-all-errors', '--max-time', '30',
        '--max-filesize', str(limit), '--output', str(path), url)
    require(path.stat().st_size <= limit, 'Download exceeded the size limit')


def publish(args):
    identifier = args.entry
    require(str(UUID(identifier)) == identifier and identifier not in RESERVED | DEVELOPER_EXAMPLES,
            'Use a publishable source entry UUID')
    version(args.version)
    require(re.fullmatch(r'[0-9a-f]{40}', args.revision), 'Use the full reviewed commit SHA')
    require(os.uname().sysname == 'Darwin' and os.uname().machine == 'arm64', 'Run on the Apple Silicon release Mac')
    asset = f'{identifier}-{args.version}-arm64'
    tag = f'plugin-{identifier}-v{args.version}'
    asset_url = f'https://github.com/{REPOSITORY}/releases/download/{tag}/{asset}'
    with tempfile.TemporaryDirectory(prefix='exactwhisper-plugin-release-') as directory:
        work = Path(directory).resolve()
        repo = work / 'repo'
        run('git', 'init', '--quiet', str(repo))

        def git(*command):
            return run('git', '-C', str(repo), '-c', 'credential.helper=',
                       '-c', 'credential.helper=!gh auth git-credential', *command)

        def refresh_main():
            git('fetch', '--no-tags', REMOTE, 'refs/heads/main')
            git('merge-base', '--is-ancestor', args.revision, 'FETCH_HEAD')
            require(git('show', f'FETCH_HEAD:{entry_path}') == git('show', f'{args.revision}:{entry_path}'),
                    'Source listing changed on main. Release a newly reviewed revision instead.')
            return read_feed(git('show', f'FETCH_HEAD:{FEED}').encode())

        entry_path = f'PluginRegistry/community-v1/{identifier}.json'
        entries = refresh_main()
        archive = work / 'source.tar'
        src = work / 'source'
        src.mkdir()
        git('archive', '--format=tar', f'--output={archive}', args.revision)
        run('/usr/bin/tar', '-xf', str(archive), '-C', str(src))
        entry = source(src / entry_path, src)
        require(entry['id'] == identifier, 'Review entry does not match plugin ID')
        tag_ref = f'refs/tags/{tag}'
        refs = git('ls-remote', REMOTE, tag_ref).splitlines()
        if refs:
            require(refs == [f'{args.revision}\t{tag_ref}'], 'The release tag belongs to a different revision.')
        info = release_info(tag)
        if info:
            require(refs and info['tagName'] == tag and not info['isPrerelease'], 'Unexpected existing release')
        if not (info and not info['isDraft']):
            check_catalog_slot(entries, identifier, args.version)

        local = work / 'local'
        local.mkdir()
        if info and not info['isDraft']:
            published = next((a for a in info['assets'] if a['name'] == asset and a['state'] == 'uploaded'), None)
            require(published is not None and re.fullmatch(r'sha256:[a-f0-9]{64}', published.get('digest') or ''),
                    'Existing release is missing the completed asset or its GitHub checksum. Use a new version.')
            expected_digest = published['digest'][7:]
        else:
            names = {a['name'] for a in info['assets']} if info else set()
            if asset in names:
                gh('release', 'download', tag, '--pattern', asset, '--dir', str(local))
            else:
                binary = args.binary.absolute() if args.binary else work / 'unsigned'
                if not args.binary:
                    recipe = LOCAL_RECIPES.get(identifier)
                    require(recipe and (src / recipe).is_file(), 'Build the reviewed plugin separately and pass --binary.')
                    print(f'Building and testing {entry["name"]} from {args.revision}…', flush=True)
                    print(run('/bin/bash', str(src / recipe), str(binary)))
                package(argparse.Namespace(entry=src / entry_path, binary=binary, version=args.version,
                                           qa=False, identity=args.identity, notary_profile=args.notary_profile,
                                           previous_feed=None, out=local), src)
            release = release_metadata(entry, args.version, local / asset)
            only = work / 'verify.json'
            only.write_bytes(feed_bytes({identifier: release}))
            audit_release(only, [local], src)
            # Do not publish if a concurrent release has already taken this version or higher.
            check_catalog_slot(refresh_main(), identifier, args.version)
            if not refs:
                git('push', REMOTE, f'{args.revision}:{tag_ref}')
            if not info:
                gh('release', 'create', tag, '--verify-tag', '--draft', '--latest=false',
                   '--title', f'{entry["name"]} {args.version}', '--notes',
                   f'Built from `{args.revision}`. Install in ExactWhisper → Plugins → Discover.\n\n'
                   f'SHA-256: `{release["sha256"]}`')
            source_dir = src / entry['sourceDirectory']
            files = [local / asset, source_dir / 'LICENSE']
            notice = source_dir / 'NOTICE.md'
            if notice.is_file() and not notice.is_symlink():
                files.append(notice)
            missing = [str(path) for path in files if path.name not in names]
            if missing:
                gh('release', 'upload', tag, *missing)
            draft = release_info(tag)
            require(draft and draft['isDraft'] and any(a['name'] == asset and a['state'] == 'uploaded' and
                    a.get('digest') == f'sha256:{release["sha256"]}' for a in draft['assets']),
                    'GitHub draft does not contain the verified asset. Nothing was listed in Discover.')
            gh('release', 'edit', tag, '--verify-tag', '--draft=false', '--latest=false')
            expected_digest = release['sha256']

        print(f'Verifying the public download for {tag}…', flush=True)
        public = work / 'public'
        public.mkdir()
        binary = public / asset
        public_fetch(asset_url, binary, MAX_BINARY)
        release = release_metadata(entry, args.version, binary)
        require(release['sha256'] == expected_digest,
                'The public download differs from the expected artifact. Discover was not updated.')
        only = work / 'public-entry.json'
        only.write_bytes(feed_bytes({identifier: release}))
        audit_release(only, [public], src)

        for attempt in range(3):
            latest = refresh_main()
            if check_catalog_slot(latest, identifier, args.version, release):
                break
            latest[identifier] = release
            git('checkout', '--detach', '--force', 'FETCH_HEAD')
            (repo / FEED).write_bytes(feed_bytes(latest))
            git('add', '--', FEED)
            git('-c', 'user.name=ExactWhisper Releases', '-c', 'user.email=kazimshah39@users.noreply.github.com',
                'commit', '-m', f'List {entry["name"]} {args.version} in Discover')
            try:
                git('push', REMOTE, 'HEAD:refs/heads/main')
                break
            except subprocess.CalledProcessError as error:
                if attempt == 2 or not any(s in error.output for s in ('(fetch first)', '(non-fast-forward)')):
                    raise
        # The raw URL may lag behind the Git update. Do not claim Discover is ready until it serves the entry.
        for delay in (0, 2, 5, 10, 15):
            time.sleep(delay)
            live = public / 'catalog-v1.json'
            public_fetch(FEED_URL, live, MAX_FEED)
            if read_feed(live.read_bytes()).get(identifier) == release:
                print(f'Published {entry["name"]} {args.version} and verified its live Discover listing.\n{asset_url}')
                return
        raise ValueError('Release exists, but the public catalog has not caught up. Rerun this command to verify it.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    check = commands.add_parser('validate')
    check.add_argument('--root', type=Path, help='Check another checkout without running its code')
    pack = commands.add_parser('package')
    pack.add_argument('entry', type=Path)
    pack.add_argument('binary', type=Path)
    pack.add_argument('version')
    pack.add_argument('--identity', required=True)
    pack.add_argument('--notary-profile')
    pack.add_argument('--previous-feed', type=Path)
    pack.add_argument('--out', type=Path, required=True)
    pack.add_argument('--qa', action='store_true', help='Local signed fixture only, no public release metadata')
    audit = commands.add_parser('audit-release', help='Check the feed against the exact signed, notarized plugin files')
    audit.add_argument('feed', type=Path)
    audit.add_argument('packages', type=Path, nargs='+', help='Directories holding staged or downloaded executables')
    release = commands.add_parser('release', help='Publish one reviewed plugin to GitHub and Discover')
    release.add_argument('entry', help='Canonical UUID of the reviewed source entry')
    release.add_argument('version')
    release.add_argument('--revision', required=True, help='Full reviewed commit SHA already on public main')
    release.add_argument('--identity', required=True, help='Developer ID Application identity')
    release.add_argument('--notary-profile', required=True, help='notarytool Keychain profile name')
    release.add_argument('--binary', type=Path, help='Executable built separately from the reviewed revision')
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    try:
        if args.command == 'release':
            publish(args)
        elif args.command == 'validate':
            validate(args.root.resolve() if args.root else root)
        elif args.command == 'audit-release':
            audit_release(args.feed, args.packages, root)
        else:
            package(args, root)
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'{getattr(error, "output", "") or error}\n')


if __name__ == '__main__':
    main()
