# On-device Whisper for Freda hearing — evaluation

Date: 2027-01-01. Scope: `tools/whisper_eval/` + this report only.
No app code changed. Gabriel has allowed train/eval on online
audio; this first pass is synthetic (espeak-ng), no online audio
used yet — see "Next data step".

## Verdict up front

**Promising as a command-stage transcriber, not proven, do not
ship on this evidence.** With a command-vocabulary prompt, Whisper
**base** parsed **88% (158/180)** of synthetic commands across
clean to −5 dB car-like noise, **tiny 86% (155/180)**; without the
prompt they fall to 73% / 59%. Yes/no were perfect for base and
tiny-with-prompt (36/36 each), false wake was 0/45 near-misses and
0/9 noise-only for both models. But the speech is espeak TTS, not
Gabriel, and there is **no Android-recognizer baseline in this
eval** — the ship decision is the phone A/B gate at the end:
ship only if Whisper beats Android's recognizer on Gabriel's
phone, in his car, by a pre-set margin. A tie means don't ship:
the size, latency, and integration cost buy nothing.

Recommended shape if the A/B passes: keep Android wake-word /
tap-to-talk for *when* to listen, use Whisper base + vocabulary
prompt to transcribe the *command*, feed the existing
`voice_command_parser.dart` unchanged. Never run Whisper
continuously as the wake listener (battery, §Android options).

## Method

- Phrases (10 intents): nearest camera, what are conditions,
  watch my route at 7 weekdays, report this camera flashing,
  risk at State and 79th, safest time to leave, is there a safer
  route, yes, no, stop — all "hey Freda …" except yes/no/stop.
- Speech: espeak-ng, 3 pseudo-voices (variant/speed/pitch).
  These are **not speakers**; they only perturb the TTS.
