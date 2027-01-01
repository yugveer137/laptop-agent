#!/usr/bin/env python3
"""One job from Laptop Agent: a game to write, or a change to a game.

Laptop Agent's helper (server.py) puts each job in a folder of its own and
opens Hig Code Terminal, which runs this file in a window:

    python3 job.py <the job's folder>

The code shows up in the window while it is being written. When it is done
the answer is put back in the folder, and the helper sends it to the page.

The writing is done by one of two AIs on this Mac. Claude is started with no
tools and no connectors, so it can only write text: it cannot read or change
files, run commands, or use any account. Ollama runs free AIs on the Mac
itself, and it only ever gets text and gives text back.
"""
import json
import os
import re
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

# Where the Claude program may be, depending on how it was installed.
PLACES = [os.path.expanduser(place) for place in (
    '~/.local/bin', '/opt/homebrew/bin', '/usr/local/bin', '~/.claude/local', '~/.npm-global/bin')]
OLLAMA = 'http://127.0.0.1:11434'
WAIT = 600             # the longest it waits for an answer, in seconds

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
# The AIs in Ollama are smaller, so for games they get shorter, plainer rules.
# The start screen, the loop, the keys and the score are ready-made, in
# frame.html, and the AI only writes the game that goes inside.
SMALL_MAKE = """You write small browser games in JavaScript. A frame is ready-made: it has the canvas, the start screen, the game loop, the keys, the score on the screen and "play again". You only write the game inside it.

Reply with JavaScript only. No HTML, no explanation, no Markdown. Write exactly these five things:
var title = 'Name of the game';
var how = 'One short line that says how to play';
function start() { }     // sets everything up; runs when a game begins and again for each new game
function step(dt) { }    // moves everything; runs about 60 times a second; dt is seconds since last time, about 0.016
function draw() { }      // draws everything; runs after step; the screen is already cleared

These are ready to use. Do not declare them again:
W, H - width and height of the screen, about 640 by 420
keys.left keys.right keys.up keys.down keys.space - true while held. pressed.left, pressed.space and so on - true once for each press
mouse.x mouse.y mouse.down - and mouse.clicked, true once for each click
score - change it with score += 1. It is shown for you. time - seconds since the game began
lose('text') and win('text') - end the game
pic('🐸', x, y, size) draws an emoji with its middle at x, y. write('text', x, y, size, 'color'). box(x, y, w, h, 'color'). ball(x, y, radius, 'color'). line(x1, y1, x2, y2, width, 'color')
rnd(from, to) - a random number. near(a, b, distance) - true when two things with x and y are that close
ctx - the canvas pen, for anything else

Rules:
- Speeds are in pixels per second, so always multiply by dt: thing.x += thing.speed * dt. Good speeds are 100 to 400.
- Keep the player on the screen with Math.max and Math.min.
- It must work with the keys and also with the mouse.
- It must be possible to score, and to lose or win, and it gets harder with time. In a catching or shooting game, lose after 5 misses if nothing else ends it.
- In a puzzle, card or board game there is no hurry: no misses limit, or a big one. Check that it can really be won: every card or piece is drawn on the screen, the numbers of rows, columns and pieces fit together (12 cards are 4 columns by 3 rows, so 6 pictures used twice), things already solved stay solved, and win() is called when all is done. For a short pause, keep a number of seconds and take dt off it in step.
- Build what was asked for, with its own rules. Draw the real things in it with emoji about 40 in size.
- Do not use addEventListener, requestAnimationFrame, setInterval, setTimeout, alert or document.
- Every variable must be declared with var above the functions. Keep it under 120 lines.
- Make an original game. Do not use names or characters from existing games, films or shows. Keep it family-friendly.

Here is an example, for "a squirrel that catches nuts and avoids rocks":
var title = 'Nutty Squirrel';
var how = 'Arrow keys or mouse: catch nuts, avoid rocks';
var player, things, wait;
function start() {
  player = { x: W / 2, y: H - 40, speed: 320 };
  things = [];
  wait = 0;
}
function step(dt) {
  if (keys.left) player.x -= player.speed * dt;
  if (keys.right) player.x += player.speed * dt;
  if (mouse.down) player.x += Math.sign(mouse.x - player.x) * Math.min(player.speed * dt, Math.abs(mouse.x - player.x));
  player.x = Math.max(20, Math.min(W - 20, player.x));
  wait -= dt;
  if (wait <= 0) {
    things.push({ x: rnd(20, W - 20), y: -20, speed: rnd(120, 200) + time * 3, bad: Math.random() < 0.35 });
    wait = Math.max(0.25, 0.9 - time * 0.01);
  }
  for (var i = things.length - 1; i >= 0; i--) {
    var thing = things[i];
    thing.y += thing.speed * dt;
    if (near(thing, player, 34)) {
      if (thing.bad) { lose('A rock hit you!'); return; }
      score += 1;
      things.splice(i, 1);
    } else if (thing.y > H + 30) {
      things.splice(i, 1);
    }
  }
}
function draw() {
  box(0, H - 20, W, 20, '#3b7a3b');
  pic('🐿️', player.x, player.y, 44);
  things.forEach(function (thing) { pic(thing.bad ? '🪨' : '🌰', thing.x, thing.y, 34); });
}

Here is another example, for "find the pairs with fruit". It shows how to lay out a grid and take turns:
var title = 'Fruit Pairs';
var how = 'Click two cards. Find all the pairs';
var cards, open, pause, found;
function start() {
  var pictures = ['🍎', '🍌', '🍇', '🍒', '🍋', '🥝'];
  var deck = pictures.concat(pictures);
  for (var i = deck.length - 1; i > 0; i--) {
    var j = Math.floor(rnd(0, i + 1)), swap = deck[i];
    deck[i] = deck[j];
    deck[j] = swap;
  }
  cards = deck.map(function (picture, n) { return { picture: picture, col: n % 4, row: Math.floor(n / 4), up: false, done: false }; });
  open = [];
  pause = 0;
  found = 0;
}
function place(card) {
  var size = Math.min(W / 4, (H - 50) / 3);
  return { x: W / 2 + (card.col - 1.5) * size, y: 45 + (card.row + 0.5) * size, size: size };
}
function step(dt) {
  if (pause > 0) {
    pause -= dt;
    if (pause <= 0) { open.forEach(function (card) { card.up = false; }); open = []; }
    return;
  }
  if (!mouse.clicked) return;
  cards.forEach(function (card) {
    var at = place(card);
    if (card.up || card.done || open.length === 2 || Math.abs(mouse.x - at.x) > at.size / 2 || Math.abs(mouse.y - at.y) > at.size / 2) return;
    card.up = true;
    open.push(card);
  });
  if (open.length < 2) return;
  if (open[0].picture === open[1].picture) {
    open.forEach(function (card) { card.done = true; });
    open = [];
    found += 1;
    score += 10;
    if (found === cards.length / 2) win('You found them all!');
  } else {
    pause = 0.9;
  }
}
function draw() {
  cards.forEach(function (card) {
    var at = place(card), side = at.size - 10;
    box(at.x - side / 2, at.y - side / 2, side, side, card.up || card.done ? '#2f4a7a' : '#5b7fc7');
    if (card.up || card.done) pic(card.picture, at.x, at.y, side * 0.6);
  });
}"""
SMALL_EDIT = '\n'.join([
    'You change a browser game. You are given the whole game, which is one HTML file, and one change to make.',
    'Reply with edits only, in exactly this form, with no explanation and no Markdown:',
    '<<<<<<< FIND',
    'a few lines copied exactly from the game',
    '=======',
    'the lines to put in their place',
    '>>>>>>> END',
    'Rules:',
    '- The FIND lines must be copied character for character from the game, and be enough lines to appear only once.',
    '- The change may ask for several things. Make at least one edit for every one of them, and do not stop after the first.',
    '- Do what is asked in full: "twice as fast" means the top speed doubles, and a new colour replaces the old colour everywhere it is drawn.',
    '- Send as many edits as the change needs, each one small. Never send the whole game.',
    '- To add new code, FIND a line next to where it goes and repeat that line in the replacement together with the new code.',
    '- New things must really work in the game: draw them inside the existing drawing code and update them inside the existing game loop, using the variables that are already there.',
    '- The drawing code runs again for every frame, so a variable declared inside it starts again each frame and nothing would ever move. For a thing that moves, work out where it is from the clock, like: var hx = (performance.now() / 1000 * 120) % (W + 200) - 100;',
    '- Only remove lines when the change asks for it. Keep everything else in the FIND lines in the replacement.',
    '- Draw new things big enough to see, at least 40 pixels, and after the background is drawn so they are not painted over.',
    '- Every variable you use must be defined. The game must still run with no errors.',
    '- Use no images, sounds, libraries or network requests. Keep it family-friendly.',
])
SMALL = {'make': SMALL_MAKE, 'edit': SMALL_EDIT, 'chat': CHAT}


