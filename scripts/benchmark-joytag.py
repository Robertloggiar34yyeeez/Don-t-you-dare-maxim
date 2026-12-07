#!/usr/bin/env python3
"""Local-only JoyTag benchmark for non-sensitive photographic metadata.
No network access, production ranking, or provider integration.
"""
import argparse
import hashlib
import json
from pathlib import Path
import sys
import time

# Only these non-sensitive scene labels may be evaluated or emitted.
ALLOWED = frozenset({
    "indoors", "outdoors", "beach", "forest", "night", "sunset",
    "sky", "cloud", "tree", "water", "ocean", "mountain", "flower",
    "window", "door", "chair", "table", "plant", "monochrome",
    "landscape", "cityscape", "building", "room", "food", "car",
})

def summarize(tp, fp, fn):
    p = tp / (tp + fp) if tp + fp else 0.0
    r = tp / (tp + fn) if tp + fn else 0.0
    return {"precision": p, "recall": r,
            "f1": 2 * p * r / (p + r) if p + r else 0.0,
            "tp": tp, "fp": fp, "fn": fn}

def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True,
                        help="Trusted local checkout of upstream JoyTag code")
    parser.add_argument("--model", type=Path, required=True,
                        help="Directory containing official model weights, config and tags")
    parser.add_argument("--manifest", type=Path, required=True,
                        help="JSON array of local image paths and expected scene tags")
    parser.add_argument("--threshold", type=float, default=0.4)
    args = parser.parse_args()
    if not 0 < args.threshold < 1:
        parser.error("threshold must be between zero and one")
    import numpy as np
    import torch
    from PIL import Image, ImageOps

    sys.path.insert(0, str(args.source.resolve()))
    from Models import VisionModel
    vocab = [line.strip() for line in (args.model / "top_tags.txt").read_text().splitlines() if line.strip()]
    if len(vocab) != 5813 or len(set(vocab)) != len(vocab):
        raise ValueError("Unexpected vocabulary size or duplicates")
    supported = ALLOWED.intersection(vocab)
    examples = json.loads(args.manifest.read_text())
    if not isinstance(examples, list) or not examples:
        raise ValueError("Manifest must contain at least one labeled image")
    prepared = []
    for row in examples:
        if not isinstance(row["tags"], list) or not all(isinstance(t, str) for t in row["tags"]):
            raise ValueError("Expected tags must be a list of strings")
        expected = set(row["tags"])
        if not expected or not expected <= supported:
            raise ValueError("Labels must be supported scene tags")
        prepared.append((args.manifest.parent / row["image"], expected))
    model = VisionModel.load_model(str(args.model)).eval().to("cpu")
    if model.image_size != 448:
        raise ValueError("Unexpected image size")
    mean = np.array([0.48145466, 0.4578275, 0.40821073], dtype=np.float32)
    std = np.array([0.26862954, 0.26130258, 0.27577711], dtype=np.float32)
    indices = {t: vocab.index(t) for t in sorted(supported)}
    tp = fp = fn = 0
    durations = []
    per_tag = {t: [0, 0, 0] for t in sorted(supported)}
    with torch.inference_mode():
        for path, expected in prepared:
            with Image.open(path) as original:
                image = ImageOps.exif_transpose(original).convert("RGB")
                size = max(image.size)
                canvas = Image.new("RGB", (size, size), "white")
                canvas.paste(image, ((size-image.width)//2, (size-image.height)//2))
                image = canvas.resize((448, 448), Image.Resampling.BICUBIC)
                x = (np.asarray(image, dtype=np.float32)/255 - mean) / std
                tensor = torch.from_numpy(x.transpose(2, 0, 1).copy()).unsqueeze(0)
            start = time.perf_counter()
            scores = model({"image": tensor})["tags"].sigmoid().cpu().numpy()
            durations.append(time.perf_counter()-start)
            if scores.shape != (1, len(vocab)) or not np.isfinite(scores).all():
                raise ValueError("Unexpected model output")
            predicted = {t for t, i in indices.items() if scores[0, i] >= args.threshold}
            tp += len(expected & predicted)
            fp += len(predicted - expected)
            fn += len(expected - predicted)
            for tag in supported:
                counts = per_tag[tag]
                counts[0] += int(tag in expected and tag in predicted)
                counts[1] += int(tag not in expected and tag in predicted)
                counts[2] += int(tag in expected and tag not in predicted)
    print(json.dumps({
        "images": len(prepared), "threshold": args.threshold,
        "weights_sha256": sha256(args.model / "model.safetensors"),
        "vocabulary_sha256": sha256(args.model / "top_tags.txt"),
        "inference_ms_median": round(float(np.median(durations))*1000, 2),
        "inference_ms_p95": round(float(np.percentile(durations, 95))*1000, 2),
        "micro": summarize(tp, fp, fn),
        "per_tag": {t: summarize(*counts) for t, counts in per_tag.items()},
    }, indent=2))

if __name__ == "__main__":
    main()
