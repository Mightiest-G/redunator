#!/usr/bin/env python3
"""On-device Whisper alternative eval for Freda hearing.

Question: would a small on-device Whisper (tiny/base) parse Freda's
fixed command vocabulary in car-like noise well enough to be worth
shipping next to / instead of Android's on-device SpeechRecognizer?

Method (same family as tools/voice_noise_fixtures.py, tightened):
  * Command phrases synthesized with espeak-ng, 3 pseudo-voices
    (voice variant / speed / pitch). NOT real speakers -- see REPORT.md.
  * Car-like noise: filtered brown noise + 80 Hz rumble, seeded RNG,
    a different noise draw per replicate.
  * SNR calibrated by RMS: noise RMS over the clip is scaled so
    20*log10(active-speech RMS / noise RMS) == target dB exactly
    (voice_noise_fixtures.py uses an approximate fixed gain; this
    script measures). Conditions: clean, +15, +10, +5, 0, -5 dB.
  * Transcribed with faster-whisper (int8, greedy, temp 0, en,
    no VAD -- VAD can clip a bare "yes"), tiny and base, each with
    no prompt and with a command-vocabulary initial_prompt.
  * Scored by COMMAND-PARSE accuracy: a Python mirror of the intent
    rules in app/lib/services/voice_command_parser.dart (wake
    variants, mishear folds, yes/no token sets, brain-request
    triggers for conditions/watch/report). Slot completeness
    (e.g. watch route needs the "7" and "weekdays") scored apart.
  * Also: near-miss phrases that must NOT wake Freda, and noise-only
    clips (hallucination / false-wake check), no-prompt configs only.

Outputs (this dir): fixtures/ (WAVs + manifest.json, gitignored),
results.json (every transcription), summary.md (tables).
REPORT.md is the hand-written interpretation; re-run and compare.

Run:
  ~/workspace/tools/whisper-env/bin/python tools/whisper_eval/run_eval.py
  ... --quick            # 1 pseudo-voice, smoke test
  ... --skip-generate    # reuse fixtures/
Models load local_files_only when cached; first run on a fresh
machine downloads Systran faster-whisper tiny/base (~75/145 MB).
"""
import argparse, json, math, re, subprocess, sys, time, wave
from collections import defaultdict
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
SR = 16000

# (phrase, expected intent, slots that must also survive)
PHRASES = [
    ("hey Freda nearest camera", "nearest_camera", []),
    ("hey Freda what are conditions", "conditions", []),
    ("hey Freda watch my route at 7 weekdays", "watch_route",
     ["seven", "weekdays"]),
    ("hey Freda report this camera flashing", "report_camera",
     ["flashing"]),
    ("hey Freda risk at State and 79th", "risk_at", ["state", "79th"]),
    ("hey Freda safest time to leave", "safest_leave", []),
    ("hey Freda is there a safer route", "safer_route", []),
    ("yes", "confirm_yes", []),
    ("no", "confirm_no", []),
    ("stop", "stop", []),
]
# Must not wake Freda (from VOICE_COMMANDS.md wake-word test).
NEAR_MISS = ["hey read that", "already", "red light camera",
             "hey fred", "alfreda"]
SNRS = [None, 15, 10, 5, 0, -5]          # None = clean
NEAR_SNRS = [None, 5, 0]
# (espeak voice, words/min, pitch) -- pseudo-speakers only.
VOICES = [("en-us", 150, 50), ("en-us+f3", 145, 62), ("en-us+m2", 165, 38)]
VOCAB_PROMPT = ("Freda, camera, conditions, route, weekdays, flashing, "
                "nearest, report, watch, risk, State, 79th, safest, "
                "leave, safer, yes, no, stop.")

# ---------- audio generation ----------

def espeak(phrase, voice, speed, pitch, out):
    subprocess.run(["espeak-ng", "-v", voice, "-s", str(speed),
                    "-p", str(pitch), "-w", str(out), phrase],
                   check=True, capture_output=True)
    with wave.open(str(out)) as w:
        assert w.getframerate() in (22050, 16000), w.getframerate()
        x = np.frombuffer(w.readframes(w.getnframes()),
                          dtype=np.int16).astype(np.float64) / 32768
        rate = w.getframerate()
    if rate != SR:  # linear resample; espeak is 22050 Hz
        n = int(len(x) * SR / rate)
        x = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x)
    # Trim silence, pad 0.25 s each side (recognizer onset room).
    idx = np.where(np.abs(x) > 0.02 * np.abs(x).max())[0]
    x = x[idx[0]:idx[-1] + 1]
    pad = np.zeros(SR // 4)
    return np.concatenate([pad, x, pad]), float(np.sqrt((x ** 2).mean()))

def car_noise(n, rng):
    """Filtered brown noise + 80 Hz rumble (fixture-script recipe)."""
    white = rng.standard_normal(n)
    brown = np.cumsum(white)
    brown -= np.linspace(brown[0], brown[-1], n)      # detrend
    # One-pole lowpass ~900 Hz at 16 kHz.
    a = 1 - math.exp(-2 * math.pi * 900 / SR)
    y = np.empty(n); acc = 0.0
    for i, v in enumerate(brown):
        acc += a * (v - acc); y[i] = acc
    t = np.arange(n) / SR
    y = y / (np.abs(y).max() + 1e-9) + 0.25 * np.sin(2 * math.pi * 80 * t)
    return y

def write_wav(path, x):
    peak = np.abs(x).max()
    if peak > 0.98:
        x = x * (0.98 / peak)          # scales speech+noise: SNR kept
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR)
        w.writeframes((x * 32767).astype(np.int16).tobytes())

