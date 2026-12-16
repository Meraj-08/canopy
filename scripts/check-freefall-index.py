"""Exercise the offline source index using a temporary, isolated Chrome profile."""
from pathlib import Path
import subprocess
import tempfile

page = Path(__file__).resolve().parents[1] / "docs/freefall-index.html"
browser = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
check = """
<script>
const query = document.getElementById('query');
const group = document.getElementById('group');
const lang = document.getElementById('lang');
function test(condition) { if (!condition) throw Error("Unexpected result"); }
function change(input, value) {
  input.value = value;
  input.dispatchEvent(new Event('input'));
}
const rows = () => document.querySelectorAll('article').length;
test(rows() === 677);
change(group,'Implementation');
test(rows() === 259);
change(lang,'.swift');
test(rows() === 93);
change(group,'Tests');
test(rows() === 71);
change(lang,'.py');
test(rows() === 181);
change(group,'All');
change(query,'wait_change_after');
test(rows() > 0 && document.querySelector('nav a[href*="#L"]'));
change(query,'no-match-999999');
test(rows() === 0);
change(lang,'');
change(query,'');
test(rows() === 677);
document.body.replaceChildren('CANOPY_INDEX_PASSED');
</script>
"""
with tempfile.TemporaryDirectory() as directory:
    copy = Path(directory) / "test.html"
    copy.write_text(page.read_text().replace("</html>", check + "</html>"))
    result = subprocess.run([browser, "--headless", "--disable-background-networking",
                             "--disable-sync", "--no-first-run", "--user-data-dir=" + directory + "/profile",
                             "--dump-dom", copy.as_uri()], capture_output=True, timeout=40, check=True)
    if b"<body>CANOPY_INDEX_PASSED" not in result.stdout:
        print(result.stdout[-180:], result.stderr[-220:])
        raise SystemExit("Source map browser check failed")
    print("Chrome passed file counts, symbol lookup, source anchors, filtering and reset.")
