import zipfile,random
random.seed(4)
W="the mason walked over cold ground while rain fell softly upon grey stone walls and nobody spoke because winter had come early that year".split()
def sent(n): 
    w=[random.choice(W) for _ in range(n)]; w[0]=w[0].capitalize(); return " ".join(w)+"."
def ch(i):
    b=f"<h2>Chapter {i}</h2><p class='s'>The <i>Beginning</i></p>"
    b+="<p>“Where is Mr. Builder?” she <em>asked</em>. “I need him <b>now</b>!” Nobody answered&#8230; He had gone.</p>"
    b+="<p>* * *</p><p>It cost 3.50&#160;pounds, no more. J.&#160;R. Smith said so; it&#8217;s <i>true.</i> The <span>cathe</span>dral stood.</p>"
    b+="<ul><li>One item</li><li>Another <a href='#x'>linked</a> item.</li></ul>"
    for k in range(7):
        b+="<p>"+" ".join(sent(random.randint(4,30)) for _ in range(random.randint(1,7)))+"</p>"
        if k==3: b+="<blockquote><p>“Come in,” said Tom, “and shut the door.”</p><p>“No.”</p></blockquote><hr/><p><img src='x.png' alt='pic'/></p>"
    return f"<html xmlns='http://www.w3.org/1999/xhtml'><head><title>c{i}</title></head><body>{b}</body></html>"
import sys
z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("mimetype","application/epub+zip")
z.writestr("META-INF/container.xml","<?xml version='1.0'?><container version='1.0' xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='c.opf' media-type='application/oebps-package+xml'/></rootfiles></container>")
N=6
for i in range(1,N+1): z.writestr(f"c{i}.xhtml",ch(i))
z.writestr("toc.ncx","<?xml version='1.0'?><ncx xmlns='http://www.daisy.org/z3986/2005/ncx/' version='2005-1'><navMap>"+"".join(f"<navPoint id='n{i}' playOrder='{i}'><navLabel><text>Chapter {i}</text></navLabel><content src='c{i}.xhtml'/></navPoint>" for i in range(1,N+1))+"</navMap></ncx>")
z.writestr("c.opf","<?xml version='1.0'?><package xmlns='http://www.idpf.org/2007/opf' version='2.0' unique-identifier='i'><metadata xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:title>Tricky</dc:title><dc:identifier id='i'>x</dc:identifier><dc:language>en</dc:language></metadata><manifest><item id='t' href='toc.ncx' media-type='application/x-dtbncx+xml'/>"+"".join(f"<item id='c{i}' href='c{i}.xhtml' media-type='application/xhtml+xml'/>" for i in range(1,N+1))+"</manifest><spine toc='t'>"+"".join(f"<itemref idref='c{i}'/>" for i in range(1,N+1))+"</spine></package>")
z.close()
