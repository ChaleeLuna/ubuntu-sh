import http.server,json,urllib.parse as u
class H(http.server.BaseHTTPRequestHandler):
    def log_message(s,*a): pass
    def ok(s,o):
        b=json.dumps(o).encode(); s.send_response(200); s.send_header("Content-Type","application/json"); s.end_headers(); s.wfile.write(b)
    def do_GET(s):
        if s.path.endswith("/getUpdates"): return s.ok({"ok":True,"result":[{"update_id":1,"message":{"chat":{"id":4242,"first_name":"Yod"},"text":"hi"}}]})
        print("PUSH",u.unquote_plus(s.path),flush=True); s.ok({"ok":True})
    def do_POST(s):
        b=s.rfile.read(int(s.headers["Content-Length"])).decode()
        if "/v2/bot/message" in s.path: print("LINE",json.loads(b)["messages"][0]["text"].replace("\n"," | "),flush=True); return s.ok({})
        print("TG",u.parse_qs(b)["text"][0].replace("\n"," | "),flush=True); s.ok({"ok":True})
http.server.HTTPServer(("127.0.0.1",9888),H).serve_forever()
