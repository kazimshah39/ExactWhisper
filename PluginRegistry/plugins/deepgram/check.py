#!/usr/bin/env python3
"""Test the standalone executable against a fictional provider, without a real key or recording."""
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit
import wave

KEY = 'fictional-deepgram-test-key'
DESTINATION = 'https://api.deepgram.com/v1/listen'


def response(text):
    return json.dumps({'results': {'channels': [{'alternatives': [{'transcript': text}]}]}}).encode()


def main(production, loopback):
    audio = io.BytesIO()
    with wave.open(audio, 'wb') as wav:
        wav.setparams((1, 2, 16_000, 0, 'NONE', 'not compressed'))
        wav.writeframes(b'\x00\x01' * 1_600)
    wav_bytes = audio.getvalue()
    requests = []
    reply = (200, response('Deepgram fixture heard speech.'), {})

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            raw = self.rfile.read(int(self.headers['Content-Length']))
            parts = urlsplit(self.path)
            requests.append((parts.path, parse_qs(parts.query), self.headers.get('Authorization'),
                             self.headers.get('Content-Type'), self.headers.get('Accept'), raw))
            status, body, headers = reply
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            for name, value in headers.items():
                self.send_header(name, value)
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass  # The client rejects oversized bodies without downloading them.

        def do_GET(self):
            requests.append(('unexpected GET', self.path))
            self.send_error(500)

    with tempfile.TemporaryDirectory() as folder, ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        wav = Path(folder) / 'sample.wav'
        wav.write_bytes(wav_bytes)
        base = dict(version=1, audioPath=str(wav), model='nova-3', settings={},
                    connection=dict(endpoint=DESTINATION, apiKey=KEY))

        def invoke(req, *, real=False, frame=None):
            # For the production binary, even an accidental network call in a negative test cannot leave the Mac.
            argv = (['/usr/bin/sandbox-exec', '-p', '(version 1) (allow default) (deny network*)', production,
                     str(server.server_port)] if real else [loopback, str(server.server_port)])
            result = subprocess.run(argv, input=frame if frame is not None else json.dumps(req).encode() + b'\n',
                                    check=True, capture_output=True, cwd='/', timeout=10, env={'LANG': 'en_US.UTF-8'})
            assert not result.stderr and KEY.encode() not in result.stdout
            assert result.stdout.count(b'\n') == 1 and result.stdout.endswith(b'\n')
            return json.loads(result.stdout)

        for model, language, sent in [('nova-3', None, 'multi'), ('nova-2', None, 'multi'),
                                      ('nova-3', 'fr_CA', 'fr-CA'), ('nova-3', 'zh-Hant-HK', 'zh-Hant'),
                                      ('nova-2', 'tr-TR', 'tr'), ('nova-2', 'nb-NO', 'no'),
                                      ('nova-3', 'ur-PK', 'ur')]:
            assert invoke(dict(base, model=model, language=language)) == {
                'version': 1, 'text': 'Deepgram fixture heard speech.'}
            assert requests[-1] == ('/v1/listen', dict(model=[model], language=[sent], smart_format=['true'],
                                                      mip_opt_out=['true']), 'Token ' + KEY,
                                    'audio/wav', 'application/json', wav_bytes)

        before = len(requests)
        for real in [True, False]:
            for req, error in [
                (dict(base, version=2), 'invalid_request'),
                ({k: v for k, v in base.items() if k != 'connection'}, 'invalid_request'),
                (dict(base, connection=dict(endpoint=DESTINATION, apiKey='')), 'authorization'),
                (dict(base, connection=dict(endpoint='http://127.0.0.1:1/v1/listen', apiKey=KEY)), 'invalid_request'),
                (dict(base, settings={'endpoint': 'https://example.com'}), 'invalid_request'),
                (dict(base, model='flux-general-en'), 'invalid_request'),
                (dict(base, model='nova-2', language='ar'), 'rejected_audio'),
                (dict(base, language='en&model=other'), 'rejected_audio'),
                (dict(base, audioPath='relative.wav'), 'invalid_request'),
                (dict(base, audioPath=str(wav) + '-missing'), 'transcription_failed'),
            ]:
                assert invoke(req, real=real) == {'version': 1, 'error': error}, (req.get('model'), error)
            for frame in [b'{}\n{}\n', b'{}', b'x' * 16_384 + b'\n', b'\xff\n']:
                assert invoke(None, real=real, frame=frame) == {'version': 1, 'error': 'invalid_request'}
            large = wav.with_name('large.wav')
            with large.open('wb') as handle:
                handle.write(wav_bytes)
                handle.truncate(24_000_001)
            symlink = wav.with_name('linked.wav')
            if not symlink.is_symlink():
                symlink.symlink_to(wav)
            for path in [large, symlink]:
                assert invoke(dict(base, audioPath=str(path)), real=real) == {'version': 1, 'error': 'transcription_failed'}
        assert len(requests) == before

        reply = (200, response(''), {})
        assert invoke(base) == {'version': 1, 'text': ''}
        for status, body, error, headers in [
            (401, KEY.encode(), 'authorization', {}), (402, b'', 'billing', {}),
            (403, b'', 'model_access', {}),
            (429, b'', 'rate_limited', {}), (503, b'', 'service_unavailable', {}),
            (504, b'', 'timed_out', {}), (400, b'', 'rejected_audio', {}),
            (200, b'{"results":{"channels":[{"alternatives":[]}]}}', 'invalid_response', {}),
            (200, b'not json', 'invalid_response', {}),
            (200, response(KEY), 'invalid_response', {}),
            (200, response('a' * 1_000_000), 'invalid_response', {}),
            (200, b' ' * (8 * 1024 * 1024 + 1), 'invalid_response', {}),
            (307, b'', 'rejected_audio', {'Location': f'http://127.0.0.1:{server.server_port}/redirect-target'}),
        ]:
            reply = (status, body, headers)
            before = len(requests)
            assert invoke(base) == {'version': 1, 'error': error}, (status, error)
            assert len(requests) == before + 1, 'No retry or redirect may resend audio.'
        assert wav.read_bytes() == wav_bytes
        server.shutdown()
    print('Deepgram executable: raw WAV, Token auth, model/language routing, opt-out, silence, limits, safe errors and no redirects passed.')


if __name__ == '__main__':
    main(*(os.path.abspath(x) for x in sys.argv[1:]))