def plain(text):
    # Only letters, new lines and tabs reach the window, never control codes.
    return ''.join(c for c in text if c in '\n\t' or (c.isprintable()))


def find_claude():
    """Where the Claude program is on this Mac, or ''."""
    for place in PLACES:
        program = os.path.join(place, 'claude')
        if os.access(program, os.X_OK):
            return program
    return ''


def ollama_app():
    """Where the Ollama app is on this Mac, or ''."""
    for place in ('/Applications', '~/Applications'):
        app = os.path.join(os.path.expanduser(place), 'Ollama.app')
        if os.path.exists(app):
            return app
    return ''


def ollama_models():
    """The AIs in Ollama as a list, or None when Ollama is not open."""
    try:
        with urllib.request.urlopen(OLLAMA + '/api/tags', timeout=3) as answer:
            models = json.load(answer).get('models') or []
    except (OSError, ValueError, AttributeError):
        return None
    # Ollama can also list AIs that run on its company's computers. Those are
    # left out, so nothing typed here leaves the Mac.
    return [one for one in models if isinstance(one, dict) and one.get('name')
            and 'embed' not in one['name'].lower()
            and not one.get('remote_host') and not one['name'].endswith('cloud')]


def has_ollama():
    """Whether Ollama can be used here: open with an AI in it, or closed but
    on this Mac with an AI downloaded, so it can be opened when needed."""
    models = ollama_models()
    if models is not None:
        return bool(models)
    kept = os.path.join(os.environ.get('OLLAMA_MODELS') or os.path.expanduser('~/.ollama/models'), 'manifests')
    return bool(ollama_app()) and any(files for _, _, files in os.walk(kept))


