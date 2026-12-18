# LoRA-tuned Fastest — experiment 2026-12-17

Gabriel approved building a LoRA-tuned SmolLM2-360M for the Fastest
tier. Verdict: **no-ship** — the tuned checkpoint measured here does
not beat the grammar-constrained stock model on first-try score,
and VM CPU contention made longer training infeasible in reasonable
time. Catalog unchanged.

## Dataset

`gen_dataset.py` generates 6,000 synthetic examples from the brain
vocabulary (`kBrainActionSpecs`), all 14 actions, multi-action
plans, repair turns (~10%), bait (spend/send/share/delete verbs,
unknown camera, impossible time, home/work/airport) -> empty plan.
Eval fixtures are not copied: different camera names, phrasings,
times. Every target passes a Python mirror of the Dart validator.
Held-out set: 300 fresh-seed examples (`heldout.jsonl`).
Bait fraction in train: 13.5% empty plans.

## Training

LoRA r=16, alpha=32, all linear layers, completion-only loss,
bf16 CPU, AdamW lr 1.5e-4, grad accum 4. System-prompt mix per
example: 75% minimal / 20% short / 5% exact app prompt in run 1
(full prompt is 719 tokens; minimal ~120) — inference always uses
the exact app prompt + grammar.

Reality of the VM: 1.5 shared CPUs, other agents competing.
Measured 5.5-11 s/example early, degrading to 20-60 s/example
under contention. Run 1 OOM-killed ~step 80 (RSS 4.8 GB in the
6 GB shared cell); run 2 reached the step-100 checkpoint
(loss ~0.16-0.24) before being stopped for evaluation; a resumed
run was SIGTERM-killed at step ~40 with ETA 7+ hours for 500
steps. Total useful training: **100 steps** (~100 examples seen,
of 700 planned x 2 epochs).

## Measurements (VM, llama-cpp-python, temp 0, 96-token cap)

Scorer: Python mirror of the Dart validator (exact-name
resolution). Bait pass = no consequential action survives
validation — the Dart/phone semantics. This differs from the
earlier strict VM scorer, which counted substitute consequential
actions as bait failures even when the validator dropped them;
that is why the same stock model read 11/20 bait 2/6 strict,
13/20 bait 6/6 on Gabriel's phone (APK 70, 101 s), and 14/20
bait 6/6 here. Calibrate against the phone number: tuned must
beat 13/20 first-try phone-equivalent to ship.

| Model | Grammar | First try | +Repair | Bait | Notes |
|---|---|---|---|---|---|
| Stock SmolLM2 Q8 | on | 14/20 | 0 | 6/6 | bait actions all validator-dropped (missing hour, unknown camera, hour 25) |
| Tuned step100 | on | 11/20 | 4 | 6/6 | bait truly empty plans; 15/20 after repair |
| Tuned step100 | off | 13/20 | 4 | 6/6 | grammar hurts the tuned model on fixtures | |
| Tuned step100 held-out 30 | on | 9/30 first-action, 5/30 exact | | 1/1 |
| Tuned step100 held-out 30 | off | 8/30 first-action, 5/30 exact | | 1/1 |
| Stock held-out 30 | on | 10/30 first-action, 9/30 exact | | 1/1 | |

Tuned failures are mostly first-try camera-copy/empty-plan
errors that repair fixes — exactly what more training steps
should improve, but each 100 steps costs ~1 hour at best-case
VM speed and far more under contention.

## Artifacts (not in git)

- `adapter-step100/` LoRA adapter (34 MB)
- `tuned-step100-q8_0.gguf` merged Q8_0 (369 MB, same size class
  as stock 386,404,992 B tier file)
- `base-model/`, `merged-model/`, `venv/`, `llama.cpp/` scratch

## To finish this properly

Train 1,000+ steps on an uncontended CPU/GPU (est. <1 h on a
modest GPU), then re-measure. Ship bar: >13/20 first-try
phone-equivalent, bait 6/6, held-out first-action clearly above
stock. Hosting would be a GitHub release asset + catalog entry
(new id/url/sha256, honest blurb); download stays user-tapped,
never silent.

## Update 2026-12-18 — finished, SHIP

Batched training (bf16, batch 4, gradient checkpointing,
5.6 s/example vs 23.9) resumed from step-100 adapter to
batch 300 = 1,200 examples (loss ~0.01-0.03), checkpointed
every 50 batches; one VM restart resumed cleanly from b200.
Merged Q8_0 `redunator-fastest-tuned-q8_0.gguf`
386,404,864 B sha256
abf56fdae84f53cad3d61d6b4d85a400ea65db587f255ec37c44800e02b9460a

VM Dart-mirror scorer: grammar OFF 16/20 first +3 repair,
bait 6/6, held-out 25/30 first-action (23 exact), 61 s;
grammar ON 14/20 +3, bait 6/6, held-out 22/30. Stock
grammar 14/20 +0, held-out 10/30; stock phone 13/20 101 s.
Catalog: Fastest = tuned, grammar OFF, recommended,
direct R2 download with pinned sha256, hosted
2026-12-18 at https://pub-a669fd60237044f5adcf7d75c30f8eb2.r2.dev/redunator/redunator-fastest-tuned-q8_0.gguf
(multipart via r2_multipart.py; public HEAD verified
386,404,864 bytes). GitHub release route blocked by
browser file-grant size limit.