- Noise: filtered brown noise + 80 Hz rumble, the
  `tools/voice_noise_fixtures.py` recipe, different seeded draw
  per replicate. SNR **calibrated by RMS** (noise scaled so
  20·log₁₀(active-speech RMS / noise RMS) = target exactly; the
  fixture script's gain is approximate). Conditions: clean,
  +15, +10, +5, 0, −5 dB. 180 command clips.
- Plus 45 near-miss clips ("hey read that", "already", "red light
  camera", "hey fred", "alfreda" × clean/+5/0 dB) and 9
  noise-only clips — false-wake / hallucination checks.
- Transcription: faster-whisper 1.2.1, int8, greedy (beam 1),
  temperature 0, English, no VAD (VAD can clip a bare "yes"),
  models tiny + base, each with **no prompt** and with a
  **vocabulary prompt** (`initial_prompt` = command word list:
  "Freda, camera, conditions, route, weekdays, flashing, …").
  The prompt lists vocabulary, not the test sentences, but it is
  still advance knowledge of the fixed command set — that is the
  point of the design, and the A/B must use the same prompt.
- Scoring: **command-parse accuracy**, not WER. A Python mirror
  of `voice_command_parser.dart` intent rules (wake variants,
  mishear folds, yes/no token sets, conditions/watch/report
  triggers). Slot completeness (watch needs "7"+"weekdays",
  report needs "flashing", risk needs "State"+"79th") scored
  separately. 828 transcriptions total; every transcript in
  `results.json`, tables in `summary.md`.
- Reproduce:
  `~/workspace/tools/whisper-env/bin/python tools/whisper_eval/run_eval.py`
  (`--quick` = 1 pseudo-voice smoke test; fixtures regenerate
  deterministically and are gitignored).

## Measured results

### Intent accuracy by SNR (30 clips per cell)

| config | clean | +15 | +10 | +5 | 0 | −5 dB | all |
|---|---|---|---|---|---|---|---|
| base / vocab | 87% | 93% | 93% | 90% | 80% | 83% | **88% (158/180)** |
| tiny / vocab | 83% | 80% | 83% | 90% | 87% | 93% | **86% (155/180)** |
| base / none | 73% | 73% | 73% | 77% | 70% | 73% | 73% (132/180) |
| tiny / none | 60% | 57% | 57% | 60% | 60% | 60% | 59% (106/180) |

At ≤ +5 dB (the car-relevant band): base/vocab 84% (76/90),
tiny/vocab 90% (81/90), base/none 73% (66/90), tiny/none 60%
(54/90). **Accuracy is flat across SNR** — this synthetic
low-frequency noise barely hurts Whisper; the errors are
vocabulary/TTS errors, present even clean. Real car noise
(non-stationary, mic AGC, phone placement, a real voice) will
not be this kind; do not read "−5 dB = 83–93%" as a car promise.

### Per intent (all SNRs, 18 clips each)

| intent | base/vocab | tiny/vocab | base/none | tiny/none |
|---|---|---|---|---|
| nearest camera | 100% | 100% | 39% | 0% |
| conditions | 78% | 100% | 39% | 100% |
| watch route | 94% | 78% | 72% | 28% |
| report camera | 100% | 83% | 100% | 89% |
| risk at State/79th | 78% | 61% | 56% | 11% |
| safest time to leave | 67% | 100% | 78% | 72% |
| safer route | 67% | 39% | 61% | 22% |
| yes | 100% | 100% | 100% | 100% |
| no | 100% | 100% | 100% | 94% |
| stop | 94% | 100% | 89% | 72% |

### Wake, slots, false wake, hallucination

- **Wake recall** ("hey Freda" heard as an accepted wake
  variant, 126 clips): base/vocab **91% (115/126)**, tiny/vocab
  52% (65/126), base/none 22%, tiny/none **0%** — tiny hears
  espeak's "Freda" as "hey freedom / hey free…" every time.
  This is partly a TTS-pronunciation artifact; Gabriel's own
  "Freda" may land differently on both recognizers. It is also
  why Whisper should not be the wake listener without real-voice
  proof.
- **Slots** (watch/report/risk, 54 clips): base/vocab 93%
  (50/54; watch 18/18, report 18/18, risk 14/18), tiny/vocab
  69%, base/none 70%, tiny/none 35%.
- **False wake**: 0/45 near-misses and 0/9 noise-only, both
  models (no-prompt configs). **Hallucination**: tiny emitted
  "you" on 6/9 noise-only clips; base emitted nothing on 9/9.
  A noise gate / no-speech threshold is mandatory for tiny.
- **Yes/no**: 36/36 for base (both prompts) and tiny/vocab —
  the confirmation loop that hurt on Android (low confidence on
  bare "yes") is exactly where Whisper looks strongest here.
- **WER** (secondary): base/vocab 8.9%, tiny/vocab 27.5%,
  base/none 42.0%, tiny/none 59.3%. Parse accuracy is the
  metric that matters; WER punishes "hey freedom" equally with
  losing the command word.
- **Pseudo-voice variance is large**: base/vocab by voice =
  59/60, 43/60, 56/60. One TTS variant (female f3) accounts for
  most base misses. Real-speaker variance will differ again —
  another reason this eval cannot settle the ship decision.

### Systematic misses → cheap parser folds (post-hoc)

Base/vocab's 22 misses are mostly three repeatable mishears:
"what's our **condition**" (×4), "is there a **safe route**"
(×5), "**save/say this** time to leave" (×6), "walk my route"
(×1). Adding three folds to the scorer (`condition`→conditions,
`safe route`→safer route, `walk my route`→watch my route)
re-scores base/vocab **158 → 168/180 (93%)** and base/none
132 → 148/180 on the *same* transcripts. That is tuned on the
test set — treat as a hypothesis for the A/B, not a result.
Any fold shipped in the real parser needs its own false-positive
check (e.g. "safe route" in ordinary speech) and Gabriel's
approval; none was added here (app code out of scope).

### Latency and size (measured, VM)

- Model files on disk (faster-whisper CT2): tiny `model.bin`
  75.5 MB, base 145.2 MB. Load: tiny ~1.7–3.5 s, base ~11 s
  (shared VM, load average ~3 — upper bounds, not phone numbers).
- Per-clip latency on this shared 4-vCPU VM: medians 2.1–3.2 s
  across configs under contention; an earlier uncontended
  tiny/no-prompt run measured median 0.66 s, p90 0.74 s.
  Relative order only: base ≈ 1.5–2× tiny; the vocabulary
  prompt adds decode time. **Phone latency must be measured in
  the A/B** — see estimates below.

## Android options — ESTIMATES (local knowledge, no web check)

Everything in this section is an estimate from prior knowledge,
labelled as such; verify against current releases before building.

- **whisper.cpp** (ggml, JNI): model files *est.* tiny.en q5_1
  ~31 MB, base.en q5_1 ~57 MB (f16 ~75/142 MB); native lib
  arm64 *est.* 1–4 MB. Latency for a short command with the
  encoder window cropped (`audio_ctx`) *est.* ~0.3–1 s tiny /
  ~0.8–2.5 s base on a flagship, 2–4× slower mid-range;
  uncropped, Whisper's fixed 30 s window dominates and short
  commands pay for silence. No streaming partials; endpointing
  is ours to build (VAD + silence timeout). Vocabulary prompt
  supported (`initial_prompt`). English-only `.en` models are
  the right pick (smaller, better at this size).
- **sherpa-onnx** (ONNX Runtime, Flutter plugin exists):
  runtime *est.* ~8–20 MB per ABI; Whisper ONNX int8 *est.*
  tiny ~40–70 MB, base ~90–140 MB total. Its bigger draw is
  the alternatives in the same runtime: **streaming zipformer
  transducer** models *est.* ~25–70 MB int8 with true streaming
  partials, endpoint detection, and hotword biasing; and a
  dedicated **keyword-spotting** model *est.* ~3–10 MB that
  could own "hey Freda" wake duty at a fraction of Whisper's
  battery cost. Streaming partials matter for barge-in feel;
  Whisper (either runtime) answers only after you stop talking.
- **Battery**: continuous Whisper decoding is sustained
  multi-core work — *est.* an order of magnitude more than the
  current recognizer wake loop. Whisper must be gated by
  tap-to-talk, the existing wake word, VAD, or a KWS model.
- **Integration costs either way**: mic ownership (Android
  `SpeechRecognizer` and a raw-audio Whisper pipeline cannot
  easily share the mic — the command stage would switch
  engines, not run both on one stream, unless we capture audio
  ourselves and feed both); a 30–150 MB model download/storage
  UX (precedent exists: brain tiers at 0.39–1.12 GB, exclusive
  tier); fallback when the model is absent; OEM CPU variance.
  Privacy is equal: on-device, nothing sent anywhere.
- **What Android's recognizer keeps**: zero size, streaming
  partials, confidence scores + alternatives (the parser's
  candidate-choosing and low-confidence repeat-back already use
  them), and it is already shipped and tuned. Whisper must
  *beat* it, not match it.

## Decision gate — Gabriel phone A/B (ship only if it wins)

Pre-register before building the test build:

1. **Build**: exclusive-tier test build, Whisper base.en
   (whisper.cpp q5 or sherpa-onnx int8) + the exact vocabulary
   prompt from this eval, behind a Settings toggle; Android
   recognizer remains the other arm. Both arms log transcript,
   parsed intent, latency, and confidence where available.
   Same parser, same repeat-back rules, both arms.
2. **Protocol**: Gabriel speaks each of the 10 phrases ≥5 times
   per condition per arm: (a) parked quiet, (b) parked with
   radio/fan, (c) driving (passenger operates the phone / taps;
   Gabriel only speaks). Randomize arm order per block. Include
   20 near-miss / ordinary-speech trials and 10 yes/no
   confirmation exchanges per arm. Score intent accuracy blind
   from logs.
3. **Ship thresholds** (all must hold): Whisper intent accuracy
   ≥ Android **+10 points** in conditions (b)+(c) combined;
   yes/no ≥ 95% and ≥ Android; false wake ≤ Android and
   ≤ 1 per 20 near-miss trials; p90 command latency ≤ 2.5 s
   after speech ends on Gabriel's phone; no worse battery feel
   over a 30-minute drive with wake on.
4. **Outcomes**: pass → ship as exclusive-tier option, Android
   stays default until a second phone confirms; tie or fail →
   do not ship, keep the eval and revisit only with a better
   model (small.en, streaming zipformer + hotwords, or a
   fine-tune). Partial win (e.g. yes/no only) → consider
   Whisper solely as the confirmation-stage recognizer, which
   is a smaller build than full command replacement.

## Next data step (before any fine-tune)

This eval's ceiling is espeak. Cheapest real evidence, in order:
(1) Gabriel records the 10 phrases ×5 on his phone (parked +
car) — score Whisper offline against those WAVs before building
anything into the app; (2) augment with online audio Gabriel has
approved (e.g. Common Voice clips of the command words, real
car-noise recordings) mixed at calibrated SNRs with this same
script; (3) only if prompt-biasing plateaus, fine-tune tiny/base
on command vocabulary — with a held-out speaker set, since
fine-tuning on the test phrases would inflate exactly like the
post-hoc folds above.

## Limitations

Synthetic TTS speech (3 pseudo-voices, one TTS engine);
stationary synthetic noise, no mic/AGC/placement effects; no
Android baseline; parser mirror covers the 10 test intents, not
the full brain-request surface; latency measured on a shared VM;
Android size/latency figures are estimates. Numbers here rank
Whisper configurations against each other — they do not predict
Gabriel's car.
