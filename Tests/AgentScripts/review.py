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


def report(folder, output, compare=None):
    folders = [folder] if compare is None else [folder, compare]

    def link(path):
        return escape(quote(path.name) if path.parent == output.parent else path.as_uri())

    def picture(root, file, label):
        image = root / file
        if not image.is_file():
            return f"<figure>{label}: {escape(file)} fehlt</figure>"
        url = link(image)
        return (f'<figure><figcaption>{label}</figcaption><a href="{url}">'
                f'<img alt="{label}" loading="lazy" src="{url}"></a></figure>')

    sections = []
    summaries = []
    scripts = []
    for script in sorted(Path(__file__).parent.glob("*.gsc")):
        group = script.stem.removeprefix("visible-human-")
        if any((root / (group + suffix)).is_file() for root in folders
               for suffix in (".csv", "-start.png", ".zip")):
            scripts.append((script, group))
    if not scripts:
        raise SystemExit("Keine passenden GSC-Ergebnisse gefunden.")

    totals = [dict(completed=0, passed=0, calls=0, seconds=0.0, modes=set()) for _ in folders]
    total = 0
    for script, group in scripts:
        tables = []
        sections.append(f"<h2>{escape(group)}</h2>")
        for root in folders:
            table = root / f"{group}.csv"
            rows = []
            if table.is_file():
                with table.open(encoding="utf-8-sig", newline="") as stream:
                    rows = list(csv.DictReader(stream))
            tables.append(rows)
        if compare:
            starts = [root / f"{group}-start.png" for root in folders]
            if not all(p.is_file() for p in starts):
                sections.append('<p class="warn">Startbild fehlt.</p>')
            elif starts[0].read_bytes() != starts[1].read_bytes():
                sections.append('<p class="warn">Start-PNGs nicht bytegleich. Vergleichbarkeit prüfen.</p>')
        for name, prompt, before, after in cases(script):
            total += 1
            sections.append(f"<article><h3>{total}. {escape(prompt)}</h3><div>")
            for root, rows, stats in zip(folders, tables, totals):
                checks = [row for row in rows if row["test"] == name]
                row = checks[0] if checks else {}
                # Each expectation repeats the same turn metrics. Count them only once.
                status = row.get("status") or "kein Ergebnis"
                duration = float(row.get("seconds") or 0)
                count = int(row.get("calls") or 0)
                mode = row.get("agent") or ("graph (Altformat)" if row else "unbekannt")
                if row:
                    stats["modes"].add(mode)
                stats["calls"] += count
                stats["seconds"] += duration
                stats["completed"] += status == "completed"
                ok = status == "completed" and all(c["result"] == "PASS" for c in checks)
                stats["passed"] += ok
                outcome = "bestanden" if ok else "nicht bestanden" if checks else "nicht geprüft"
                details = "".join(f'<li>{escape(c["result"])}: {escape(c["condition"][:200])}</li>' for c in checks)
                sections.append(f"""
<section>
<p><strong>{escape(mode)}</strong> · {escape(row.get("model", ""))} · {escape(status)} · {duration:.1f} s · {count} Modellaufrufe</p>
<p><b class="{'ok' if ok else 'warn'}">Technik: {outcome}</b> · Bildqualität: manuell zu prüfen</p>
<div>{picture(root, before, "Vorher")}{picture(root, after, "Nachher")}</div>
<p>{escape(row.get("error") or row.get("answer") or "")}</p>
<details><summary>{escape(name)}: {len(checks)} Prüfungen</summary><ul>{details}</ul></details>
</section>""")
            sections.append("</div></article>")
    for root, stats in zip(folders, totals):
        mode = ", ".join(sorted(stats["modes"])) or "unbekannt"
        summaries.append(f"{escape(root.name)} ({escape(mode)}): {stats['completed']}/{total} abgeschlossen, "
                         f"{stats['passed']}/{total} technisch bestanden, {stats['calls']} Modellaufrufe, "
                         f"{stats['seconds'] / 60:.1f} Minuten")
    summary = "<br>".join(summaries)
    output.write_text(f"""<!doctype html><html lang="de"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>BorgVR | Agentenvergleich</title>
<style>
body{{font:16px/1.5 system-ui;max-width:1200px;margin:auto;padding:1rem;color:#212622}}
article{{border-top:1px solid #bbb;padding-bottom:2rem}}div{{display:flex;gap:1rem}}
section{{flex:1;min-width:0}}figure{{margin:0;flex:1;min-width:0}}img{{width:100%;background:#343738}}
.ok{{color:#086242}}.warn{{color:#a12716}}li,p{{overflow-wrap:anywhere}}
@media(max-width:650px){{div{{display:block}}}}
</style><h1>BorgVR | Agentenvergleich</h1><p>{summary}</p>
<p>Ist das angeforderte Ziel erkennbar? Stimmen Blickrichtung, Bildausschnitt und Kontrast?
Die technischen Prüfungen stammen aus der jeweiligen CSV. Sie bewerten nicht,
ob die richtige Struktur sichtbar ist.</p>
{''.join(sections)}</html>""", encoding="utf-8")
    print("\n".join(summaries))
    print(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--compare", type=Path, help="Second run directory")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    root = args.folder.resolve()
    if not root.is_dir():
        parser.error("Expected an AgentTests results directory")
    other = args.compare.resolve() if args.compare else None
    if other and (not other.is_dir() or other == root):
        parser.error("Expected a different results directory")
    target = (args.output or root / ("comparison.html" if other else "review.html")).resolve()
    if target.suffix.lower() != ".html":
        parser.error("Expected an HTML output path")
    report(root, target, other)
