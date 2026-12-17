#!/usr/bin/env python3
"""Merge LoRA adapter into base, save HF dir, convert to GGUF Q8_0."""
import argparse, subprocess, sys
from pathlib import Path

import torch
from peft import PeftModel
from transformers import AutoModelForCausalLM, AutoTokenizer

HERE = Path(__file__).parent

ap = argparse.ArgumentParser()
ap.add_argument("--adapter", default="adapter")
ap.add_argument("--out-gguf", default="redunator-fastest-tuned-q8_0.gguf")
args = ap.parse_args()

base = AutoModelForCausalLM.from_pretrained(HERE/"base-model",
                                            dtype=torch.bfloat16)
model = PeftModel.from_pretrained(base, HERE/args.adapter)
model = model.merge_and_unload()
merged = HERE/"merged-model"
model.save_pretrained(merged, safe_serialization=True)
tok = AutoTokenizer.from_pretrained(HERE/"base-model")
tok.save_pretrained(merged)
print("merged ->", merged)
cmd = [sys.executable, str(HERE/"llama.cpp/convert_hf_to_gguf.py"),
       str(merged), "--outtype", "q8_0",
       "--outfile", str(HERE/args.out_gguf)]
print(" ".join(cmd))
subprocess.run(cmd, check=True)
print("gguf ->", HERE/args.out_gguf)
