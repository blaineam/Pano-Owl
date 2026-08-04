import json, os, subprocess, sys, urllib.request
ROOT = os.path.expanduser("~/PanoOwlCorpus")
def get(url):
    with urllib.request.urlopen(url, timeout=60) as r: return r.read()
def api(url): return json.loads(get(url))

SSAR = "https://api.github.com/repos/SSARCandy/panoramas-image-stitching/contents/input_image"
CV   = "https://raw.githubusercontent.com/opencv/opencv_extra/master/testdata/stitching"

ssar = {
 "parrington": dict(cam="Canon (academic set)", scen=["cylindrical-pan","classic-benchmark"], proj="cylindrical"),
 "grail":      dict(cam="unknown (academic set)", scen=["cylindrical-pan","low-texture-wall"], proj="cylindrical"),
 "library":    dict(cam="unknown (academic set)", scen=["cylindrical-pan","repetitive-texture"], proj="cylindrical"),
 "Xue-Mountain-Enterance": dict(cam="Nikon DSLR", scen=["cylindrical-pan","outdoor-distant"], proj="cylindrical"),
}
cvsets = {
 "newspaper": dict(files=[f"newspaper{i}.jpg" for i in (1,2,3,4)], cam="unknown", geom="planar", proj="planar",
                   scen=["planar-scan","flat-subject"], note="Translating scan of a flat subject - the affine/planar path."),
 "boat":      dict(files=[f"boat{i}.jpg" for i in range(1,7)], cam="unknown 10MP", geom="rotational", proj="spherical",
                   scen=["scale-rotation","detector-stress"], note="Classic scale+rotation sequence. Hard registration case."),
 "budapest":  dict(files=[f"budapest{i}.jpg" for i in range(1,7)], cam="unknown", geom="rotational", proj="spherical",
                   scen=["low-texture-wall","indoor"], note="Low-texture interior."),
 "opencv-a":  dict(files=["a1.png","a2.png","a3.png"], cam="unknown", geom="rotational", proj="spherical",
                   scen=["classic-benchmark","reference-output"], note="OpenCV regression set. a_result.png is a REFERENCE OUTPUT."),
 "opencv-b":  dict(files=["b1.png","b2.png"], cam="unknown", geom="rotational", proj="spherical",
                   scen=["classic-benchmark","reference-output"], note="OpenCV regression set. b_result.png is a REFERENCE OUTPUT."),
 "prague":    dict(files=["prague1.jpg","prague2.jpg"], cam="unknown", geom="rotational", proj="spherical",
                   scen=["two-frame"], note="Minimal two-frame pair."),
 "s-pair":    dict(files=["s1.jpg","s2.jpg"], cam="unknown", geom="rotational", proj="spherical",
                   scen=["two-frame"], note="Minimal two-frame pair."),
}
extra = {"opencv-a": "a_result.png", "opencv-b": "b_result.png"}
total = 0
def write_case(d, cid, cam, scen, n, geom, proj, note, focals=None):
    m = {"id": cid, "camera": cam, "scenario": scen, "frames": n,
         "geometry": geom, "projection": proj, "notes": note, "expect": {"outcome": "success"}}
    if focals: m["notes"] += f" Ground-truth focal lengths supplied (see focals.json)."
    open(os.path.join(d, "case.json"), "w").write(json.dumps(m, indent=2) + "\n")

for name, cfg in ssar.items():
    d = os.path.join(ROOT, "public", name); os.makedirs(d, exist_ok=True)
    items = api(f"{SSAR}/{name}")
    imgs = [x for x in items if x["name"].lower().endswith((".jpg",".jpeg",".png"))]
    for x in imgs:
        p = os.path.join(d, x["name"])
        if not os.path.exists(p): open(p,"wb").write(get(x["download_url"]))
        total += x["size"]
    focals = {}
    for x in items:
        if x["name"] == "image_list.txt":
            txt = get(x["download_url"]).decode()
            open(os.path.join(d,"image_list.txt"),"w").write(txt)
            for line in txt.splitlines():
                if line.startswith("#") or not line.strip(): continue
                parts = line.split()
                if len(parts) >= 2:
                    try: focals[parts[0]] = float(parts[1])
                    except ValueError: pass
    if focals: json.dump(focals, open(os.path.join(d,"focals.json"),"w"), indent=2)
    write_case(d, f"public-{name.lower()}", cfg["cam"], cfg["scen"], len(imgs),
               "rotational", cfg["proj"], "Public academic benchmark set (SSARCandy/panoramas-image-stitching).", focals)
    print(f"  {name}: {len(imgs)} images, {len(focals)} focals")

for cid, cfg in cvsets.items():
    d = os.path.join(ROOT, "public", cid); os.makedirs(d, exist_ok=True)
    for f in cfg["files"]:
        p = os.path.join(d, f)
        if not os.path.exists(p):
            b = get(f"{CV}/{f}"); open(p,"wb").write(b); total += len(b)
    if cid in extra:
        rp = os.path.join(d, extra[cid])
        if not os.path.exists(rp): open(rp,"wb").write(get(f"{CV}/{extra[cid]}"))
    write_case(d, f"public-{cid}", cfg["cam"], cfg["scen"], len(cfg["files"]),
               cfg["geom"], cfg["proj"], cfg["note"])
    print(f"  {cid}: {len(cfg['files'])} images")
print(f"TOTAL downloaded ~{total/1e6:.1f} MB into {ROOT}/public")