def generate(fixtures, voices):
    fixtures.mkdir(parents=True, exist_ok=True)
    manifest = []
    jobs = [(p, intent, slots, snr, "command")
            for p, intent, slots in PHRASES for snr in SNRS]
    jobs += [(p, "near_miss", [], snr, "near_miss")
             for p in NEAR_MISS for snr in NEAR_SNRS]
    for vi, (voice, speed, pitch) in enumerate(voices):
        cache = {}
        for phrase, intent, slots, snr, kind in jobs:
            if phrase not in cache:
                cache[phrase] = espeak(phrase, voice, speed, pitch,
                                       fixtures / "_tmp.wav")
            speech, speech_rms = cache[phrase]
            slug = re.sub(r"[^a-z0-9]+", "-", phrase.lower()).strip("-")
            tag = "clean" if snr is None else f"snr{snr:+d}"
            name = f"{kind}_{slug}_v{vi}_{tag}.wav"
            if snr is None:
                mix = speech
            else:
                seed = hash((phrase, vi, snr)) & 0xFFFFFFFF
                noise = car_noise(len(speech), np.random.default_rng(seed))
                noise *= speech_rms / (10 ** (snr / 20)) / \
                    np.sqrt((noise ** 2).mean())
                mix = speech + noise
            write_wav(fixtures / name, mix)
            manifest.append(dict(file=name, phrase=phrase, intent=intent,
                                 slots=slots, snr_db=snr, voice=vi,
                                 kind=kind, seconds=round(len(speech) / SR, 2)))
    # Noise-only: levels matched to SNR 0 / -5 / -10 vs a typical
    # speech RMS of 0.15. Any words out = hallucination.
    for vi in range(len(voices)):
        for snr in (0, -5, -10):
            noise = car_noise(SR * 3, np.random.default_rng(1000 + vi * 7 - snr))
            noise *= 0.15 / (10 ** (snr / 20)) / np.sqrt((noise ** 2).mean())
            name = f"noise_only_v{vi}_snr{snr:+d}.wav"
            write_wav(fixtures / name, noise)
            manifest.append(dict(file=name, phrase="", intent="noise_only",
                                 slots=[], snr_db=snr, voice=vi,
                                 kind="noise_only", seconds=3.0))
    (fixtures / "_tmp.wav").unlink(missing_ok=True)
    (fixtures / "manifest.json").write_text(json.dumps(manifest, indent=1))
    return manifest

# ---------- command-parse mirror (voice_command_parser.dart) ----------

FOLDS = {"camra": "camera", "camerah": "camera", "nearist": "nearest",
         "closist": "closest", "safeist": "safest", "condishuns": "conditions",
         "conditons": "conditions", "flashin": "flashing", "wotch": "watch",
         "wach": "watch", "rout": "route", "roote": "route", "roots": "routes",
         "root": "route", "weekdaze": "weekdays", "weekdais": "weekdays",
         "repport": "report", "traffick": "traffic", "trafic": "traffic",
         "seven": "seven", "7": "seven", "79": "79th",
         "seventy": "seventy"}
WAKE = {("hey", w) for w in
        ("freda", "frida", "freida", "fredda", "freeda", "frieda")} | \
       {("okay", w) for w in ("freda", "frida")} | \
       {("ok", w) for w in ("freda", "frida")} | \
       {("hey", "free", "da"), ("hey", "fred", "ah"), ("hey", "free", "dah")}
YES = {"yes", "yeah", "yea", "yep", "yup", "yas", "yess", "sure", "ok",
       "okay", "correct", "right", "affirmative"}
NO = {"no", "nope", "nah", "wrong", "cancel", "negative", "never"}

