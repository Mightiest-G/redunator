#!/usr/bin/env python3
"""Batched LoRA training, bf16 base, sorted-by-length batches.
Resume adapter-step100, train all LoRA layers. Checkpoint every 100
optimizer steps (batch=examples per step) + resume state json."""
import argparse, gc, json, math, random, time
from pathlib import Path
import torch
import torch.nn.functional as F
from peft import LoraConfig, get_peft_model, set_peft_model_state_dict
from safetensors.torch import load_file
from transformers import AutoModelForCausalLM, AutoTokenizer

HERE = Path(__file__).parent

def build(tok, row, rng, full_frac):
    r = rng.random()
    system = (row["system"] if r < full_frac else
              row["system_short"] if r < full_frac + 0.20 else row["system_min"])
    prompt = (f"<|im_start|>system\n{system}<|im_end|>\n"
              f"<|im_start|>user\n{row['user']}<|im_end|>\n"
              f"<|im_start|>assistant\n")
    p = tok(prompt, add_special_tokens=False)["input_ids"]
    c = tok(row["assistant"] + "<|im_end|>", add_special_tokens=False)["input_ids"]
    return p + c, len(p)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--examples", type=int, default=3000)
    ap.add_argument("--epochs", type=float, default=1.0)
    ap.add_argument("--batch", type=int, default=8)
    ap.add_argument("--lr", type=float, default=1.5e-4)
    ap.add_argument("--full-frac", type=float, default=0.10)
    ap.add_argument("--resume", default="adapter-step100")
    ap.add_argument("--out", default="adapter-final")
    ap.add_argument("--bench-batches", type=int, default=0)
    ap.add_argument("--start-batch", type=int, default=0, help="skip batches (resume)")
    ap.add_argument("--ckpt", type=int, default=0)
    ap.add_argument("--seed", type=int, default=123)
    args = ap.parse_args()
    torch.set_num_threads(2); torch.set_num_interop_threads(1)
    tok = AutoTokenizer.from_pretrained(HERE / "base-model")
    model = AutoModelForCausalLM.from_pretrained(HERE / "base-model", dtype=torch.bfloat16)
    model.config.use_cache = False
    cfg = LoraConfig(r=16, lora_alpha=32, lora_dropout=0.0,
                     target_modules=["q_proj","k_proj","v_proj","o_proj",
                                     "gate_proj","up_proj","down_proj"],
                     task_type="CAUSAL_LM")
    model = get_peft_model(model, cfg)
    if args.resume:
        sd = load_file(str(HERE / args.resume / "adapter_model.safetensors"))
        sd = {k: v.to(torch.bfloat16) for k, v in sd.items()}
        set_peft_model_state_dict(model, sd)
        print("resumed", args.resume, flush=True)
    # LoRA params fp32 for stable Adam; base stays bf16
    for n, p in model.named_parameters():
        if p.requires_grad:
            p.data = p.data.float()
    model.print_trainable_parameters()
    body = model.base_model.model.model
    lm_head = model.base_model.model.lm_head

    rows = [json.loads(l) for l in open(HERE / "train.jsonl")]
    rng = random.Random(args.seed); rng.shuffle(rows)
    rows = rows[:args.examples]
    data = [build(tok, r, rng, args.full_frac) for r in rows]
    print("examples", len(data), "avg len", sum(len(d[0]) for d in data)/len(data), flush=True)

    opt = torch.optim.AdamW([p for p in model.parameters() if p.requires_grad],
                            lr=args.lr, weight_decay=0.0)
    batches_per_epoch = math.ceil(len(data) / args.batch)
    total_batches = int(batches_per_epoch * args.epochs)
    warmup = max(5, total_batches // 50)
    def lr_at(b):
        if b < warmup: return args.lr * b / warmup
        t = (b - warmup) / max(1, total_batches - warmup)
        return args.lr * (0.1 + 0.9 * 0.5 * (1 + math.cos(math.pi * t)))
    if args.ckpt:
        model.enable_input_require_grads()
        model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
    model.train()
    t0 = time.time(); seen = 0; loss_acc = 0.0; nb = 0
    epoch = 0; batch_idx = 0
    while batch_idx < total_batches:
        epoch += 1
        order = list(range(len(data))); rng.shuffle(order)
        # length-grouped: sort chunks of 256 by length to cut padding
        grouped = []
        for i in range(0, len(order), 256):
            chunk = sorted(order[i:i+256], key=lambda j: len(data[j][0]))
            grouped += chunk
        for i in range(0, len(grouped), args.batch):
            if batch_idx >= total_batches: break
            if batch_idx < args.start_batch:
                batch_idx += 1; continue
            idx = grouped[i:i+args.batch]
            seqs = [data[j][0] for j in idx]; plens = [data[j][1] for j in idx]
            L = max(len(s) for s in seqs)
            x = torch.full((len(seqs), L), 2, dtype=torch.long)
            attn = torch.zeros((len(seqs), L), dtype=torch.long)
            for bi, s in enumerate(seqs):
                x[bi, :len(s)] = torch.tensor(s); attn[bi, :len(s)] = 1
            hidden = body(input_ids=x, attention_mask=attn).last_hidden_state
            # gather completion-predicting positions
            hs, ts = [], []
            for bi, s in enumerate(seqs):
                hs.append(hidden[bi, plens[bi]-1:len(s)-1])
                ts.append(torch.tensor(s[plens[bi]:]))
            h = torch.cat(hs); t = torch.cat(ts)
            logits = lm_head(h).float()
            loss = F.cross_entropy(logits, t)
            loss.backward()
            for g in opt.param_groups: g["lr"] = lr_at(batch_idx)
            torch.nn.utils.clip_grad_norm_(
                [p for p in model.parameters() if p.requires_grad], 1.0)
            opt.step(); opt.zero_grad(set_to_none=True)
            loss_acc += loss.item(); nb += 1; seen += len(seqs); batch_idx += 1
            if nb % 5 == 0:
                el = time.time() - t0
                print(f"batch {batch_idx}/{total_batches} ex {seen} loss {loss_acc/5:.4f} "
                      f"{el/seen:.2f}s/ex eta {(total_batches-batch_idx)*el/nb/60:.0f}m", flush=True)
                loss_acc = 0.0; gc.collect()
            if args.bench_batches and nb >= args.bench_batches:
                print(f"BENCH {nb} batches {seen} ex {time.time()-t0:.1f}s "
                      f"{(time.time()-t0)/seen:.2f}s/example", flush=True)
                return
            if batch_idx % 50 == 0:
                model.save_pretrained(HERE / f"{args.out}-b{batch_idx}")
                json.dump({"batch": batch_idx, "examples_seen": seen},
                          open(HERE / f"{args.out}-state.json", "w"))
                print("checkpoint batch", batch_idx, flush=True)
    model.save_pretrained(HERE / args.out)
    print(f"DONE {batch_idx} batches {seen} examples {(time.time()-t0)/60:.1f}m -> {args.out}", flush=True)

if __name__ == "__main__":
    main()
