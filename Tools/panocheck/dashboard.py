#!/usr/bin/env python3
"""
dashboard.py — a live corpus dashboard you can leave open while the engine is
being worked on.

WHY THIS EXISTS, and why it is separate from panocheck's own report.html:

`report.html` is a snapshot: it answers "how did this run go". While an algorithm
is being iterated on, the question is different — "is it getting BETTER, and can
I see the seam with my own eyes". Those need history and pixels, which a snapshot
report deliberately does not carry.

So this tool does three things panocheck does not:

  1. APPENDS every run to history.jsonl, keyed by git revision, so a metric can
     be plotted over time instead of compared against a single frozen baseline.
     A regression is then visible as a shape, not as a number you have to
     remember.
  2. Builds a TILE PYRAMID per stitched output so the panorama can be panned and
     zoomed to 1:1 in a browser. A 167 MP panorama cannot be put in an <img>;
     and a 2000 px overview cannot show a 30 px seam, which is exactly the defect
     under investigation. Both facts have to be true at once, so it has to tile.
  3. Writes a page that POLLS for new data and re-renders in place, keeping the
     viewer's zoom/pan position. Re-running the corpus updates the page under
     you without losing where you were looking.

Usage:
    python3 Tools/panocheck/dashboard.py --out /tmp/pc-run --serve

Re-run it after each panocheck run; it is incremental (tiles are only rebuilt for
outputs whose content hash changed).
"""
import argparse, hashlib, json, os, shutil, subprocess, sys, time
from pathlib import Path

TILE = 512
# Zoom levels as downscale factors. 1 = native (needed to judge a seam at 1:1);
# the rest let the viewer zoom out without the browser having to hold the whole
# panorama in memory.
LEVELS = [1, 4, 16]


def sh(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)  # nosemgrep: dangerous-subprocess-use-audit (fixed commands, no shell)


def have_magick():
    return shutil.which("magick") is not None


def image_size(path):
    r = sh(["magick", "identify", "-format", "%w %h", str(path) + "[0]"])
    if r.returncode != 0:
        return None
    try:
        w, h = r.stdout.strip().split()[:2]
        return int(w), int(h)
    except Exception:
        return None


def file_key(path):
    """Cheap content key: size + mtime. A stitch rewritten with identical bytes
    is rare enough that a full hash is not worth the read of a 46 MB HEIC."""
    st = os.stat(path)
    return hashlib.sha1(f"{st.st_size}:{int(st.st_mtime)}".encode()).hexdigest()[:16]