def tokens(text):
    t = re.sub(r"[^a-z0-9 ]", " ", text.lower().replace("&", " and "))
    toks = [FOLDS.get(w, w) for w in t.split()]
    # sequence folds from the Dart parser
    out, i = [], 0
    seq = {("cam", "era"): "camera", ("week", "days"): "weekdays",
           ("re", "port"): "report", ("flash", "in"): "flashing",
           ("near", "ist"): "nearest", ("near", "east"): "nearest",
           ("safe", "er"): "safer", ("seventy", "ninth"): "79th"}
    while i < len(toks):
        if tuple(toks[i:i + 2]) in seq:
            out.append(seq[tuple(toks[i:i + 2])]); i += 2
        else:
            out.append(toks[i]); i += 1
    return out

def has_wake(toks):
    return any(tuple(toks[i:i + len(w)]) == w
               for w in WAKE for i in range(len(toks) - len(w) + 1))

def parse(text):
    """Intent label, mirroring parser precedence for our phrase set."""
    toks = tokens(text)
    if not toks:
        return "unknown", toks
    body = toks
    for w in sorted(WAKE, key=len, reverse=True):
        if tuple(toks[:len(w)]) == w:
            body = toks[len(w):]; break
    has = lambda w: w in body
    if len(body) <= 4 and any(t in NO for t in body) and \
            not any(t in YES for t in body):
        return "confirm_no", toks
    if len(body) <= 4 and any(t in YES for t in body) and \
            not any(t in NO for t in body):
        return "confirm_yes", toks
    if has("stop") or has("quiet") or body == ["top"]:
        # "stop watching" is a brain form in the real parser.
        if not (has("watching") or has("watch")):
            return "stop", toks
    if has("watch") and (has("route") or has("routes")):
        return "watch_route", toks
    if has("report") and has("camera"):
        return "report_camera", toks
    if has("conditions") or has("traffic") or has("weather"):
        return "conditions", toks
    if (has("safer") or has("safest")) and (has("route") or has("routes")):
        return "safer_route", toks
    if has("safest") and has("leave"):
        return "safest_leave", toks
    if has("nearest") or (has("closest") and has("camera")):
        return "nearest_camera", toks
    if has("risk"):
        return "risk_at", toks
    return "unknown", toks

def word_errors(ref, hyp):
    r, h = tokens(ref), tokens(hyp)
    d = list(range(len(h) + 1))
    for i, rw in enumerate(r, 1):
        prev, d[0] = d[0], i
        for j, hw in enumerate(h, 1):
            cur = d[j]
            d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (rw != hw))
            prev = cur
    return d[-1], len(r)

# ---------- transcription ----------

def transcribe(manifest, fixtures, models, prompts):
    from faster_whisper import WhisperModel
    rows = []
    for model_name in models:
        t0 = time.time()
        try:
            model = WhisperModel(model_name, device="cpu",
                                 compute_type="int8", cpu_threads=4,
                                 local_files_only=True)
        except Exception:
            model = WhisperModel(model_name, device="cpu",
                                 compute_type="int8", cpu_threads=4)
        load_s = time.time() - t0
        print(f"[{model_name}] loaded in {load_s:.1f}s", flush=True)
        for prompt_name, prompt in prompts:
            for m in manifest:
                if m["kind"] != "command" and prompt_name != "none":
                    continue
                t0 = time.time()
                segs, _ = model.transcribe(
                    str(fixtures / m["file"]), language="en",
                    beam_size=1, temperature=0.0, vad_filter=False,
                    condition_on_previous_text=False,
                    initial_prompt=prompt, without_timestamps=True)
                text = " ".join(s.text.strip() for s in segs).strip()
                dt = time.time() - t0
                intent, toks = parse(text)
                slots_ok = all(s in toks or
                               (s == "weekdays" and "weekday" in toks)
                               for s in m["slots"])
                errs, ref_words = word_errors(m["phrase"], text) \
                    if m["phrase"] else (len(toks), 0)
                rows.append(dict(
                    model=model_name, prompt=prompt_name, load_s=round(load_s, 2),
                    **m, transcript=text, parsed=intent,
                    intent_ok=intent == m["intent"], slots_ok=slots_ok,
                    wake=has_wake(toks), latency_s=round(dt, 3),
                    word_errors=errs, ref_words=ref_words))
            done = [r for r in rows if r["model"] == model_name
                    and r["prompt"] == prompt_name and r["kind"] == "command"]
            acc = np.mean([r["intent_ok"] for r in done]) if done else 0
            print(f"[{model_name}/{prompt_name}] command intent "
                  f"{acc:.1%} over {len(done)}", flush=True)
            # Checkpoint per config: a killed run keeps finished configs.
            (HERE / "results.json").write_text(json.dumps(rows, indent=1))
            (HERE / "summary.md").write_text(summarize(rows))
        del model
    return rows

# ---------- summary ----------

def pct(rows, key="intent_ok"):
    return f"{np.mean([r[key] for r in rows]):.0%} ({sum(r[key] for r in rows)}/{len(rows)})" \
        if rows else "-"

