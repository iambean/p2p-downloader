import os,sys,json,threading
from pathlib import Path
res=Path(__file__).resolve().parent
sys.path.insert(0,str(res))
from frame.v2.web_share import Share
root=Path(os.environ['FRAME_V2_LAB'])
if (res/'MORA_FRAME_V2').exists():os.environ['MORA_ACTIVATED']='1'
if os.access(root,os.W_OK):raise PermissionError('read-only-required')
server=Share(root,sys.argv[1])
threading.Thread(target=server.serve_forever,daemon=True).start()
link='http://'+server.addr+'/'+server.key+'/'
print(json.dumps(dict(running=True,address=server.addr,url=link,local_url=link)),flush=True)
try:sys.stdin.buffer.read(1)
finally:
    server.revoked.set()
    server.shutdown()
    server.server_close()
