#!/usr/bin/env python3
"""The small helper that runs on this laptop for Laptop Agent.

It does two jobs, and only for this laptop itself (127.0.0.1):

1. It serves the Laptop Agent page at http://localhost:8790, the address
   where the page is allowed to reach the AIs on this laptop.
2. When Laptop Agent is asked for something it cannot build by itself, the
   page sends the request to /claude here. A game, or a change to one, is
   made into a job for Hig Code Terminal, which opens a window and writes
   the code there (see job.py). Where that app is not installed, or does not
   take the job, the same work is done here without a window.

On a Mac that was set up from the downloaded app there is no copy of the page
here, so only the second job is done and the first address leads to the web
link.
"""
import json
import os
import plistlib
import re
import ssl
import subprocess
import shutil
import threading
import time
import uuid
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

import job
from job import BRIEFS

PORT = 8790
HOME = 'http://localhost:%d' % PORT
# The web link (an https page) may only talk to an https address, so the
# helper also answers on a second door with a certificate that was made on
# this laptop, for this laptop, and that the laptop was told to trust.
SAFE_PORT = 8792
WEB = 'https://yugveer137.github.io'
KEPT = os.path.expanduser('~/Library/Application Support/LaptopAgent')
CERT, KEY = os.path.join(KEPT, 'localhost-cert.pem'), os.path.join(KEPT, 'localhost-key.pem')
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HAS_PAGE = os.path.isfile(os.path.join(ROOT, 'index.html'))
JOBS = os.path.join(KEPT, 'jobs')
SKY = os.path.join(KEPT, 'sky')        # how many steps each opening of Skydive used
MOST = 400000          # the longest request it will pass on, in letters
PICK_UP = 20           # how long Hig Code has to take a job, in seconds
# Chats can work side by side, up to this many at once. More wait their turn.
a_few_at_a_time = threading.Semaphore(3)

def hig_code(brain='claude'):
    """Where a Hig Code Terminal that can work with this AI is, or ''. """
    for place in ('~/Applications', '/Applications'):
        app = os.path.join(os.path.expanduser(place), 'Hig Code Terminal.app')
        # Only a version that knows how to take a job, and for Ollama only
        # one that knows about Ollama: an older one would ask Claude instead.
        try:
            with open(os.path.join(app, 'Contents/Resources/job.py'), encoding='utf-8') as file:
                if brain == 'claude' or 'def ask_ollama' in file.read():
                    return app
        except OSError:
            pass
    return ''


def sky_app():
    """Where a Hig Code that has Skydive is, or ''."""
    for place in ('~/Applications', '/Applications'):
        app = os.path.join(os.path.expanduser(place), 'Hig Code Terminal.app')
        try:
            with open(os.path.join(app, 'Contents/Info.plist'), 'rb') as file:
                if plistlib.load(file).get('HigSkydive', 0) >= 2:
                    return app
        except (OSError, ValueError, plistlib.InvalidFileException):
            pass
    return ''


def open_sky(steps, share):
    """The Skydive button: has Hig Code show the ball. All that is passed on is
    how many steps the token bar allows (None: no limit) and how much of the
    bar one step takes, so a web page can open the ball but never give it a
    job. Returns (a name to ask sky_used about, fault)."""
    app = sky_app()
    if not app:
        return '', 'old' if hig_code() else 'missing'
    name = uuid.uuid4().hex
    folder = os.path.join(JOBS, name)
    os.makedirs(folder, mode=0o700)
    os.makedirs(SKY, mode=0o700, exist_ok=True)
    for old in os.listdir(SKY):
        try:
            if time.time() - os.path.getmtime(os.path.join(SKY, old)) > 30 * 86400:
                os.remove(os.path.join(SKY, old))
        except OSError:
            pass
    try:
        with open(os.path.join(SKY, name), 'w') as file:
            file.write('0')
        with open(os.path.join(folder, 'request.json'), 'w') as file:
            json.dump({'steps': steps, 'share': share}, file)
        ticket = os.path.join(folder, 'skydive.higjob')
        open(ticket, 'w').close()
        if subprocess.run(['/usr/bin/open', '-g', '-a', app, ticket], capture_output=True).returncode != 0:
            return '', 'failed'
        for _ in range(60):
            if os.path.exists(os.path.join(folder, 'taken')):
                return name, ''
            time.sleep(0.25)
        return '', 'failed'
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def sky_used(name):
    """How many steps were used since the ball was opened, or '' if unknown."""
    if not isinstance(name, str) or not re.fullmatch('[0-9a-f]{32}', name):
        return ''
    try:
        with open(os.path.join(SKY, name)) as file:
            return str(int(file.read(20)))
    except (OSError, ValueError):
        return ''


def send_to_hig(kind, text, title, brain):
    """Gives the job to Hig Code and waits. Returns (text, fault), or None
    if Hig Code did not take it."""
    app = hig_code(brain)
    if not app:
        return None
    folder = os.path.join(JOBS, uuid.uuid4().hex)
    os.makedirs(folder, mode=0o700)
    try:
        ticket = os.path.join(folder, 'build.higjob')
        with open(os.path.join(folder, 'request.json'), 'w', encoding='utf-8') as file:
            json.dump({'kind': kind, 'text': text, 'title': title, 'brain': brain}, file)
        open(ticket, 'w').close()
        # -g: the window opens without taking the keyboard from the browser.
        if subprocess.run(['/usr/bin/open', '-g', '-a', app, ticket], capture_output=True).returncode != 0:
            return None
        began = time.time()
        answer, pid = os.path.join(folder, 'answer.json'), os.path.join(folder, 'pid')
        while time.time() - began < job.WAIT + 60:
            if os.path.exists(answer):
                with open(answer, encoding='utf-8') as file:
                    said = json.load(file)
                return said['text'], said['fault']
            if not os.path.exists(os.path.join(folder, 'taken')):
                # Nobody took it in time: it is taken back and done here.
                if time.time() - began > PICK_UP and job.claim(folder):
                    return None
            elif os.path.exists(pid):
                try:
                    with open(pid) as file:
                        os.kill(int(file.read()), 0)
                except ValueError:
                    pass
                except OSError:
                    # The window was closed. One last look for an answer.
                    if not os.path.exists(answer):
                        return '', 'stopped'
            time.sleep(0.4)
        return '', 'slow'
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def do_work(kind, text, title, brain):
    with a_few_at_a_time:
        done = send_to_hig(kind, text, title, brain) if kind != 'chat' else None
        return done if done is not None else job.ask(kind, text, None, brain)