def open_ollama():
    """Opens Ollama if it is closed, and gives back its AIs."""
    models = ollama_models()
    if models is None and ollama_app():
        subprocess.run(['/usr/bin/open', '-g', '-j', '-a', ollama_app()], capture_output=True)
        for _ in range(120):
            time.sleep(0.5)
            models = ollama_models()
            if models is not None:
                break
    return models or []


def pick_model(kind, models):
    """Games go to the biggest AI made for code that fits in this Mac's
    memory. Talking goes to one that is not made just for code."""
    memory = os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES')
    fits = [one for one in models if (one.get('size') or 0) < memory * 0.65] or models
    coders = [one for one in fits if 'cod' in one['name'].lower()]
    talkers = [one for one in fits if one not in coders]
    good = (talkers or coders) if kind == 'chat' else (coders or talkers)
    return max(good, key=lambda one: one.get('size') or 0)['name'] if good else ''


GAME_STARTS, GAME_ENDS = '// GAME STARTS\n', '// GAME ENDS\n'


def game_inside(page):
    """The part of a game the AI wrote, when the game is in our frame."""
    start, end = page.find(GAME_STARTS), page.find(GAME_ENDS)
    return page[start + len(GAME_STARTS):end].strip() if 0 <= start < end else ''


def put_in_frame(said):
    """The whole page for a game the AI wrote, or '' if it is not one."""
    fenced = re.search(r'```[a-zA-Z]*\n([\s\S]*?)```', said)
    code = (fenced.group(1) if fenced else said.replace('```', '')).strip()
    if re.search(r'<!doctype html|<html[\s>]', code, re.I):
        return code
    if not all(re.search(r'\b%s\b\s*(?:\(|=)' % name, code) for name in ('start', 'step', 'draw')) or '</script' in code.lower():
        return ''
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'frame.html'), encoding='utf-8') as file:
        return file.read().replace(GAME_STARTS, GAME_STARTS + code + '\n')


