# Run_All portable workflow

`Run_All` processes and uploads each listed bag before continuing to the next:

```text
FAST_LIO -> sensor association -> BEVFusion -> tracking -> Segments.ai
```

The portable runtime does not mount or modify anyone's source checkout. It uses
five shared Docker images:

- `run-all-orchestrator:local`
- `run-all-fast-lio:local`
- `run-all-offline-adas-ros-jazzy:local`
- `run-all-bevfusion-a100:local`
- `run-all-segments-uploader:local`

## One-time maintainer setup

On the EIDF A100 VM, build the image set once from the validated working tree:

```bash
cd /path/to/Auto-tartdataset-annotation/Run_All
./build_images.sh
```

This copies only an explicit allowlist into temporary build contexts. It does
not reset or edit a repository, include local YAML/env/API keys, or regenerate
TensorRT plans. The existing A100 plans are copied into a small derivative
runtime image. All users of the same Docker daemon can reuse these images.

## Run as any Docker-group user

Copy this `Run_All` folder to a shared location, then each user needs only:

1. Edit `bags_lists.txt` and its `output_root`.
2. Edit `segments_upload.yaml` for their organization/dataset.
3. Create their own key file:

```bash
printf '%s\n' 'THE_USERS_SEGMENTS_KEY' > "$HOME/segments_ai_api_key"
chmod 600 "$HOME/segments_ai_api_key"
```

4. Confirm local access without processing or network writes:

```bash
./run_all.sh --check
```

5. Run, preferably in tmux:

```bash
tmux new-session -d -s run_all -c "$PWD"
tmux send-keys -t run_all:0.0 './run_all.sh; rc=$?; echo "Run_All finished: $rc"' C-m
tmux attach -t run_all
```

Detach with `Ctrl+B`, release, then `D`. A failed bag is recorded and later
bags are still attempted. Logs and `summary.tsv` are written below
`<output_root>/run_all_logs/<run-id>/`.

Use a non-default key location with:

```bash
SEGMENTS_AI_API_KEY_FILE=/secure/path/my_key ./run_all.sh
```

Images are never built during a normal run. `./run_all.sh --rebuild` is only
for a maintainer who still has the four source checkouts; it rebuilds the image
set once and then starts the batch. It never rebuilds TensorRT engines.

## Required host access

The launcher mounts only:

- this folder's `bags_lists.txt` and `segments_upload.yaml`, read-only;
- the current user's mode-600 API key, read-only;
- `/mnt/data`, at the identical path, for input/output/cache;
- `/var/run/docker.sock`, so the orchestrator can start the four worker images.

Every input and `output_root` must be below `/mnt/data`. Docker-group membership
does not grant ordinary filesystem permissions: the user must be able to read
the inputs and create files in `output_root`. Use a shared project group and a
setgid, group-writable output directory when several users share results.

Copying this folder to another path on the same VM is enough after the one-time
build. Copying it to another VM is not: transfer the five images with a registry
or `docker save`/`docker load` as well.
