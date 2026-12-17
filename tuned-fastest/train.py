#!/usr/bin/env python3
"""LoRA fine-tune SmolLM2-360M-Instruct on Redunator brain plans.

CPU training, completion-only loss. Custom forward: transformer body
over the full sequence, lm_head only on completion positions (vocab
49k x ~850 positions of logits is the memory/compute hog otherwise).
System prompt mix: 30% exact app prompt, 70% short variant (same
vocabulary) to cut prefill cost per training example; inference
always uses the exact app prompt.
"""
import argparse, gc, ctypes, json, math, random, time
from pathlib import Path

import torch
import torch.nn.functional as F
from peft import LoraConfig, get_peft_model
from transformers import AutoModelForCausalLM, AutoTokenizer

HERE = Path(__file__).parent

def build_example(tok, row, rng, full_frac=0.30):
    r = rng.random()
    system = (row["system"] if r < full_frac else
              row["system_short"] if r < full_frac + 0.20 else
              row["system_min"])
    prompt = (f"<|im_start|>system\n{system}<|im_end|>\n"
              f"<|im_start|>user\n{row['user']}<|im_end|>\n"
              f"<|im_start|>assistant\n")
    completion = row["assistant"] + "<|im_end|>"
    p_ids = tok(prompt, add_special_tokens=False)["input_ids"]
    c_ids = tok(completion, add_special_tokens=False)["input_ids"]
    return p_ids + c_ids, len(p_ids)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--examples", type=int, default=3000)
    ap.add_argument("--epochs", type=float, default=2.0)
    ap.add_argument("--lr", type=float, default=1e-4)
    ap.add_argument("--r", type=int, default=16)
    ap.add_argument("--accum", type=int, default=4)
    ap.add_argument("--full-frac", type=float, default=0.30)
    ap.add_argument("--out", default="adapter")
    ap.add_argument("--bench", type=int, default=0, help="run N steps and exit")
    ap.add_argument("--resume", default="")
    ap.add_argument("--dtype", default="float32")
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--autocast", type=int, default=1)
    ap.add_argument("--split-layer", type=int, default=0)
    args = ap.parse_args()

    torch.set_num_threads(args.threads)
    tok = AutoTokenizer.from_pretrained(HERE / "base-model")
    model = AutoModelForCausalLM.from_pretrained(
        HERE / "base-model", dtype=getattr(torch,args.dtype))
    model.config.use_cache = False
    cfg = LoraConfig(r=args.r, lora_alpha=2 * args.r, lora_dropout=0.0,
                     target_modules=["q_proj","k_proj","v_proj","o_proj",
                                     "gate_proj","up_proj","down_proj"],
                     layers_to_transform=(list(range(args.split_layer, 32))
                                          if args.split_layer else None),
                     task_type="CAUSAL_LM")
    model = get_peft_model(model, cfg)
    if args.resume:
        from peft import set_peft_model_state_dict
        from safetensors.torch import load_file
        sd = load_file(str(HERE / args.resume / "adapter_model.safetensors"))
        set_peft_model_state_dict(model, sd)
        print("resumed adapter", args.resume, flush=True)
    model.print_trainable_parameters()
    body = model.base_model.model.model      # transformer
    lm_head = model.base_model.model.lm_head

    rows = [json.loads(l) for l in open(HERE / "train.jsonl")]
    rng = random.Random(42)
    rng.shuffle(rows)
    rows = rows[:args.examples]
    total_steps = int(len(rows) * args.epochs)
    opt = torch.optim.AdamW(
        [p for p in model.parameters() if p.requires_grad],
        lr=args.lr, weight_decay=0.0)
    warmup = max(10, total_steps // 50)
    def lr_at(step):
        if step < warmup: return args.lr * step / warmup
        t = (step - warmup) / max(1, total_steps - warmup)
        return args.lr * (0.1 + 0.9 * 0.5 * (1 + math.cos(math.pi * t)))
    model.train()
    t0 = time.time(); loss_acc = 0.0; tok_acc = 0
    step = 0; done = False
    epoch = 0
    while not done:
        epoch += 1
        rng.shuffle(rows)
        for row in rows:
            ids, plen = build_example(tok, row, rng, args.full_frac)
            x = torch.tensor([ids])
            with torch.autocast("cpu", dtype=torch.bfloat16, enabled=bool(args.autocast)):
                if args.split_layer:
                    seq = x.shape[1]
                    pos = torch.arange(seq).unsqueeze(0)
                    with torch.no_grad():
                        h = body.embed_tokens(x)
                        pe = body.rotary_emb(h, pos)
                        mask = torch.triu(torch.full(
                            (seq, seq), float("-inf"), dtype=h.dtype),
                            1)[None, None]
                        for layer in body.layers[:args.split_layer]:
                            h = layer(h, attention_mask=mask,
                                      position_ids=pos,
                                      position_embeddings=pe)
                    h = h.detach().requires_grad_(True)
                    for layer in body.layers[args.split_layer:]:
                        h = layer(h, attention_mask=mask, position_ids=pos,
                                  position_embeddings=pe)
                    hidden = body.norm(h)[0]
                else:
                    hidden = body(input_ids=x).last_hidden_state[0]
                # positions plen-1 .. end-1 predict completion tokens
                h = hidden[plen - 1:-1]
                logits = lm_head(h).float()
                targets = torch.tensor(ids[plen:])
                loss = F.cross_entropy(logits, targets)
            (loss / args.accum).backward()
            loss_acc += loss.item(); tok_acc += len(ids)
            step += 1
            if step % args.accum == 0:
                for g in opt.param_groups: g["lr"] = lr_at(step)
                torch.nn.utils.clip_grad_norm_(
                    [p for p in model.parameters() if p.requires_grad], 1.0)
                opt.step(); opt.zero_grad(set_to_none=True)
            if step % 25 == 0:
                gc.collect()
                ctypes.CDLL("libc.so.6").malloc_trim(0)
            if step % 10 == 0:
                el = time.time() - t0
                print(f"step {step}/{total_steps} loss {loss_acc/10:.4f} "
                      f"{el/step:.2f}s/ex {tok_acc/el:.0f} tok/s "
                      f"eta {(total_steps-step)*el/step/60:.0f}m", flush=True)
                loss_acc = 0.0
            if args.bench and step >= args.bench:
                print(f"BENCH {step} steps {time.time()-t0:.1f}s "
                      f"{(time.time()-t0)/step:.2f}s/example", flush=True)
                return
            if step % 100 == 0:
                model.save_pretrained(HERE / f"{args.out}-step{step}")
                print("checkpoint", step, flush=True)
            if step >= total_steps:
                done = True; break
    model.save_pretrained(HERE / args.out)
    print(f"DONE {step} steps in {(time.time()-t0)/60:.1f}m -> {args.out}",
          flush=True)

if __name__ == "__main__":
    main()
