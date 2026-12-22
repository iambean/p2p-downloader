from pathlib import Path
import os,sys,struct,json
sys.path.insert(0,str(Path(__file__).resolve().parent))
from frame.v2.playback import MediaInput
from frame.v2.volumes import require

def send(v):
    raw=v if isinstance(v,bytes) else json.dumps(v).encode()
    sys.stdout.buffer.write(struct.pack('>I',len(raw))+raw)
    sys.stdout.buffer.flush()

if (Path(__file__).parent/'MORA_FRAME_V2').is_file():os.environ['MORA_ACTIVATED']='1'
root=Path(os.environ['FRAME_V2_LAB'])
require(not os.access(root,os.W_OK) and sys.argv[1] in ('reveal','stream'),'bad-mode')
req=json.loads(sys.stdin.buffer.readline(4096))
with MediaInput(root,req,lambda progress:send(dict(progress=progress))) as media:
    if sys.argv[1]=='reveal':
        send(dict(path=str(media.path)))
    else:
        send(dict(ready=True,size=media.size,hashedBytes=media.hashed))
        while msg:=sys.stdin.buffer.read(12):
            send(media.read(*struct.unpack('>QI',msg)))
