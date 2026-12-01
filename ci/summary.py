#!/usr/bin/env python3
"""Arma la tabla comparativa del run: tiempos de cada máquina + cuánto esperó cada job por su runner.

La espera sale de la API de GitHub (created_at -> started_at del job). En los runners propios incluye
encender el PC por Wake-on-LAN.
"""
import glob, json, os, subprocess
from datetime import datetime

def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")) if s else None

repo, run, attempt = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_RUN_ID"], os.environ.get("GITHUB_RUN_ATTEMPT", "1")
jobs = json.loads(subprocess.check_output(
    ["gh", "api", f"repos/{repo}/actions/runs/{run}/attempts/{attempt}/jobs", "--jq", ".jobs"]))
by_name = {j["name"]: j for j in jobs}

rows = []
for f in sorted(glob.glob("results/*.json")):
    r = json.load(open(f))
    j = by_name.get(r["name"], {})
    c, s, e = ts(j.get("created_at")), ts(j.get("started_at")), ts(j.get("completed_at"))
    r["wait"] = int((s - c).total_seconds()) if c and s else None
    r["job"] = int((e - c).total_seconds()) if c and e else None
    r["runner"] = j.get("runner_name") or "?"
    rows.append(r)

rows.sort(key=lambda r: r["total"])
fmt = lambda v: "—" if v is None else (f"{v // 60}m {v % 60:02d}s" if v >= 60 else f"{v}s")
out = ["## Mismo código, cuatro máquinas", "",
       "| Máquina | CPU | Hilos | Espera runner | Compilar | Tests | Encode 1080p | Trabajo total | Job completo |",
       "|---|---|---|---|---|---|---|---|---|"]
for r in rows:
    out.append(f"| **{r['name']}** | {r['cpu']} (`{r['arch']}`) | {r['threads']} | {fmt(r['wait'])} | "
               f"{fmt(r['configure'] + r['build'])} | {fmt(r['test'])} | {fmt(r['encode'])} | **{fmt(r['total'])}** | {fmt(r['job'])} |")
out += ["", "*Espera runner*: desde que GitHub crea el job hasta que un runner lo toma. "
        "En `burst-amd64` incluye encender un PC por Wake-on-LAN.",
        "*Job completo*: espera + checkout + dependencias + trabajo.", ""]
for r in rows:
    out.append(f"- {r['name']}: `{r['checkasm']}`, fate-acodec {r['fate_tests']} tests (runner `{r['runner']}`)")
text = "\n".join(out) + "\n"
print(text)
with open(os.environ.get("GITHUB_STEP_SUMMARY", "/dev/null"), "a") as fh:
    fh.write(text)
