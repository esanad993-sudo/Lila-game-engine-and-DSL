#!/usr/bin/env python3
"""mk_shader_probe.py — the editor shader-pair LINK prober (recreated v41;
the original was lost in the post-v39 salvage hygiene sweep).

The v39 lesson in tool form: a shader that only COMPILES is not a shader
that runs — same-name uniforms must share a type across stages, and only
the LINK proves it (the v39 gate died on u_dither float-in-VS vs int-in-FS
while the compile-only probe passed). This tool extracts EVERY shader
pair the editor links, builds a probe page, and runs it under headless
chromium with SwiftShader's WebGL2 — compile AND link, info logs on
failure.

Method: the shader sources are JS template literals (with ${2 / GL_W}
interpolations), so they are evaluated by node exactly as the browser
would evaluate them, then embedded into the probe page as JSON.

Usage:  scripts/mk_shader_probe.py [--keep]      (from the repo root or lila/)
        --keep: leave the scratch probe HTML in /tmp for excavation
Exit 0 = every pair compiles + links; nonzero otherwise.
"""
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# every (vs, fs) pair glInit links — keep in sync with web/editor.html
PAIRS = [
    ("GL_VS_QUAD", "GL_FS_SKY"),
    ("GL_VS_QUAD", "GL_FS_POST"),
    ("GL_VS_TRI", "GL_FS_TRI_L"),
    ("GL_VS_TRI_G", "GL_FS_TRI_G"),
    ("GL_VS_TEX", "GL_FS_TEX"),
    ("GL_VS_TEX", "GL_FS_TEX_G"),      # v41: the gamma textured arm
]


def extract_shaders():
    """Evaluate the editor's shader template literals with node (the
    ${...} interpolations resolve exactly as the browser sees them)."""
    html = open(os.path.join(ROOT, "web", "editor.html")).read()
    names = sorted({n for p in PAIRS for n in p})
    # pull each `const NAME = \`...\`;` block verbatim (dot-all, non-greedy
    # to the closing backtick-semicolon) plus the GL_W/GL_H line
    consts = []
    consts.append(re.search(r"const GL_W = \d+, GL_H = \d+;", html).group(0))
    for n in names:
        m = re.search(r"const " + n + r" = `(?s:(.*?))`;", html)
        if not m:
            print(f"PROBE FAIL: shader {n} not found in editor.html")
            sys.exit(1)
        consts.append(f"const {n} = `{m.group(1)}`;")
    js = "\n".join(consts) + "\nconsole.log(JSON.stringify({" + \
        ", ".join(f'{n}: {n}' for n in names) + "}));\n"
    out = subprocess.run(["node", "-e", js], capture_output=True, text=True)
    if out.returncode != 0:
        print("PROBE FAIL: node could not evaluate the shader literals")
        print(out.stderr[:2000])
        sys.exit(1)
    return json.loads(out.stdout)


PROBE_PAGE = """<!doctype html><html><body><script>
const SHADERS = __SHADERS__;
const PAIRS = __PAIRS__;
function main() {
  const cv = document.createElement("canvas");
  const gl = cv.getContext("webgl2", { antialias: false });
  const out = [];
  if (!gl) { document.title = "NOPROBE webgl2 unavailable"; return; }
  for (const [vsN, fsN] of PAIRS) {
    const rec = { vs: vsN, fs: fsN, ok: false, log: "" };
    try {
      const mk = (ty, src) => {
        const s = gl.createShader(ty);
        gl.shaderSource(s, src); gl.compileShader(s);
        if (!gl.getShaderParameter(s, gl.COMPILE_STATUS))
          throw new Error(ty === gl.VERTEX_SHADER ? "VS: " : "FS: " + gl.getShaderInfoLog(s));
        return s;
      };
      const vs = mk(gl.VERTEX_SHADER, SHADERS[vsN]);
      const fs = mk(gl.FRAGMENT_SHADER, SHADERS[fsN]);
      const p = gl.createProgram();
      gl.attachShader(p, vs); gl.attachShader(p, fs); gl.linkProgram(p);
      if (!gl.getProgramParameter(p, gl.LINK_STATUS))
        throw new Error("LINK: " + gl.getProgramInfoLog(p));
      rec.ok = true;
    } catch (e) { rec.log = String(e).slice(0, 500); }
    out.push(rec);
  }
  document.title = "PROBE " + JSON.stringify(out);
}
main();
</script></body></html>
"""


def find_chrome():
    import glob
    for pat in ("~/.cache/ms-playwright/chromium-*/chrome-linux64/chrome",
                "~/.cache/ms-playwright/chromium-*/chrome-linux/chrome"):
        for c in sorted(glob.glob(os.path.expanduser(pat))):
            if os.access(c, os.X_OK):
                return c
    for c in ("/usr/bin/chromium", "/usr/bin/chromium-browser", "/usr/bin/google-chrome"):
        if os.access(c, os.X_OK):
            return c
    return None


def main():
    keep = "--keep" in sys.argv
    shaders = extract_shaders()
    page = PROBE_PAGE.replace("__SHADERS__", json.dumps(shaders)) \
                     .replace("__PAIRS__", json.dumps(PAIRS))
    chrome = find_chrome()
    if not chrome:
        print("shader probe: SKIP — no chromium found")
        return 3   # the loud-SKIP convention
    with tempfile.NamedTemporaryFile("w", suffix=".html", delete=False,
                                     dir="/tmp", prefix="probe_shader_v41_") as f:
        f.write(page)
        path = f.name
    try:
        r = subprocess.run(
            [chrome, "--headless=new", "--no-sandbox", "--disable-gpu",
             "--no-proxy-server", "--enable-unsafe-swiftshader",
             "--use-angle=swiftshader", "--virtual-time-budget=8000",
             "--dump-dom", "file://" + path],
            capture_output=True, text=True, timeout=90)
        m = re.search(r'<title>(.*?)</title>', r.stdout, re.S)
        if not m or not m.group(1).startswith("PROBE "):
            print("shader probe: FAIL — no verdict (page error?)")
            print(r.stdout[:1500])
            return 1
        recs = json.loads(m.group(1)[len("PROBE "):])
        bad = 0
        for rec in recs:
            tag = f"{rec['vs']} + {rec['fs']}"
            if rec["ok"]:
                print(f"  {tag}: compile+LINK ok")
            else:
                bad += 1
                print(f"  {tag}: FAIL — {rec['log']}")
        if bad:
            print(f"SHADER PROBE: {bad} pair(s) FAILED")
            return 1
        print(f"SHADER PROBE: all {len(recs)} pairs compile+LINK under SwiftShader")
        return 0
    finally:
        if not keep:
            try:
                os.unlink(path)
            except OSError:
                pass


if __name__ == "__main__":
    sys.exit(main())
