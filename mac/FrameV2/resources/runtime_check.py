"""Check local runtime prerequisites without accessing a library."""
import json,sys,shutil
print(json.dumps(dict(python=list(sys.version_info[:2]),executables={key:bool(shutil.which(key)) for key in ('ffmpeg','ffprobe','aria2c','yt-dlp')})))
