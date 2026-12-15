#!/usr/bin/env python3
"""Optional billable smoke test: upload only speech synthesized for this check."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


FAILURE_HINTS = {
    'authorization': 'Deepgram rejected the API key. Use a valid key from the Deepgram Console.',
    'billing': 'Deepgram requires available credit for this request.',
    'model_access': 'Deepgram denied model access. Check the key’s project and permissions.',
    'rate_limited': 'Deepgram rate-limited the check. Try again later.',
    'service_unavailable': 'Deepgram is temporarily unavailable. Try again later.',
    'connection_failed': 'Could not reach Deepgram. Check the connection and try again.',
    'timed_out': 'The Deepgram request timed out. Try again later.',
}


def main(binary):
    key = os.environ.get('DEEPGRAM_API_KEY', '').strip()
    if not key:
        raise SystemExit('Set DEEPGRAM_API_KEY to run the live Deepgram check.')
    with tempfile.TemporaryDirectory() as folder:
        wav = str(Path(folder) / 'synthetic.wav')
        subprocess.run(['/usr/bin/say', '--file-format=WAVE', '--data-format=LEI16@16000',
                        '-v', 'Samantha', '-o', wav, 'Please move the meeting to tomorrow.'], check=True)
        for model, language in [('nova-3', None), ('nova-2', 'en-US')]:
            request = dict(version=1, model=model, audioPath=wav, language=language, settings={},
                           connection=dict(endpoint='https://api.deepgram.com/v1/listen', apiKey=key))
            process = subprocess.run([str(Path(binary).resolve())], input=json.dumps(request).encode() + b'\n',
                                     capture_output=True, timeout=60, env={'LANG': 'en_US.UTF-8'})
            try:
                result = json.loads(process.stdout)
                if process.returncode != 0 or result['version'] != 1:
                    raise ValueError
                error = result.get('error')
                if isinstance(error, str) and error in FAILURE_HINTS:
                    raise SystemExit(f'{model}: {FAILURE_HINTS[error]}')
                words = re.findall(r'[a-z]+', result['text'].lower())
                if not {'meeting', 'tomorrow'}.issubset(words):
                    raise ValueError
            except (ValueError, KeyError, TypeError, AttributeError):
                raise SystemExit(f'{model}: Deepgram did not return the expected synthetic transcript.') from None
            print(f'{model}: Deepgram transcribed the synthetic WAV.')


if __name__ == '__main__':
    main(sys.argv[1])
