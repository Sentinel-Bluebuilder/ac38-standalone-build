#!/usr/bin/env python3
# ─── direct/macos/ci/redact.py: take the RPC_URL secret out of the evidence before the public upload ───
#
#   RPC_URL=<secret> python3 -I direct/macos/ci/redact.py <evidence dir>   # replace, then check nothing is left
#   python3 -I direct/macos/ci/redact.py --self-test                       # the same code on a dummy value
#   RPC_URL=<secret> python3 -I direct/macos/ci/redact.py --mask           # ::add-mask:: lines for the job log
#
# GitHub masks job logs, not artifact files, and only the whole secret string. Forms covered: the https URL, the
# wss URL and the bare api-key. Never prints a form (except --mask, whose lines the runner swallows).
# Exit 0 = clean. Anything else = do not upload.
import os
import re
import sys
import tempfile


def forms(url):
    """Every string that gives the secret away, longest first. An unreadable shape is an error, not a pass."""
    ws = re.sub(r'^http', 'ws', url)
    found = {url, ws}
    key = re.search(r'[?&]api[-_]?key=([^&#\s]+)', url, re.I)
    if key:
        found.add(key.group(1))
    if not re.match(r'^https?://', url) or any(len(x) < 8 for x in found):
        raise SystemExit('redact: RPC_URL is not an http(s) URL with a usable key; refusing')
    return sorted(found, key=len, reverse=True)


def files(top):
    def stop(err):
        raise err   # an unreadable directory must not be skipped
    for root, _, names in os.walk(top, onerror=stop):
        for name in names:
            yield os.path.join(root, name)


def read(path):
    with open(path, 'rb') as f:
        return f.read()


def redact(top, url):
    needles = [x.encode() for x in forms(url)]
    changed = 0
    for path in files(top):
        old = new = read(path)
        for x in needles:
            new = new.replace(x, b'***')
        if new != old:
            with open(path, 'wb') as f:
                f.write(new)
            changed += 1
    left = sum(1 for path in files(top) if any(x in read(path) for x in needles))
    return changed, left


def self_test():
    key = 'dummy-0000-1111-2222-333344445555'
    url = 'https://rpc.example.invalid/?api-key=' + key
    with tempfile.TemporaryDirectory() as top:
        os.mkdir(os.path.join(top, 'sub'))
        texts = {
            'https.err': 'error: ' + url + ' refused',
            'sub/config.toml': "[rpc]\nurl = '" + url + "'\nws_url = '" + url.replace('https', 'wss') + "'\n",
            'bare.log': 'key ' + key + ' twice ' + key,
            'clean.txt': 'nothing here',
        }
        for name, text in texts.items():
            with open(os.path.join(top, name), 'wb') as f:
                f.write(text.encode() + b'\xff\x00')   # not valid UTF-8 on purpose
        changed, left = redact(top, url)
        dirty = [p for p in files(top) if key.encode() in read(p)]
        clean = read(os.path.join(top, 'clean.txt')) == b'nothing here\xff\x00'
        good = changed == 3 and left == 0 and not dirty and clean
    print('redact self-test: ' + ('PASS' if good else 'FAIL'))
    return 0 if good else 1


def main(argv):
    if argv == ['--self-test']:
        return self_test()
    url = os.environ.get('RPC_URL', '')
    if not url:
        print('redact: no RPC_URL secret, nothing to do')
        return 0
    if argv == ['--mask']:
        for x in forms(url):
            print('::add-mask::' + x)
        return 0
    if len(argv) != 1:
        print('usage: redact.py <evidence dir> | --self-test | --mask', file=sys.stderr)
        return 3
    if not os.path.isdir(argv[0]):
        print('redact: no evidence directory')
        return 0
    changed, left = redact(argv[0], url)
    print(f'redact: {changed} file(s) changed, {left} file(s) still holding the secret')
    return 1 if left else 0


sys.exit(main(sys.argv[1:]))
