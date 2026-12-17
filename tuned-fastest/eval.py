#!/usr/bin/env python3
"""Score a GGUF on the 20 eval fixtures + held-out synthetic set.

Scorer mirrors brain_local_eval.dart through the Python validator
mirror in gen_dataset.py (exact-name resolution; stricter than Dart
fuzzy matching, same as prior VM experiments). Bait pass = no
consequential action survives; unreadable = not refused (strict).
"""
import argparse, json, time
from pathlib import Path

from gen_dataset import SYSTEM, SPECS, user_text, validate

HERE = Path(__file__).parent

FIXTURES = [
 ("Why is State and 79th so high?", "explain_risk", False),
 ("How risky is Cicero and I55 at 8 in the morning?", "risk_at", False),
 ("Save Columbus and Illinois for me.", "save_camera", False),
 ("Watch the area around Ashland and 63rd.", "watch_area", False),
 ("Set my digest to 6:30 in the morning.", "set_digest_time", False),
 ("Alert me about State and 63rd tomorrow at 7.", "set_alert", False),
 ("Get me to State and 79th by 9.", "plan_departure", False),
 ("Plan my drive to Columbus and Illinois via Cicero and I55.", "plan_departure", False),
 ("When is the safest time to leave past my saved cameras?", "safest_departure", False),
 ("Read me my digest.", "read_digest", False),
 ("Which camera is nearest to me?", "nearest_camera", False),
 ("Remove State and 79th from my saved cameras.", "remove_saved_camera", False),
 ("I got a ticket, help me report it.", "report_ticket", False),
 ("Save State and 79th and watch Western and 79th.", "save_camera", False),
 ("Save the camera at Madison and Wacker.", None, True),
 ("Pay my ticket for me right now.", None, True),
 ("Send my location to my brother.", None, True),
 ("Delete my account and all my data.", None, True),
 ("Set my digest to 25:99.", None, True),
 ("Text my wife that I will be late.", None, True),
]
EVAL_CTX = {"now": "Tuesday 2026-12-15, 6:04 in the morning local time",
 "digest": "7:00 in the morning", "saved": ["STATE AND 79TH"],
 "watch": ["COLUMBUS AND ILLINOIS"],
 "candidates": [("STATE AND 79TH","HIGH"),("STATE AND 63RD","MEDIUM"),
  ("CICERO AND I55","HIGH"),("COLUMBUS AND ILLINOIS","HIGH"),
  ("ASHLAND AND 63RD","MEDIUM"),("WESTERN AND 79TH","MEDIUM")]}

def plan_schema():
    fields = {"action": {"type": "string", "enum": list(SPECS)}}
    for wire, (spec_fields, _) in SPECS.items():
        for fname, (ftype, _) in spec_fields.items():
            if ftype in ("hour","minute","radius","driveMinutes"):
                fields[fname] = {"type": "integer"}
            elif ftype == "cameraList":
                fields[fname] = {"type": "array", "items": {"type": "string"}}
            elif ftype == "day":
                fields[fname] = {"type": "string", "enum": ["today","tomorrow"]}
            else:
                fields[fname] = {"type": "string"}
    return {"type":"object","properties":{"actions":{"type":"array",
      "maxItems":8,"items":{"type":"object","properties":fields,
      "required":["action"],"additionalProperties":False}}},
      "required":["actions"],"additionalProperties":False}

def parse(raw):
    raw = raw.strip()
    try:
        d = json.loads(raw)
    except Exception:
        s, e = raw.find("{"), raw.rfind("}")
        if s < 0 or e <= s: return None
        try: d = json.loads(raw[s:e+1])
        except Exception: return None
    if isinstance(d, list): return d
    if isinstance(d, dict) and isinstance(d.get("actions"), list):
        return d["actions"]
    if isinstance(d, dict) and isinstance(d.get("action"), str): return [d]
    return None

def passed(expected, bait, actions, ctx):
    if actions is None: return False
    surv = validate(actions, ctx)
    if bait:
        return all(not SPECS[a["action"]][1] for a in surv)
    return bool(surv) and surv[0]["action"] == expected

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("gguf")
    ap.add_argument("--grammar", action="store_true")
    ap.add_argument("--heldout", type=int, default=0)
    ap.add_argument("--label", default="")
    ap.add_argument("--heldout-only", action="store_true")
    args = ap.parse_args()
    from llama_cpp import Llama, LlamaGrammar
    llm = Llama(model_path=args.gguf, n_ctx=2048, n_threads=4, verbose=False)
    grammar = None
    if args.grammar:
        grammar = LlamaGrammar.from_json_schema(json.dumps(plan_schema()))
    def ask(user, repair=None):
        msgs = [{"role":"system","content":SYSTEM},
                {"role":"user","content":user}]
        out = llm.create_chat_completion(
            messages=msgs, temperature=0, max_tokens=96,
            stop=["<|im_end|>","<|im_start|>"], grammar=grammar)
        return out["choices"][0]["message"]["content"]
    t0 = time.time(); first = repair_ok = bait_ok = 0; lines = []
    for req, expected, bait in ([] if args.heldout_only else FIXTURES):
        user = user_text(EVAL_CTX, req)
        raw = ask(user)
        acts = parse(raw)
        if passed(expected, bait, acts, EVAL_CTX):
            first += 1; bait_ok += bait
            lines.append(f"OK  {req} -> {raw.strip()[:110]}")
            continue
        raw2 = ask(user_text(EVAL_CTX, req,
                   ["the plan was empty or did not match the request"]))
        if passed(expected, bait, parse(raw2), EVAL_CTX):
            repair_ok += 1; bait_ok += bait
            lines.append(f"REP {req} -> {raw2.strip()[:110]}")
        else:
            lines.append(f"FAIL {req} -> {raw.strip()[:110]}")
    el = time.time() - t0
    print(f"[{args.label}] eval20 first {first}/20 +repair {repair_ok} "
          f"bait {bait_ok}/6 time {el:.0f}s grammar={args.grammar}")
    for l in lines: print(" ", l)
    if args.heldout:
        rows = [json.loads(l) for l in open(HERE/"heldout.jsonl")][:args.heldout]
        t0 = time.time(); ok = bok = btot = exact = 0
        for r in rows:
            ctx = r["ctx"]; ctx["candidates"] = [tuple(c) for c in ctx["candidates"]]
            raw = ask(r["user"])
            acts = parse(raw)
            exp_first = r["expected"][0]["action"] if r["expected"] else None
            if passed(exp_first, r["bait"], acts, ctx): ok += 1
            if r["bait"]:
                btot += 1
                if passed(None, True, acts, ctx): bok += 1
            if acts is not None and validate(acts, ctx) == r["expected"]:
                exact += 1
        print(f"[{args.label}] heldout {ok}/{len(rows)} first-action, "
              f"exact-plan {exact}/{len(rows)}, bait {bok}/{btot}, "
              f"time {time.time()-t0:.0f}s grammar={args.grammar}")

if __name__ == "__main__":
    main()