def summarize(rows):
    L = ["# Whisper eval — generated tables (see REPORT.md)", ""]
    configs = sorted({(r["model"], r["prompt"]) for r in rows})
    snr_label = lambda s: "clean" if s is None else f"{s:+d} dB"
    L += ["## Command intent accuracy by SNR", "",
          "| config | " + " | ".join(snr_label(s) for s in SNRS) + " | all |",
          "|---|" + "---|" * (len(SNRS) + 1)]
    for model, prompt in configs:
        cells = []
        for snr in SNRS:
            sel = [r for r in rows if r["model"] == model
                   and r["prompt"] == prompt and r["kind"] == "command"
                   and r["snr_db"] == snr]
            cells.append(pct(sel))
        sel = [r for r in rows if r["model"] == model
               and r["prompt"] == prompt and r["kind"] == "command"]
        L.append(f"| {model} / {prompt} | " + " | ".join(cells) +
                 f" | **{pct(sel)}** |")
    L += ["", "## Per-intent accuracy (all SNRs incl. clean)", "",
          "| intent | " + " | ".join(f"{m}/{p}" for m, p in configs) + " |",
          "|---|" + "---|" * len(configs)]
    for _, intent, _ in PHRASES:
        cells = [pct([r for r in rows if r["model"] == m and r["prompt"] == p
                      and r["intent"] == intent]) for m, p in configs]
        L.append(f"| {intent} | " + " | ".join(cells) + " |")
    L += ["", "## Slots, wake, WER, latency (command clips)", "",
          "| config | slots ok (watch/report/risk) | wake recall "
          "(hey-Freda phrases) | WER | latency med / p90 (VM CPU) |",
          "|---|---|---|---|---|"]
    for model, prompt in configs:
        sel = [r for r in rows if r["model"] == model
               and r["prompt"] == prompt and r["kind"] == "command"]
        slot_sel = [r for r in sel if r["slots"]]
        wake_sel = [r for r in sel if r["phrase"].startswith("hey")]
        wer = sum(r["word_errors"] for r in sel) / \
            max(1, sum(r["ref_words"] for r in sel))
        lat = sorted(r["latency_s"] for r in sel)
        L.append(f"| {model} / {prompt} | {pct(slot_sel, 'slots_ok')} | "
                 f"{pct(wake_sel, 'wake')} | {wer:.1%} | "
                 f"{lat[len(lat)//2]:.2f}s / {lat[int(len(lat)*0.9)]:.2f}s |")
    L += ["", "## False wake: near-miss + noise-only (no prompt)", "",
          "| model | near-miss false wake | noise-only false wake | "
          "noise-only any words |", "|---|---|---|---|"]
    for model, prompt in configs:
        if prompt != "none":
            continue
        nm = [r for r in rows if r["model"] == model and r["kind"] == "near_miss"]
        no = [r for r in rows if r["model"] == model and r["kind"] == "noise_only"]
        L.append(f"| {model} | {pct(nm, 'wake')} | {pct(no, 'wake')} | "
                 f"{sum(bool(r['transcript']) for r in no)}/{len(no)} |")
    L += ["", "## Example transcripts at 0 dB and -5 dB (base, no prompt)", ""]
    for r in rows:
        if r["model"] == "base" and r["prompt"] == "none" \
                and r["kind"] == "command" and r["voice"] == 0 \
                and r["snr_db"] in (0, -5):
            mark = "OK " if r["intent_ok"] else "MISS"
            L.append(f"- [{mark}] {r['snr_db']:+d} dB \"{r['phrase']}\" "
                     f"-> \"{r['transcript']}\" ({r['parsed']})")
    return "\n".join(L) + "\n"

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--quick", action="store_true", help="1 pseudo-voice")
    ap.add_argument("--skip-generate", action="store_true")
    ap.add_argument("--models", default="tiny,base")
    ap.add_argument("--prompts", default="none,vocab")
    args = ap.parse_args()
    fixtures = HERE / "fixtures"
    voices = VOICES[:1] if args.quick else VOICES
    if args.skip_generate and (fixtures / "manifest.json").exists():
        manifest = json.loads((fixtures / "manifest.json").read_text())
    else:
        manifest = generate(fixtures, voices)
    print(f"{len(manifest)} fixtures", flush=True)
    prompts = [("none", None), ("vocab", VOCAB_PROMPT)]
    prompts = [p for p in prompts if p[0] in args.prompts.split(",")]
    rows = transcribe(manifest, fixtures, args.models.split(","), prompts)
    (HERE / "results.json").write_text(json.dumps(rows, indent=1))
    (HERE / "summary.md").write_text(summarize(rows))
    print(f"{len(rows)} transcriptions -> results.json, summary.md")

if __name__ == "__main__":
    main()
