#!/usr/bin/env python3
"""Local OpenAI-compatible QA fixture; never sends audio off the Mac."""
import argparse
import hashlib
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    parser.add_argument('--port', type=int, default=0)
    args = parser.parse_args()
    args.directory.mkdir(parents=True, exist_ok=True)
    lock = threading.Lock()
    received = {}

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            if not self.path.startswith('/v1/'):
                return self.reply(404, {'error': 'unknown endpoint'})
            length = int(self.headers.get('Content-Length', '0'))
            if not 0 < length < 50_000_000:
                return self.reply(400, {'error': 'invalid body length'})
            payload = self.rfile.read(length)
            try:
                config = json.loads((args.directory / 'config.json').read_text())
            except FileNotFoundError:
                config = {}
            name = self.path.removeprefix('/v1/')
            route = config.get(name, {})
            data = {'at': time.time(), 'route': name,
                    'wav': b'RIFF' in payload and b'WAVE' in payload,
                    'model': b'name="model"' in payload,
                    'hasVocabulary': any(k in payload for k in (b'name="prompt"', b'name="vocabulary"', b'QA_PRIVATE_TERM')),
                    'bearer': self.headers.get('Authorization') == 'Bearer qa-test-token'}
            # Strip the per-request multipart boundary to compare the submitted audio.
            _, marker, audio = payload.partition(b'Content-Type: audio/wav\r\n\r\n')
            if marker:
                data['audioSHA256'] = hashlib.sha256(audio.rsplit(b'\r\n--', 1)[0]).hexdigest()
            with lock, (args.directory / 'requests.jsonl').open('a') as log:
                data['attempt'] = received[name] = received.get(name, 0) + 1
                log.write(json.dumps(data) + '\n')
            if isinstance(route, list):
                route = route[min(data['attempt'] - 1, len(route) - 1)]
            if route.get('delay'):
                time.sleep(route['delay'])
            if route.get('disconnect'):
                self.close_connection = True
                return
            code = route.get('status', 200)
            self.reply(code, {'text': route.get('text', 'sample speech fixture')} if code == 200 else {'error': 'fixture unavailable'})

        def reply(self, status, document):
            data = json.dumps(document).encode()
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(('127.0.0.1', args.port), Handler) as server:
        server.daemon_threads = True
        (args.directory / 'port').write_text(str(server.server_port))
        server.serve_forever()


if __name__ == '__main__':
    main()
