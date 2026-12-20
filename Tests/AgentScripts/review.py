"""Build an offline visual review from one directory of AgentTests results."""
import argparse
import csv
from html import escape
from pathlib import Path
import shlex
from urllib.parse import quote


def cases(script):
    # Read the literal test, prompt and screenshot commands in these fixtures.
    before = name = prompt = None
    for line in script.read_text(encoding="utf-8").splitlines():
        parts = shlex.split(line, comments=True)
        if not parts:
            continue
        if parts[0] == "test":
            name = parts[1]
        elif parts[0] in ("prompt", "aprompt") or parts[:3] == ["set", "answer", "prompt"]:
            prompt = parts[-1]
        elif parts[0] == "screenshot":
            if name:
                yield name, prompt, before, parts[1]
                name = prompt = None
            before = parts[1]


def report(folder, output):
    def link(path):
        return escape(quote(path.name) if path.parent == output.parent else path.as_uri())

    def picture(file, label):
        image = folder / file
        if not image.is_file():
            return f"<figure>{label}: {escape(file)} fehlt</figure>"
        url = link(image)
        return (f'<figure><figcaption>{label}</figcaption><a href="{url}">'
                f'<img alt="{label}" loading="lazy" src="{url}"></a></figure>')

    sections = []
    total = completed = passed = calls = 0
    seconds = 0.0
    for script in sorted(Path(__file__).parent.glob("visible-human-*.gsc")):
        group = script.stem.removeprefix("visible-human-")
        table = folder / f"{group}.csv"
        rows = []
        if table.is_file():
            with table.open(encoding="utf-8-sig", newline="") as stream:
                rows = list(csv.DictReader(stream))
        sections.append(f"<h2>{escape(group)}</h2>")
        for name, prompt, before, after in cases(script):
            total += 1
            checks = [row for row in rows if row["test"] == name]
            row = checks[0] if checks else {}
            # Each expectation repeats the same turn metrics. Count them only once.
            status = row.get("status") or "kein Ergebnis"
            duration = float(row.get("seconds") or 0)
            count = int(row.get("calls") or 0)
            calls += count
            seconds += duration
            completed += status == "completed"
            ok = status == "completed" and all(c["result"] == "PASS" for c in checks)
            passed += ok
            outcome = "bestanden" if ok else "nicht bestanden" if checks else "nicht geprüft"
            details = "".join(f'<li>{escape(c["result"])}: {escape(c["condition"][:200])}</li>' for c in checks)
            sections.append(f"""
<article>
<h3>{total}. {escape(prompt)}</h3>
<p>{escape(row.get("model", ""))} · {escape(status)} · {duration:.1f} s · {count} Modellaufrufe</p>
<p><b class="{'ok' if ok else 'warn'}">Technik: {outcome}</b> · Bildqualität: manuell zu prüfen</p>
<div>{picture(before, "Vorher")}{picture(after, "Nachher")}</div>
<p>{escape(row.get("error") or row.get("answer") or "")}</p>
<details><summary>{escape(name)}: {len(checks)} Prüfungen</summary><ul>{details}</ul></details>
</article>""")
    summary = (f"{completed}/{total} abgeschlossen, {passed}/{total} technisch bestanden, "
               f"{calls} Modellaufrufe, {seconds / 60:.1f} Minuten")
    output.write_text(f"""<!doctype html><html lang="de"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>BorgVR | Visible Human</title>
<style>
body{{font:16px/1.5 system-ui;max-width:1200px;margin:auto;padding:1rem;color:#212622}}
article{{border-top:1px solid #bbb;padding-bottom:2rem}}div{{display:flex;gap:1rem}}
figure{{margin:0;flex:1;min-width:0}}img{{width:100%;background:#343738}}
.ok{{color:#086242}}.warn{{color:#a12716}}li,p{{overflow-wrap:anywhere}}
@media(max-width:650px){{div{{display:block}}}}
</style><h1>BorgVR | Visible Human</h1><p>{summary}</p>
<p>Ist das angeforderte Ziel erkennbar? Stimmen Blickrichtung, Bildausschnitt und Kontrast?
Die technischen Prüfungen stammen aus der jeweiligen CSV. Sie bewerten nicht,
ob die richtige Struktur sichtbar ist.</p>
{''.join(sections)}</html>""", encoding="utf-8")
    print(summary)
    print(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    root = args.folder.resolve()
    if not root.is_dir():
        parser.error("Expected an AgentTests results directory")
    target = (args.output or root / "review.html").resolve()
    if target.suffix.lower() != ".html":
        parser.error("Expected an HTML output path")
    report(root, target)