def build_tiles(src, dest_dir, case_id):
    """Tile `src` into dest_dir/<case>/z<level>/<row>_<col>.jpg.

    Skipped entirely when the source has not changed since the last run — tiling
    a 167 MP panorama is the slowest thing this script does, and during an
    iteration loop most cases are unchanged."""
    size = image_size(src)
    if not size:
        return None
    w, h = size
    out = dest_dir / case_id
    stamp = out / ".key"
    key = file_key(src)
    if stamp.exists() and stamp.read_text().strip() == key:
        meta = out / "meta.json"
        if meta.exists():
            return json.loads(meta.read_text())
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True, exist_ok=True)

    levels = []
    for lv in LEVELS:
        lw, lh = max(1, w // lv), max(1, h // lv)
        zdir = out / f"z{lv}"
        zdir.mkdir(exist_ok=True)
        # One decode per level, cropped into tiles in a single pass. %[fx:...]
        # naming is avoided (fragile across IM versions) in favour of index
        # naming plus an explicit column count.
        cols = (lw + TILE - 1) // TILE
        rows = (lh + TILE - 1) // TILE
        cmd = ["magick", str(src) + "[0]"]
        if lv != 1:
            cmd += ["-resize", f"{lw}x{lh}!"]
        cmd += ["-crop", f"{TILE}x{TILE}", "+repage", "+adjoin",
                "-quality", "82", str(zdir / "t_%d.jpg")]
        r = sh(cmd)
        if r.returncode != 0:
            print(f"  ! tiling failed for {case_id} z{lv}: {r.stderr.strip()[:200]}", file=sys.stderr)
            return None
        levels.append({"level": lv, "w": lw, "h": lh, "cols": cols, "rows": rows})
        print(f"  tiled {case_id} z{lv}: {cols}x{rows}")
    meta = {"id": case_id, "width": w, "height": h, "tile": TILE, "levels": levels}
    (out / "meta.json").write_text(json.dumps(meta))
    stamp.write_text(key)
    return meta


def git(args, repo):
    r = sh(["git", "-C", str(repo)] + args)
    return r.stdout.strip() if r.returncode == 0 else ""


def collect(out_dir, repo):
    sc = out_dir / "scorecard.json"
    if not sc.exists():
        raise SystemExit(f"no scorecard.json in {out_dir} — run panocheck first")
    data = json.loads(sc.read_text())
    cases = data.get("cases", [])
    run = {
        "t": int(time.time()),
        "rev": git(["rev-parse", "--short", "HEAD"], repo),
        "dirty": bool(git(["status", "--porcelain"], repo)),
        "subject": git(["log", "-1", "--pretty=%s"], repo)[:90],
        "cases": {},
    }
    for c in cases:
        m = c.get("metrics", {}) or {}
        q = c.get("quality", {}) or {}
        def g(k, d=None):
            return m.get(k, q.get(k, d))
        run["cases"][c["id"]] = {
            "grade": g("grade", "?"),
            "residualP50": g("residualP50"),
            "residualP90": g("residualP90"),
            "residualMax": g("residualMax"),
            "seamStepP95": g("seamStepP95"),
            "ghostEnergy": g("ghostEnergy"),
            "coverage": g("coverage"),
            "framesUsed": g("framesUsed"),
            "framesSupplied": g("framesSupplied"),
            "megapixels": g("megapixels"),
            "seconds": g("durationSeconds"),
        }
    return run


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, help="panocheck --out directory")
    ap.add_argument("--site", default=None, help="where to write the dashboard (default <out>/dashboard)")
    ap.add_argument("--history", default=None, help="history.jsonl (default <site>/history.jsonl)")
    ap.add_argument("--repo", default=".", help="repo root for git metadata")
    ap.add_argument("--serve", action="store_true", help="serve the dashboard and print the URL")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--no-tiles", action="store_true", help="skip the tile pyramid (metrics only)")
    a = ap.parse_args()

    out_dir = Path(a.out).expanduser().resolve()
    site = Path(a.site).expanduser().resolve() if a.site else out_dir / "dashboard"
    site.mkdir(parents=True, exist_ok=True)
    hist_path = Path(a.history).expanduser().resolve() if a.history else site / "history.jsonl"

    run = collect(out_dir, Path(a.repo).resolve())

    # History is append-only and keyed by (rev, dirty, t): an iteration loop
    # produces many runs at the same revision with a dirty tree, and each is a
    # real data point — collapsing them by revision would hide the iteration.
    with hist_path.open("a") as f:
        f.write(json.dumps(run) + "\n")

    history = [json.loads(l) for l in hist_path.read_text().splitlines() if l.strip()]

    tiles = {}
    if not a.no_tiles and have_magick():
        results = out_dir / "results"
        if results.is_dir():
            tdir = site / "tiles"
            tdir.mkdir(exist_ok=True)
            for f in sorted(results.iterdir()):
                if f.suffix.lower() in (".heic", ".png", ".jpg", ".jpeg", ".tif", ".tiff"):
                    meta = build_tiles(f, tdir, f.stem)
                    if meta:
                        tiles[f.stem] = meta
    elif not have_magick():
        print("! ImageMagick not found — dashboard will show metrics only", file=sys.stderr)

    # Adopt any tile set already on disk that this run did not rebuild. Tiles are
    # expensive and they outlive a single run, but data.json is rewritten whole —
    # so without this, ONE refresh from a run that kept no outputs (or a --no-tiles
    # refresh) silently deletes every working viewer and leaves the case names
    # pointing at anchors that no longer exist. Which is exactly what happened.
    tdir = site / "tiles"
    if tdir.is_dir():
        for sub in sorted(tdir.iterdir()):
            meta = sub / "meta.json"
            if sub.is_dir() and meta.exists() and sub.name not in tiles:
                try:
                    tiles[sub.name] = json.loads(meta.read_text())
                except Exception:
                    pass

    (site / "data.json").write_text(json.dumps({
        "generated": int(time.time()),
        "latest": run,
        "history": history[-400:],
        "tiles": tiles,
    }))
    (site / "index.html").write_text(PAGE)
    print(f"dashboard: {site/'index.html'}  ({len(history)} runs, {len(tiles)} viewers)")

    if a.serve:
        os.chdir(site)
        import http.server, socketserver, threading, webbrowser
        handler = http.server.SimpleHTTPRequestHandler
        socketserver.TCPServer.allow_reuse_address = True
        with socketserver.TCPServer(("127.0.0.1", a.port), handler) as httpd:
            url = f"http://127.0.0.1:{a.port}/"
            print(f"serving {url}  (ctrl-c to stop)")
            threading.Timer(0.5, lambda: webbrowser.open(url)).start()
            httpd.serve_forever()


