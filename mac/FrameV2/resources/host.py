from pathlib import Path
import os, sys, json
resources=Path(__file__).resolve().parent
sys.path.insert(0,str(resources))
from frame.v2.runtime import Engine
from frame.v2.attachments import activated
from frame.v2.sandbox import writer,atomic,raw,safe
from frame.v2.volumes import VolumeError,require

if (resources/'MORA_FRAME_V2').is_file():os.environ['MORA_ACTIVATED']='1'
root=Path(os.environ['FRAME_V2_LAB'])
os.umask(0o077)
require(Path.home()==root/'home','wrong-home')
safe(root)
test=root.parent==Path('/private/tmp') and root.name.startswith('frame-studio-test-')
require(activated(root) or test,'wrong-target')
require(not (root/'library-copy.json').exists(),'wrong-profile')

def infer(config,data):
    request=dict(broker=config,evidence=data)
    sys.stdout.buffer.write(json.dumps(request,separators=(',',':')).encode()+b'\n')
    sys.stdout.buffer.flush()
    result=json.loads(sys.stdin.buffer.readline(1024*1024))
    require(isinstance(result,dict) and result,'provider-failed')
    return result
with writer(root):
    if not (root/'workbench.json').exists():atomic(root/'workbench.json',raw({'schema':1}))
    s=Engine(root,resources,infer)
try:
    for line in sys.stdin.buffer:
        try:
            require(len(line)<1024*1024,'too-large')
            req=json.loads(line)
            with writer(root):
                result=s.dispatch(req['method'],req.get('params') or {})
            answer=dict(ok=True,result=result)
            if s.outbox:
                answer['schedule']=s.outbox
                s.outbox=None
        except VolumeError as exc:answer=dict(ok=False,error=str(exc))
        except OSError as exc:answer=dict(ok=False,error='io-'+str(exc.errno))
        except Exception as exc:answer=dict(ok=False,error='invalid-'+type(exc).__name__)
        sys.stdout.buffer.write(json.dumps(answer,ensure_ascii=False,separators=(',',':')).encode()+b'\n')
        sys.stdout.buffer.flush()
finally:s.close()
