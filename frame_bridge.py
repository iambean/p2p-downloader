"""Start the Fetch dispatcher with the active Frame V2 handoff."""
from pathlib import Path
import sys,os,shlex
here=Path(__file__).resolve().parent
res=here.parent
sys.path[:0]=[str(res),str(here)]
from frame.v2.sandbox import safe
from frame.v2.volumes import child,require

def main():
    os.umask(0o077)
    live=(res/'MORA_FRAME_V2').is_file()
    if live:os.environ['MORA_ACTIVATED']='1'
    root=safe(Path(os.environ['FRAME_V2_LAB']))
    from frame.v2.attachments import activated
    require(live==activated(root),'wrong-release-profile')
    queue=Path.home()/'.local/share/p2p-downloader' if live else child(root,'queue')
    require((live or Path.home()==root/'home') and sys.argv[1:]==['--state-dir',str(queue)],'private-state-required')
    require(not (root/'library-copy.json').exists(),'private-library-only')
    os.environ.update(MORA_FRAME_ROOT=str(res),PYTHON=sys.executable,
                      MORA_FRAME_ARCHIVE_COMMAND=shlex.join([sys.executable,'-IBS',str(res/'fetch.py')]))
    from gui_bridge import main as run
    return run()
if __name__=='__main__':sys.exit(main())
