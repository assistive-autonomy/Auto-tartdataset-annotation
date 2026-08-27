# Automatic TartanDataset annotation

Prerequisite: your account has Docker access, the shared images are installed,
and the input MCAPs are readable below `/mnt/data`.

## One-time setup

```bash
git clone git@github.com:assistive-autonomy/Auto-tartdataset-annotation.git
cd Auto-tartdataset-annotation
./setup.sh
```

The setup asks for the Segments.ai organization, dataset, output directory, and
API key. The key is stored at `$HOME/segments_ai_api_key` with mode `600`.
It opens `bags_lists.txt`; replace only the example MCAP lines.

## Check and run

```bash
./run_all.sh --check

session="annotation_$(id -un)_$(date -u +%Y%m%dT%H%M%SZ)"
tmux new-session -d -s "$session" -c "$PWD"
tmux send-keys -t "$session":0.0 './run_all.sh; rc=$?; echo "Pipeline finished with exit code: $rc"; exec bash' C-m
tmux attach -t "$session"
```

Detach with `Ctrl+B`, then `D`. After reconnecting:

```bash
tmux ls
tmux attach -t SESSION_NAME
```

Results and `run_all_logs/<run-id>/summary.tsv` are below the configured output
directory. A failed bag is logged and the next bag continues.
