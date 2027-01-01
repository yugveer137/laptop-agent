#!/usr/bin/env python3
"""The small helper that runs on this laptop for Laptop Agent.

It does two jobs, and only for this laptop itself (127.0.0.1):

1. It serves the Laptop Agent page at http://localhost:8790, the address
   where the page is allowed to reach the AIs on this laptop.
2. When Laptop Agent is asked for something it cannot build by itself, the
   page sends the request to /claude here, and this helper passes it to the
   Claude program on this laptop. Claude writes the game and the page shows
   it. Claude is started with no tools, so it can only write text: it cannot
   read or change files, or run commands.
"""
import json
import os
import ssl
import subprocess
import tempfile
import threading
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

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
CLAUDE = os.path.expanduser('~/.local/bin/claude')
MOST = 400000          # the longest request it will pass on, in letters
WAIT = 600             # the longest it waits for Claude, in seconds
one_at_a_time = threading.Lock()

MAKE = '\n'.join([
    'You write small games that run in a web browser, for a chat app called Laptop Agent.',
    'Reply with one complete HTML document and nothing else: no explanation and no Markdown fences.',
    'Rules:',
    '- Everything is in the one file, with inline CSS and JavaScript. Use no images, sounds, fonts, libraries or data from other files or addresses. Draw with canvas, shapes or emoji.',
    '- The game is shown in a frame about 640 pixels wide and 420 tall, which may be smaller. Fill the window, follow resizes, and never show scrollbars. Use a dark background.',
    '- It must work with the keyboard and also with the mouse or touch. Start on a click, because the frame needs a click before keys work. Show the controls on the start screen.',
    '- Include a start screen, a score or goal, a clear win or lose state, and a way to play again.',
    '- Do not use localStorage, cookies, alert, prompt, confirm, pop-ups, links or network requests.',
    '- Think about what the game asked for is really like and build that: its own rules, its own way to move, its own goal. Do not fall back on a plain catch-or-dodge game unless that is what was asked for.',
    '- Make it good and complete, and make sure it runs without errors. Keep it under about 700 lines.',
    '- Make an original game. If the request names an existing game, film, show or character, do not use its name, characters, art or levels: make your own game of that kind.',
    '- Keep it family-friendly: no gore and nothing sexual.',
])
EDIT = '\n'.join([
    'You change a browser game for a chat app called Laptop Agent. You are given the whole game, which is one HTML file, and the change that was asked for.',
    'Reply with edits only, in exactly this form, with no explanation and no Markdown fences:',
    '<<<<<<< FIND',
    'lines copied exactly from the game',
    '=======',
    'the lines to put in their place',
    '>>>>>>> END',
    'Rules:',
    '- The FIND lines must be copied character for character from the game, and be enough lines to appear only once. The first match is replaced.',
    '- Send as many edits as the change needs. Do everything that was asked, in full, as a real working part of the game: new things are drawn, move, and take part in the rules where that makes sense.',
    '- Think about how the game is built before you change it, and keep everything else working.',
    '- Keep to one file with no images, sounds, libraries, network requests, localStorage, alert or prompt. Keep it family-friendly.',
    '- If the change is so large that edits would replace most of the file, reply instead with the complete changed HTML document and nothing else.',
])
CHAT = '\n'.join([
    'You are the helper in a chat app called Laptop Agent, on someone\'s laptop. In this chat your name is Laptop Agent.',
    'You are given the recent chat and sometimes notes from a web search. Answer the last thing the user said.',
    'Be warm, clear and honest, in plain words. Keep it short: a few sentences, or a short list, unless more is asked for.',
    'Work out what the person means even when the message is short, misspelled or worded oddly, and answer that.',
    'You cannot browse, open files or run anything here. If the notes do not cover something recent, say you are not sure.',
    'The app can also build small browser games when asked, add to them and change them, check the weather and news, and search shops.',
    'Keep it family-friendly. Use no Markdown headings or tables.',
])
BRIEFS = {'make': MAKE, 'edit': EDIT, 'chat': CHAT}


def ask_claude(kind, text):
    """Runs Claude once, with no tools. Returns (text, fault)."""
    if not os.path.exists(CLAUDE):
        return '', 'missing'
    with one_at_a_time:
        with tempfile.TemporaryDirectory() as empty:
            try:
                done = subprocess.run(
                    [CLAUDE, '-p', '--tools', '', '--no-session-persistence', '--system-prompt', BRIEFS[kind]],
                    input=text, capture_output=True, text=True, timeout=WAIT, cwd=empty)
            except subprocess.TimeoutExpired:
                return '', 'slow'
            except OSError:
                return '', 'missing'
    said = (done.stdout or '').strip()
    if done.returncode != 0 or not said:
        note = ((done.stderr or '') + ' ' + said).lower()
        return '', 'login' if ('login' in note or 'auth' in note) else 'failed'
    return said, ''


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
            return self.send_json(200, {'ready': os.path.exists(CLAUDE)})
        # The safe door is only for /claude. Hidden files and folders (like
        # .git) are not handed out by either door.
        if '/.' in path or self.server.server_port == SAFE_PORT:
            return self.send_error(404)
        return super().do_GET()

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
            if kind not in BRIEFS or not isinstance(text, str) or not text.strip() or len(text) > MOST:
                raise ValueError
        except (ValueError, UnicodeDecodeError):
            return self.send_json(400, {'text': '', 'fault': 'bad'})
        said, fault = ask_claude(kind, text)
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
