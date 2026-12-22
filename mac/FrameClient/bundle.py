"""Assemble the production client UI. Keep the pilot, archive, player and downloader independent."""
from pathlib import Path
import sys

here=Path(__file__).resolve().parent
assets=here.parent/'Resources'
v2=assets/'v2'

def build(target):
    target=target.resolve()
    if target.name!='FrameLibrary' or not target.is_dir() or target==assets/'FrameLibrary' or str(target).startswith('/Applications/'):
        raise ValueError('use a staging bundle')
    def put(name,text):
        if (target/name).is_symlink():raise ValueError('unexpected link in staging bundle')
        (target/name).write_text(text.rstrip()+'\n',encoding='utf-8')
        (target/name).chmod(0o644)
    markup=(v2/'index.html').read_text()
    shelf=markup[markup.index('<div id="shell"'):markup.index('<dialog id="disks"')]
    title='</div>\n <div id="scroll">'
    assert shelf.count(title)==1
    shelf=shelf.replace(title,''' <button id="chooseRows">选择</button></div>
 <div id="batch" hidden><button id="choosePage">选择本页</button><button id="editChosen" class="primary" disabled>整理所选（0）</button></div>
 <div id="scroll">''')
    shelf=shelf.replace('<button role="menuitem" data-item-action="append">加入播放列表</button>',
          '<button role="menuitem" data-item-action="edit">整理系列和集号</button><button role="menuitem" data-item-action="copy-image">复制图片</button>')
    template='''<section id="frameView" hidden></section>
<template id="frameTemplate">
<link rel="stylesheet" href="shelf.css">
<div class="clientBody protected">'''+shelf+'''
<datalist id="knownWorks"></datalist><div id="toast" role="status" hidden></div></div></template>
<script src="shelf.js"></script><script src="client.js"></script>'''
    base=assets/'FrameLibrary'
    html=(base/'library.html').read_text()
    assert html.count('<script src="library.js">')==1
    put('library.html',html.replace('</head>','<link rel="stylesheet" href="client.css"></head>').replace('<script src="library.js">',template+'<script src="library.js">'))
    put('library.js',(base/'library.js').read_text())
    put('client.js',(here/'client.js').read_text())
    put('client.css',(here/'client.css').read_text())
    put('shelf.js','function mountFrameCatalog(document,frameClientHooks){\n'+(v2/'quality.js').read_text()+'\n'+(v2/'catalog.js').read_text()+'\n}')
    put('shelf.css',(v2/'catalog.css').read_text().replace(':root{',':host{')+'\n'+(here/'shelf.css').read_text())

if __name__=='__main__':
    build(Path(sys.argv[1]))