class Helper(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=ROOT, **kwargs)

    def log_message(self, *args):
        pass

    def from_here(self):
        # Only Laptop Agent's own pages may ask: this laptop's copy, and the
        # web link through the safe door. Any other website is turned away.
        origin = self.headers.get('Origin')
        host = (self.headers.get('Host') or '').lower()
        if host in ('localhost:%d' % SAFE_PORT, '127.0.0.1:%d' % SAFE_PORT):
            return origin == WEB
        return host in ('localhost:%d' % PORT, '127.0.0.1:%d' % PORT) and origin in (None, HOME, 'http://127.0.0.1:%d' % PORT)

    def send_json(self, code, body):
        data = json.dumps(body).encode('utf-8')
        self.send_response(code)
        if self.headers.get('Origin') == WEB:
            self.send_header('Access-Control-Allow-Origin', WEB)
            self.send_header('Vary', 'Origin')
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(data)

    def do_OPTIONS(self):
        # The browser asks first whether the web link may send a request.
        ok = self.path.split('?')[0] == '/claude' and self.from_here()
        self.send_response(204 if ok else 403)
        if ok:
            self.send_header('Access-Control-Allow-Origin', WEB)
            self.send_header('Access-Control-Allow-Methods', 'GET, POST')
            self.send_header('Access-Control-Allow-Headers', 'Content-Type')
            self.send_header('Access-Control-Max-Age', '600')
            self.send_header('Vary', 'Origin')
        self.send_header('Content-Length', '0')
        self.end_headers()

    def do_GET(self):
        path = self.path.split('?')[0]
        if path == '/claude':
            if not self.from_here():
                return self.send_json(403, {'ready': False})
            return self.send_json(200, {'ready': bool(job.find_claude()), 'hig': bool(hig_code()),
                                        'ollama': job.has_ollama(), 'higOllama': bool(hig_code('ollama')), 'sky': bool(sky_app())})
        # The safe door is only for /claude. Hidden files and folders (like
        # .git) are not handed out by either door.
        if '/.' in path or self.server.server_port == SAFE_PORT:
            return self.send_error(404)
        if not HAS_PAGE:
            # No files are handed out at all without a page of its own.
            self.send_response(302)
            self.send_header('Location', WEB + '/laptop-agent/')
            self.send_header('Content-Length', '0')
            return self.end_headers()
        return super().do_GET()

    def do_HEAD(self):
        path = self.path.split('?')[0]
        if '/.' in path or self.server.server_port == SAFE_PORT or not HAS_PAGE:
            return self.send_error(404)
        return super().do_HEAD()

    def do_POST(self):
        if self.path.split('?')[0] != '/claude':
            return self.send_error(404)
        if not self.from_here() or self.headers.get('Origin') is None or \
                'application/json' not in (self.headers.get('Content-Type') or ''):
            return self.send_json(403, {'text': '', 'fault': 'refused'})
        try:
            size = int(self.headers.get('Content-Length') or 0)
            if size <= 0 or size > MOST * 4:
                raise ValueError
            body = json.loads(self.rfile.read(size).decode('utf-8'))
            kind, text = body.get('kind'), body.get('text')
            if kind == 'skydive':
                steps, share = body.get('steps', 0), body.get('share')
                if not (steps is None or type(steps) is int and 0 <= steps <= 100000) or \
                        not (type(share) in (int, float) and 0 < share <= 100):
                    raise ValueError
                name, fault = open_sky(steps, float(share))
                return self.send_json(200, {'text': name, 'fault': fault})
            if kind == 'skyused':
                return self.send_json(200, {'text': sky_used(text), 'fault': ''})
            if kind not in BRIEFS or not isinstance(text, str) or not text.strip() or len(text) > MOST:
                raise ValueError
        except (ValueError, UnicodeDecodeError):
            return self.send_json(400, {'text': '', 'fault': 'bad'})
        title = body.get('title') if isinstance(body.get('title'), str) else ''
        said, fault = do_work(kind, text, title[:200], 'ollama' if body.get('brain') == 'ollama' else 'claude')
        self.send_json(200, {'text': said, 'fault': fault})


def safe_door():
    if not (os.path.exists(CERT) and os.path.exists(KEY)):
        return
    try:
        door = ThreadingHTTPServer(('127.0.0.1', SAFE_PORT), Helper)
        rules = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        rules.load_cert_chain(CERT, KEY)
        door.socket = rules.wrap_socket(door.socket, server_side=True)
        door.serve_forever()
    except (OSError, ssl.SSLError):
        pass


if __name__ == '__main__':
    threading.Thread(target=safe_door, daemon=True).start()
    ThreadingHTTPServer(('127.0.0.1', PORT), Helper).serve_forever()
