"""Run only the signed QA target, using a local fixture and a new disposable profile."""
from http.server import ThreadingHTTPServer,BaseHTTPRequestHandler
import json,os,sys,tempfile,subprocess,threading,urllib.request
from pathlib import Path

app=Path(__file__).resolve().parents[2]/'.build/FrameTests/FrameTests.app/Contents'

class Media(BaseHTTPRequestHandler):
    def log_message(self,*args):pass
    def do_HEAD(self):
        if self.path!='/sample.mp4':return self.send_error(404)
        data=(app/'Resources/Samples/2.bin').read_bytes()
        self.send_response(200)
        self.send_header('Content-Type','video/mp4')
        self.send_header('Content-Length',str(len(data)))
        self.end_headers()
        return data
    def do_POST(self):
        if self.path!='/v1/chat/completions' or 'Authorization' in self.headers:return self.send_error(403)
        msg=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        data=json.loads(msg['messages'][1]['content'])
        if msg['model']!='test-local' or (data!={'probe':'text'} and
                (set(data)!={'name','folder','title','duration','rule'} or '/private/' in str(data))):
            return self.send_error(403)
        reply={'title':'ok'} if 'probe' in data else {'title':'候选片名','reason':'按测试样片命名'}
        body=json.dumps({'choices':[{'message':{'content':json.dumps(reply)}}]}).encode()
        self.send_response(200)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        data=self.do_HEAD()
        if data:self.wfile.write(data)

def shutdown(root):
    settings=root/'queue/aria2-gui/rpc.json'
    if not settings.is_file() or settings.resolve()!=settings:return
    config=json.loads(settings.read_bytes())
    url='http://127.0.0.1:%d/jsonrpc'%int(config['port'])
    rpc=dict(jsonrpc='2.0',id='qa',method='aria2.shutdown',params=['token:'+config['secret']])
    local=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with local.open(url,json.dumps(rpc).encode(),timeout=3) as r:
            assert json.load(r).get('result')=='OK'
    except OSError:pass

if __name__=='__main__':
    os.umask(0o077)
    root=Path(os.environ['TEST_ROOT'] if 'TEST_ROOT' in os.environ else tempfile.mkdtemp(prefix='frame-studio-test-',dir='/private/tmp'))
    assert root.name.startswith('frame-studio-test-') and root.parent==Path('/private/tmp') and root.resolve()==root
    assert not (root/'library-copy.json').exists() and not (root/'queue').exists()
    (root/'checks').mkdir(exist_ok=True)
    print('QA',root,flush=True)
    with ThreadingHTTPServer(('127.0.0.1',0),Media) as http:
        threading.Thread(target=http.serve_forever,daemon=True).start()
        try:
            env=dict(os.environ,TEST_ROOT=str(root),QA_PORT=str(http.server_port))
            ret=subprocess.run([app/'MacOS/FrameTests'],env=env,timeout=245)
        finally:
            http.shutdown()
            shutdown(root)
        sys.exit(ret.returncode)
