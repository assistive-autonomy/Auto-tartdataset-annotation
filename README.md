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

The five runtime images each use one stable `:local` tag shared by both pipelines.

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

The shared FAST_LIO image supports moving-start initialization. The uploader
`run-all-segments-uploader:local` rejects trajectories that strongly
disagree with recorded IMU motion. Normal users do not build anything.

When replacing results from the old moving-start SLAM, use a **new output
directory and dataset**. Old bags contain the incorrect trajectory; an upload
or camera-only repair cannot correct them. Existing remote data is not deleted.

Maintainer-only uploader/tracker patch builds produce `:candidate` images for
validation; they do not replace the shared stable `:local` images automatically.