PAGE = r"""<!doctype html>
<meta charset="utf-8">
<title>Pano Owl — corpus</title>
<style>
:root{--bg:#0e1116;--fg:#e6edf3;--dim:#8b949e;--line:#222a35;--ok:#3fb950;--warn:#d29922;--bad:#f85149;--acc:#58a6ff}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:13px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace}
header{padding:14px 18px;border-bottom:1px solid var(--line);display:flex;gap:16px;align-items:baseline;flex-wrap:wrap;position:sticky;top:0;background:var(--bg);z-index:5}
h1{font-size:15px;margin:0;font-weight:600;letter-spacing:.02em}
.dim{color:var(--dim)}
.live{color:var(--ok)}
table{border-collapse:collapse;width:100%}
th,td{text-align:right;padding:6px 10px;border-bottom:1px solid var(--line);white-space:nowrap}
th{color:var(--dim);font-weight:500;text-align:right;position:sticky;top:49px;background:var(--bg)}
td.id,th.id{text-align:left}
.grade{padding:1px 7px;border-radius:9px;font-size:11px}
.g-excellent,.g-good{background:#12341c;color:var(--ok)}
.g-fair{background:#3a2d0b;color:var(--warn)}
.g-poor,.g-unusable{background:#3d1418;color:var(--bad)}
.better{color:var(--ok)} .worse{color:var(--bad)}
.spark{display:block}
section{padding:16px 18px}
.viewer{border:1px solid var(--line);border-radius:6px;overflow:hidden;margin:14px 0;background:#000}
.vhead{display:flex;gap:14px;align-items:center;padding:7px 10px;background:#151b23;border-bottom:1px solid var(--line);flex-wrap:wrap}
.vbody{position:relative;height:520px;overflow:hidden;cursor:grab;touch-action:none}
.vbody.drag{cursor:grabbing}
.vbody img{position:absolute;image-rendering:auto;user-select:none;-webkit-user-drag:none}
button{background:#20262e;color:var(--fg);border:1px solid var(--line);border-radius:5px;padding:3px 9px;cursor:pointer;font:inherit}
button:hover{border-color:var(--acc)}
a{color:var(--acc)}
</style>
<header>
  <h1>Pano Owl — stitch corpus</h1>
  <span id="meta" class="dim"></span>
  <span id="live" class="live"></span>
</header>
<section>
  <table id="tbl"></table>
</section>
<section id="viewers"></section>
<script>
const METRICS=[["residualP50","P50",2],["residualP90","P90",2],["residualMax","max",1],
               ["seamStepP95","seam",2],["ghostEnergy","ghost",3],["coverage","cov",3]];
// Lower is better for everything except coverage.
const HIGHER_BETTER=new Set(["coverage"]);
let lastGen=0, viewers={};

function fmt(v,d){return (v===null||v===undefined)?"·":(typeof v==="number"?v.toFixed(d):v);}

function spark(vals,w=90,h=18){
  const v=vals.filter(x=>typeof x==="number"&&isFinite(x));
  if(v.length<2)return"";
  const mn=Math.min(...v),mx=Math.max(...v),r=(mx-mn)||1;
  const pts=v.map((x,i)=>`${(i/(v.length-1))*w},${h-((x-mn)/r)*h}`).join(" ");
  const last=v[v.length-1],first=v[0];
  const col=last<first?"var(--ok)":last>first?"var(--bad)":"var(--dim)";
  return `<svg class="spark" width="${w}" height="${h}"><polyline fill="none" stroke="${col}" stroke-width="1.4" points="${pts}"/></svg>`;
}

function render(d){
  const L=d.latest, hist=d.history;
  document.getElementById("meta").textContent =
    `${L.rev}${L.dirty?"+dirty":""} · ${L.subject} · ${new Date(L.t*1000).toLocaleTimeString()} · ${hist.length} runs`;

  const ids=Object.keys(L.cases).sort();
  let html=`<tr><th class="id">case</th><th>grade</th>`;
  METRICS.forEach(([,lbl])=>html+=`<th>${lbl}</th><th></th>`);
  html+=`<th>frames</th><th>MP</th><th>s</th></tr>`;
  for(const id of ids){
    const c=L.cases[id];
    const hasView = !!d.tiles[id];
    html+=`<tr><td class="id">${hasView?`<a href="#v-${id}">${id}</a>`:`<span class="dim" title="no preview — re-run panocheck with --keep-outputs">${id}</span>`}</td>`;
    html+=`<td><span class="grade g-${c.grade}">${c.grade}</span></td>`;
    for(const [k,,dec] of METRICS){
      const series=hist.map(r=>r.cases[id]?r.cases[id][k]:null);
      const prev=[...series].slice(0,-1).filter(x=>typeof x==="number").pop();
      const cur=c[k];
      let cls="";
      if(typeof cur==="number"&&typeof prev==="number"&&cur!==prev){
        const improved = HIGHER_BETTER.has(k) ? cur>prev : cur<prev;
        cls = improved?"better":"worse";
      }
      html+=`<td class="${cls}">${fmt(cur,dec)}</td><td>${spark(series)}</td>`;
    }
    html+=`<td>${c.framesUsed??"·"}/${c.framesSupplied??"·"}</td>`;
    html+=`<td>${fmt(c.megapixels,0)}</td><td>${fmt(c.seconds,0)}</td></tr>`;
  }
  document.getElementById("tbl").innerHTML=html;

  const host=document.getElementById("viewers");
  for(const id of Object.keys(d.tiles).sort()){
    if(!viewers[id]){
      const box=document.createElement("div");
      box.className="viewer"; box.id="v-"+id;
      box.innerHTML=`<div class="vhead"><b>${id}</b>
        <span class="dim">${d.tiles[id].width}x${d.tiles[id].height}</span>
        <button data-z="in">+</button><button data-z="out">-</button>
        <button data-z="fit">fit</button><button data-z="one">1:1</button>
        <span class="dim" data-role="zoom"></span>
        <span class="dim">drag to pan · wheel to zoom</span></div>
      <div class="vbody"></div>`;
      host.appendChild(box);
      viewers[id]=makeViewer(box,d.tiles[id]);
    } else {
      viewers[id].refresh(d.tiles[id]);
    }
  }
}

function makeViewer(box,meta){
  const body=box.querySelector(".vbody"), zlab=box.querySelector('[data-role=zoom]');
  let scale=1, ox=0, oy=0, gen=0;
  function fit(){ scale=Math.min(body.clientWidth/meta.width, body.clientHeight/meta.height);
                  ox=(body.clientWidth-meta.width*scale)/2; oy=(body.clientHeight-meta.height*scale)/2; draw(); }
  function pickLevel(){ // smallest downscale whose pixels still exceed what we display
    let best=meta.levels[meta.levels.length-1];
    for(const l of meta.levels) if(1/l.level>=scale*0.9){best=l;break;}
    return best;
  }
  function draw(){
    const lv=pickLevel(), f=lv.level, s=scale*f, g=++gen;
    const seen=new Set();
    const x0=Math.max(0,Math.floor((-ox)/(meta.tile*s))), y0=Math.max(0,Math.floor((-oy)/(meta.tile*s)));
    const x1=Math.min(lv.cols-1,Math.ceil((body.clientWidth-ox)/(meta.tile*s)));
    const y1=Math.min(lv.rows-1,Math.ceil((body.clientHeight-oy)/(meta.tile*s)));
    for(let r=y0;r<=y1;r++)for(let c=x0;c<=x1;c++){
      const key=`${f}_${r}_${c}`; seen.add(key);
      let im=body.querySelector(`[data-k="${key}"]`);
      if(!im){
        im=new Image(); im.dataset.k=key; im.draggable=false;
        im.src=`tiles/${meta.id}/z${f}/t_${r*lv.cols+c}.jpg`;
        im.onerror=()=>im.remove();
        body.appendChild(im);
      }
      im.style.left=(ox+c*meta.tile*s)+"px"; im.style.top=(oy+r*meta.tile*s)+"px";
      im.style.width=(meta.tile*s)+"px"; im.style.height=(meta.tile*s)+"px";
      im.dataset.g=g;
    }
    body.querySelectorAll("img").forEach(im=>{ if(im.dataset.g!=g) im.remove(); });
    zlab.textContent=(scale*100).toFixed(0)+"%";
  }
  function zoomAt(cx,cy,k){
    const nx=cx-(cx-ox)*k, ny=cy-(cy-oy)*k;
    scale*=k; ox=nx; oy=ny; draw();
  }
  body.addEventListener("wheel",e=>{e.preventDefault();zoomAt(e.offsetX,e.offsetY,e.deltaY<0?1.2:1/1.2);},{passive:false});
  let dragging=false,px=0,py=0;
  body.addEventListener("pointerdown",e=>{dragging=true;px=e.clientX;py=e.clientY;body.classList.add("drag");body.setPointerCapture(e.pointerId);});
  body.addEventListener("pointermove",e=>{if(!dragging)return;ox+=e.clientX-px;oy+=e.clientY-py;px=e.clientX;py=e.clientY;draw();});
  body.addEventListener("pointerup",e=>{dragging=false;body.classList.remove("drag");});
  box.querySelectorAll("[data-z]").forEach(b=>b.onclick=()=>{
    const m=b.dataset.z;
    if(m==="fit")fit();
    else if(m==="one"){const cx=body.clientWidth/2,cy=body.clientHeight/2;zoomAt(cx,cy,1/scale);}
    else zoomAt(body.clientWidth/2,body.clientHeight/2,m==="in"?1.4:1/1.4);
  });
  fit();
  return {refresh(m){ // same case restitched: drop cached tiles, KEEP zoom/pan
      Object.assign(meta,m); body.querySelectorAll("img").forEach(i=>i.remove()); draw(); }};
}

async function poll(){
  try{
    const d=await (await fetch("data.json?_="+Date.now())).json();
    if(d.generated!==lastGen){ lastGen=d.generated; render(d);
      document.getElementById("live").textContent="updated "+new Date().toLocaleTimeString(); }
  }catch(e){}
  setTimeout(poll,3000);
}
poll();
</script>
"""

if __name__ == "__main__":
    main()
