#!/usr/bin/env python3
"""One job from Laptop Agent: a game to write, or a change to a game.

Laptop Agent's helper (server.py) puts each job in a folder of its own and
opens Hig Code Terminal, which runs this file in a window:

    python3 job.py <the job's folder>

The code shows up in the window while it is being written. When it is done
the answer is put back in the folder, and the helper sends it to the page.

Claude is started with no tools and no connectors, so it can only write
text: it cannot read or change files, run commands, or use any account.
"""
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time

# Where the Claude program may be, depending on how it was installed.
PLACES = [os.path.expanduser(place) for place in (
    '~/.local/bin', '/opt/homebrew/bin', '/usr/local/bin', '~/.claude/local', '~/.npm-global/bin')]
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


def ask(kind, text, show=None):
    """Runs Claude once. show gets the words as they are written.
    Returns (text, fault)."""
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
    print('Hig Code thinks first, then the code shows up here.\n', flush=True)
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
    said, fault = ask(kind, text, show)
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
