#!/usr/bin/env python3
"""Recorded-noise voice fixtures for Gabriel's phone A/B.

Synthesizes Freda command phrases (espeak-ng), mixes each
with generated car-like noise (filtered pink/brown noise +
low rumble) at set SNRs, writes WAVs + manifest.json.
Play a WAV near the phone (or in the car) and note whether
Freda wakes / parses / repeat-backs. Output dir is
gitignored; regenerate any time. Requires espeak-ng+ffmpeg.
"""
import json, subprocess, sys
from pathlib import Path

PHRASES = [
    "hey Freda nearest camera",
    "hey Freda watch my route at 7 weekdays",
    "hey Freda report this camera flashing",
    "hey Freda is there a safer route",
    "hey Freda what are conditions",
    "hey Freda risk at State and 79th",
    "yes", "no", "stop",
]
SNRS_DB = [15, 10, 5, 0, -5]

def run(*args):
    subprocess.run(args, check=True, capture_output=True)

def main(out=Path("tools/voice-noise-fixtures")):
    out.mkdir(parents=True, exist_ok=True)
    noise = out / "_car-noise.wav"
    # Brown noise + 80Hz rumble ~ road/engine bed.
    run("ffmpeg", "-y", "-f", "lavfi",
        "-i", "anoisesrc=color=brown:duration=6:amplitude=0.7",
        "-f", "lavfi", "-i", "sine=frequency=80:duration=6",
        "-filter_complex", "[0]lowpass=f=900[a];[1]volume=0.25[b];[a][b]amix=inputs=2",
        "-ar", "16000", "-ac", "1", str(noise))
    manifest = []
    for phrase in PHRASES:
        slug = phrase.replace(" ", "-")
        speech = out / f"_{slug}.wav"
        run("espeak-ng", "-v", "en-us", "-s", "150", "-w", str(speech), phrase)
        for snr in SNRS_DB:
            name = f"{slug}_snr{snr:+d}.wav"
            # Scale noise so speech/noise ratio ~= snr dB
            # (approx via fixed gains; manifest records target).
            gain = 10 ** (-snr / 20) * 0.35
            run("ffmpeg", "-y", "-i", str(speech), "-i", str(noise),
                "-filter_complex",
                f"[1]volume={gain:.4f}[n];[0][n]amix=inputs=2:duration=first:dropout_transition=0",
                "-ar", "16000", "-ac", "1", str(out / name))
            manifest.append({"file": name, "phrase": phrase, "snr_db": snr})
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1))
    print(f"{len(manifest)} fixtures in {out}")

if __name__ == "__main__":
    main(Path(sys.argv[1]) if len(sys.argv) > 1 else Path("tools/voice-noise-fixtures"))
