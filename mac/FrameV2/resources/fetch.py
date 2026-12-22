"""Single-file Fetch handoff for the selected V2 profile."""
import sys,os,json
from pathlib import Path
directory=Path(__file__).resolve().parent
sys.path.insert(0,str(directory if (directory/'frame').is_dir() else directory.parents[1]/'frame'))
from frame.v2.studio import Studio
from frame.v2.sandbox import writer,atomic,raw,uid,safe
from frame.v2.volumes import child,require,VolumeError

def receive():
    os.umask(0o077)
    if (directory/'MORA_FRAME_V2').is_file():os.environ['MORA_ACTIVATED']='1'
    root=safe(Path(os.environ['FRAME_V2_LAB']))
    req=json.loads(sys.stdin.buffer.readline(1024*1024))
    require(req.get('method')=='register_completed','unsupported')
    with writer(root):
        from frame.v2.runtime import require_writable
        require_writable(root)
        s=Studio(root)
        try:
            result=s.dispatch('register_completed',req['params'])
            result['asset']={'asset_uuid':result['item_id']}
            if result['status']=='registered':
                inbox=child(root,'fetch-events')
                inbox.mkdir(exist_ok=True)
                atomic(child(inbox,uid()+'.json'),raw({'id':result['item_id']}))
            return dict(ok=True,result=result)
        finally:s.close()

if __name__=='__main__':
    try:print(json.dumps(receive()))
    except Exception as exc:
        print(json.dumps(dict(ok=False,error=str(exc) if isinstance(exc,VolumeError) else 'invalid-completion')))
        sys.exit(1)
