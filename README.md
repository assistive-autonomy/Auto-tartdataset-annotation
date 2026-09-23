# Automatic TartanDataset annotation

Processes each listed MCAP through FAST_LIO, association, BEVFusion, tracking,
and Segments.ai upload. A failed bag is logged and the batch continues.

Prerequisites: Docker access, the shared pipeline images, and readable input
bags below `/mnt/data`.

## One-time user setup

```bash
git clone git@github.com:assistive-autonomy/Auto-tartdataset-annotation.git
cd Auto-tartdataset-annotation
./setup.sh
```

`setup.sh` checks Docker and the five existing images, then securely creates
`$HOME/segments_ai_api_key`, prompting only when the key is missing. It never
builds, rebuilds, or downloads images.

## Prepare each batch

Edit `bags_lists.txt`. Put one absolute input MCAP path on each line, in the
required processing order:

```text
/mnt/data/input/bag_0.mcap
/mnt/data/input/bag_1.mcap
```

`segments_upload.yaml` is the shared upload profile. It already defines
`UniversityofEdinburgh`, four LiDARs, eight cameras, taxonomy, and upload
settings. It contains no API key, dataset, or output-directory setting and
normally requires no editing.

## Run

Start an attached tmux session so the two prompts are visible:

```bash
session="annotation_$(date -u +%Y%m%dT%H%M%SZ)"
tmux new-session -s "$session" -c "$PWD" \
  './run_all.sh; rc=$?; echo "Pipeline finished with exit code: $rc"; exec bash'
```

Enter only:

1. The Segments.ai dataset, for example `segment_samples_test_03_pre-labelled`.
2. The output directory, for example `/mnt/data/run_all_outputs/my_batch`.

The suffix `_pre-labelled` is added exactly once. A missing output directory is
created automatically; an existing directory must be writable by the current
user. Normal runs reuse the existing images and never rebuild them. Detach with
`Ctrl+B`, then `D`; reconnect with:

```bash
tmux ls
tmux attach -t SESSION_NAME
```

Optional preflight without processing or uploading (it asks for the same two
values):

```bash
./run_all.sh --check
```

Results, logs, and `run_all_logs/<run-id>/summary.tsv` are below the selected
output directory.

Camera overlays use the motion-aware uploader image
`run-all-segments-uploader:camera-sync-v1`. Existing clones can select it with
`RUN_ALL_SEGMENTS_IMAGE=run-all-segments-uploader:camera-sync-v1 ./run_all.sh`.
Maintainers rebuild **only this image** with `./build_uploader_image.sh`; normal
users do not build anything. Existing remote samples need an explicit in-place
camera-geometry repair; rerunning SLAM/BEVFusion/tracking is unnecessary.