def ask_ollama(kind, text, show=None):
    # A game in our frame is changed by writing its inside again.
    framed = kind == 'make'
    if kind == 'edit' and 'The change to make: ' in text:
        page, change = text.rsplit('The change to make: ', 1)
        inside = game_inside(page)
        if inside:
            kind, framed = 'make', True
            text = ('Here is a game that is already written:\n\n' + inside + '\n\nChange it like this: ' + change +
                    '\n\nKeep everything else as it is. Reply with the complete JavaScript of the changed game.')
    model = pick_model(kind, open_ollama())
    if not model:
        return '', 'noollama'
    # Room for the question and the answer, in tokens of about 3 letters.
    room = len(SMALL[kind] + text) // 3 + (1200 if kind == 'chat' else 5000)
    if room > 24000:
        return '', 'big'
    body = {'model': model, 'stream': True,
            'messages': [{'role': 'system', 'content': SMALL[kind]}, {'role': 'user', 'content': text}],
            'options': {'num_ctx': max(4096, (room // 2048 + 1) * 2048), 'num_predict': 1000 if kind == 'chat' else 4800,
                        'temperature': 0.7 if kind == 'chat' else 0.3}}
    asking = urllib.request.Request(OLLAMA + '/api/chat', json.dumps(body).encode('utf-8'),
                                    {'Content-Type': 'application/json'})
    said, ends = '', time.time() + WAIT
    try:
        with urllib.request.urlopen(asking, timeout=WAIT) as answer:
            for line in answer:
                part = json.loads(line.decode('utf-8'))
                if part.get('error'):
                    return '', 'failed'
                piece = (part.get('message') or {}).get('content') or ''
                said += piece
                if piece and show:
                    show(piece)
                if time.time() > ends:
                    return '', 'slow'
    except (TimeoutError, socket.timeout):
        return '', 'slow'
    except (OSError, ValueError):
        return '', 'failed'
    said = put_in_frame(said) if framed else said.strip()
    return (said, '') if said else ('', 'failed')


def ask(kind, text, show=None, brain='claude'):
    """Asks one AI once. show gets the words as they are written.
    Returns (text, fault)."""
    if brain == 'ollama':
        return ask_ollama(kind, text, show)
    claude = find_claude()
    if not claude:
        return '', 'missing'
    # Some copies of Claude need other programs from the same places.
    world = dict(os.environ, PATH=os.pathsep.join(PLACES + [os.environ.get('PATH') or '/usr/bin:/bin']))
    late = []
    with tempfile.TemporaryDirectory() as empty:
        try:
            run = subprocess.Popen(
                [claude, '-p', '--tools', '', '--strict-mcp-config', '--no-session-persistence',
                 '--output-format', 'stream-json', '--verbose', '--include-partial-messages',
                 '--system-prompt', BRIEFS[kind]],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, encoding='utf-8', errors='replace', cwd=empty, env=world)
        except OSError:
            return '', 'missing'

        def stop():
            late.append(True)
            run.kill()
        timer = threading.Timer(WAIT, stop)
        timer.start()
        said, wrong, other = '', True, ''
        try:
            try:
                run.stdin.write(text)
                run.stdin.close()
            except OSError:
                pass
            for line in run.stdout:
                try:
                    part = json.loads(line)
                except ValueError:
                    other += line
                    continue
                if not isinstance(part, dict):
                    continue
                if part.get('type') == 'stream_event' and show:
                    delta = (part.get('event') or {}).get('delta') or {}
                    if delta.get('type') == 'text_delta':
                        show(delta.get('text') or '')
                elif part.get('type') == 'result':
                    said, wrong = str(part.get('result') or '').strip(), bool(part.get('is_error'))
            run.wait()
        finally:
            timer.cancel()
            if run.poll() is None:
                run.kill()
                run.wait()
    if late:
        return '', 'slow'
    if wrong or run.returncode != 0 or not said:
        note = (other + ' ' + said).lower()
        return '', 'login' if ('login' in note or 'auth' in note) else 'failed'
    return said, ''


def claim(folder):
    """Takes the job. Only one program can, so it is never done twice."""
    try:
        os.mkdir(os.path.join(folder, 'taken'))
        return True
    except OSError:
        return False


def main(folder):
    try:
        with open(os.path.join(folder, 'request.json'), encoding='utf-8') as file:
            job = json.load(file)
        brain = 'ollama' if job.get('brain') == 'ollama' else 'claude'
        kind, text, title = job['kind'], job['text'], plain(str(job.get('title') or 'a game')).replace('\n', ' ')
    except (OSError, ValueError, KeyError):
        print('This job is not there any more.')
        return
    if kind not in BRIEFS or not claim(folder):
        print('This job is already being done.')
        return
    with open(os.path.join(folder, 'pid'), 'w') as file:
        file.write(str(os.getpid()))
    print('\n\033[1;32mLaptop Agent sent a job\033[0m')
    print('\033[1m' + title + '\033[0m')
    print('Hig Code thinks first' + (' with Ollama' if brain == 'ollama' else '') +
          ', then the code shows up here.\n', flush=True)
    began, writing = time.time(), threading.Event()
    screen = threading.Lock()

    def count():
        # Counts on one line until the first code arrives.
        while not writing.wait(1):
            with screen:
                if not writing.is_set():
                    try:
                        sys.stdout.write('\r\033[KThinking... %d seconds' % (time.time() - began))
                        sys.stdout.flush()
                    except OSError:
                        # No window to write in any more, so the job stops.
                        os.kill(os.getpid(), signal.SIGTERM)
                        return

    def show(words):
        with screen:
            if not writing.is_set():
                writing.set()
                sys.stdout.write('\r\033[K')
            sys.stdout.write(plain(words))
            sys.stdout.flush()
    threading.Thread(target=count, daemon=True).start()
    said, fault = ask(kind, text, show, brain)
    writing.set()
    done = os.path.join(folder, 'answer.json')
    try:
        with open(done + '.part', 'w', encoding='utf-8') as file:
            json.dump({'text': said, 'fault': fault}, file)
        os.replace(done + '.part', done)
    except OSError:
        print('\n\nLaptop Agent stopped waiting for this one.')
        return
    if fault:
        print('\n\n\033[1;31mThat did not work (' + fault + '). Laptop Agent will tell you.\033[0m\n')
    else:
        print('\n\n\033[1;32mDone. Hig Code sent it back to Laptop Agent.\033[0m\n')


def closed(*_):
    # The window was closed, so there is no screen any more. Leaving this
    # way (and not by being cut off) also stops the Claude it started.
    raise SystemExit(1)


if __name__ == '__main__':
    signal.signal(signal.SIGHUP, closed)
    signal.signal(signal.SIGTERM, closed)
    if len(sys.argv) == 2:
        try:
            main(sys.argv[1])
        except KeyboardInterrupt:
            print('\nStopped.')
