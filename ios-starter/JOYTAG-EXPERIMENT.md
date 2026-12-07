# JoyTag photographic metadata experiment

This is an isolated local benchmark, not an installed iOS encoder or a recommendation-engine change. The upstream model is predominantly trained on illustrated data; evaluate before integrating.

Sources: https://github.com/fpgaminer/joytag and https://huggingface.co/fancyfeast/joytag/tree/6b7f16331a6ccf0fdce37d5a9564715f6e772b22 (Apache-2.0 as listed by upstream).

Use a trusted local upstream checkout, the pinned model revision, a virtual environment with its documented PyTorch dependencies, and a consented, locally stored, non-sensitive photographic validation set. Do not send images to hosted inference services. The benchmark reports aggregate metrics only, not personal attributes or image paths. Annotate all applicable supported scene tags to avoid misleading false-positive counts.

Example manifest (local files, relative to manifest):

```json
[
  {"image": "forest.jpg", "tags": ["forest", "tree", "outdoors"]},
  {"image": "room.jpg", "tags": ["indoors", "chair", "table"]}
]
```

```sh
python scripts/benchmark-joytag.py --source /path/to/joytag --model /path/to/weights --manifest /path/to/manifest.json
```

Run on a holdout set and compare against the existing photographic classification baseline using the same annotations. Report precision, recall, F1, inference latency and device memory. If results justify a native port, validate a pinned Core ML export against the reference outputs and keep it optional. Do not ship untested weights or run inference in the playback path. No production code, provider requests, user profiles, or CI workflows are changed by this experiment.
