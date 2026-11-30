"""Download the deployed PsyNamic models from Hugging Face into pipeline/models/.

Every entry of pipeline/model_paths.json has a model_path `models/<run>/<checkpoint>`. That model
lives in the Hugging Face repo `STRIDE-lab/<run>` (underscores replaced by hyphens), e.g.
`models/biolinkbert_relevant_20261107/checkpoint-1130` <- `STRIDE-lab/biolinkbert-relevant-20261107`.
Only the files needed for inference are downloaded, to exactly the path that predict.py loads.

Check the files afterwards (inside pipeline/):
    sha256sum -c --quiet models.sha256

--check-load then loads every model with predict.load_model (as the weekly pipeline does) and runs
one forward pass, to make sure the installed transformers version can use the checkpoints.

Usage on the server, from the repository root (runs in the pipeline image, no local Python needed):
    docker compose run --rm --no-deps -T -e HF_HOME=/tmp/hf_home pipeline \
        python -m pipeline.download_models [--check-load]
"""
import argparse
import json
import logging
import os
import shutil
import sys
import tempfile

ORG = "STRIDE-lab"
FILES = ["config.json", "model.safetensors", "special_tokens_map.json",
         "tokenizer_config.json", "tokenizer.json", "vocab.txt"]
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SAMPLE_TEXT = ("Psilocybin 25 mg versus placebo for treatment-resistant depression: "
               "a randomized controlled trial in 60 adults.")


def repo_id(run_dir: str) -> str:
    return f"{ORG}/{run_dir.replace('_', '-')}"


def download(entries: list, revision: str, force: bool):
    from huggingface_hub import hf_hub_download

    for i, e in enumerate(entries, 1):
        parts = e["model_path"].split("/")
        if len(parts) != 3 or parts[0] != "models":
            raise ValueError(f"Unexpected model_path for {e['task']}: {e['model_path']}")
        run = parts[1]
        target = os.path.join(SCRIPT_DIR, e["model_path"])
        prefix = f"[{i}/{len(entries)}] {e['task']}"

        if not force and all(os.path.isfile(os.path.join(target, f)) for f in FILES):
            print(f"{prefix}: already present, skipped", flush=True)
            continue

        print(f"{prefix}: {repo_id(run)}@{revision} -> pipeline/{e['model_path']}", flush=True)
        os.makedirs(target, exist_ok=True)
        # Download into a throwaway cache, then copy real files (no symlinks into a cache that
        # disappears with the container). Copy to a temp name first so an interrupted run never
        # leaves a truncated file under the final name.
        with tempfile.TemporaryDirectory() as cache:
            for fname in FILES:
                src = hf_hub_download(repo_id(run), fname, revision=revision, cache_dir=cache)
                dst = os.path.join(target, fname)
                shutil.copyfile(src, dst + ".part")
                os.replace(dst + ".part", dst)


def check_load(entries: list) -> bool:
    import torch
    import transformers
    from pipeline.predict import load_model

    logging.basicConfig(level=logging.WARNING, force=True)
    print(f"Load test with transformers {transformers.__version__}, torch {torch.__version__} "
          f"(models were trained with transformers 4.57.6)", flush=True)
    all_ok = True
    for i, e in enumerate(entries, 1):
        prefix = f"[{i}/{len(entries)}] {e['task']}"
        try:
            model, tokenizer, device = load_model(e["model_path"], e["task"])
            enc = tokenizer(SAMPLE_TEXT, return_tensors="pt", truncation=True, max_length=512).to(device)
            with torch.no_grad():
                n_out = model(**enc).logits.shape[-1]
            n_labels = len(e["id2label"])
            if n_out == n_labels:
                print(f"{prefix}: OK", flush=True)
            else:
                all_ok = False
                print(f"{prefix}: FAILED - model has {n_out} outputs, model_paths.json {n_labels} labels", flush=True)
            del model
        except Exception as ex:  # report every model, then fail
            all_ok = False
            print(f"{prefix}: FAILED - {type(ex).__name__}: {ex}", flush=True)
    return all_ok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--revision", default="main", help="branch, tag or commit of the HF repos (default: main)")
    ap.add_argument("--force", action="store_true", help="download again even if all files exist")
    ap.add_argument("--check-load", action="store_true",
                    help="after downloading, load every model and run one forward pass")
    ap.add_argument("--check-only", action="store_true", help="only run the load test, no download")
    args = ap.parse_args()

    with open(os.path.join(SCRIPT_DIR, "model_paths.json"), encoding="utf-8") as f:
        entries = json.load(f)

    if not args.check_only:
        download(entries, args.revision, args.force)
        print("Download done. Verify with: cd pipeline && sha256sum -c --quiet models.sha256", flush=True)
    if args.check_load or args.check_only:
        if not check_load(entries):
            sys.exit(1)
        print("All models load and predict.", flush=True)


if __name__ == "__main__":
    main()
