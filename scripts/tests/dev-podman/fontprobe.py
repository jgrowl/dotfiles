"""Browser font probe shared by image-e2e.py and project-switch.py.

PAGE_SCRIPT goes into a test page. It measures a string on a canvas with
several font stacks ending in `monospace`; a family the browser cannot find
falls through to monospace and measures the same. NODE_REPORT is a
Playwright snippet (page `p`, engine name `n`) that prints one line:

  FONT <engine> ok noto=... mono=... dejavu=... missing=... w600=... w700=...
  FONT <engine> FAIL <reason> ...

"ok" means: a made-up family measures as monospace (the probe can see a
missing font), "Noto Sans" measures differently from both monospace and
DejaVu Sans (the fallback fontconfig uses when Noto is absent), and weight
600 differs from 700 (Noto Sans SemiBold, fonts-noto-extra, is present; with
only Regular and Bold a browser draws 600 as Bold).
"""

PAGE_SCRIPT = r"""<script>
(() => {
  const s = 'Hamburgefonstiv 0123456789 WMWM iiii';
  const c = document.createElement('canvas').getContext('2d');
  const w = f => { c.font = /^[0-9]{3} /.test(f) ? f : '40px ' + f; return Math.round(c.measureText(s).width * 100) / 100; };
  window.fontProbe = { noto: w('"Noto Sans", monospace'), mono: w('monospace'),
                       semibold: w('600 40px "Noto Sans", monospace'), bold: w('700 40px "Noto Sans", monospace'),
                       dejavu: w('"DejaVu Sans", monospace'), missing: w('"Devpod Missing Font", monospace') };
})();
</script>"""

NODE_REPORT = r"""{
  const f = await p.evaluate(() => window.fontProbe);
  const d = `noto=${f.noto} mono=${f.mono} dejavu=${f.dejavu} missing=${f.missing} w600=${f.semibold} w700=${f.bold}`;
  const why = f.missing !== f.mono ? 'probe-cannot-detect-missing-fonts'
            : f.noto === f.mono ? 'noto-sans-not-found'
            : f.noto === f.dejavu ? 'noto-sans-resolved-to-dejavu'
            : f.semibold === f.bold ? 'noto-sans-weight-600-renders-as-bold' : '';
  console.log(`FONT ${n} ${why ? 'FAIL ' + why : 'ok'} ${d}`);
}"""
