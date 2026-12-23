"""Stands in for Apple's aerial server. usage: server.py <folder>
Writes its port to <folder>/port and one line per request to <folder>/hits.log.
What it does depends on the file's name; <folder>/recovered makes the flaky ones work."""
import hashlib, http.server, os, sys, threading, time
HOME = sys.argv[1]
BODY = b'\x00\x00\x00\x14ftypqt  ' + hashlib.sha256(b'x').digest() * 20000      # 640 KB, same every run
SIGN_IN = b'<html>Please sign in to this Wi-Fi network</html>'

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log(self, what):
        with open(HOME + '/hits.log', 'a') as f: f.write(f'{self.path} {what}\n')
    def answer(self, status, body=b'', length=None, **headers):
        self.send_response(status)
        self.send_header('Content-Length', str(len(body) if length is None else length))
        for k, v in headers.items(): self.send_header(k.replace('_', '-'), v)
        self.end_headers()
        if self.command == 'GET':
            for i in range(0, len(body), 32000):
                self.wfile.write(body[i:i + 32000]); self.wfile.flush(); time.sleep(0.03)
    def do_HEAD(self): self.do_GET()
    def do_GET(self):
        get, p, tag = self.command == 'GET', self.path, '"NEW"' if 'changed' in self.path and os.path.exists(HOME + '/recovered') else '"T"'
        note = self.log if get else lambda _: None
        if 'bad' in p: note('404'); return self.answer(404, b'x' * 321)
        if 'flaky' in p and get and not os.path.exists(HOME + '/recovered'): note('503'); return self.answer(503)
        if 'signin' in p and get: note('sign-in'); return self.answer(200, SIGN_IN)
        if 'short' in p and get:
            note('short'); return self.answer(206, BODY[:300], Content_Range=f'bytes 639700-639999/{len(BODY)}')
        r, start = self.headers.get('Range'), 0
        if r and self.headers.get('If-Range') == tag: start = int(r.split('=')[1].split('-')[0])
        note(f'from {start}')
        if start >= len(BODY): return self.answer(416, Content_Range=f'bytes */{len(BODY)}')
        if start: return self.answer(206, BODY[start:], ETag=tag, Content_Range=f'bytes {start}-{len(BODY)-1}/{len(BODY)}')
        self.answer(200, BODY if get else b'', length=len(BODY), ETag=tag, Accept_Ranges='bytes')
    def log_message(self, *a): pass

class Server(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    def handle_error(self, *a): pass       # the app hangs up on purpose

old = open(HOME + '/port').read() if os.path.exists(HOME + '/port') else '0'      # same port after a restart
server = Server(('127.0.0.1', int(old)), Handler)
with open(HOME + '/port', 'w') as f: f.write(str(server.server_address[1]))

def stop_with_the_test():       # also when the test crashes, which some do on purpose
    parent = os.getppid()
    while os.getppid() == parent: time.sleep(0.1)
    os._exit(0)
threading.Thread(target=stop_with_the_test, daemon=True).start()
server.serve_forever()
