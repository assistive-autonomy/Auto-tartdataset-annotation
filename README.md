# Run_All

Runs each listed MCAP through FAST_LIO, association, BEVFusion, tracking, and
Segments.ai upload. A failed bag is logged and the next bag continues.

## 1. Administrator: one time

Example user: `alex`.

```bash
sudo usermod -aG docker alex
sudo install -d -o alex -g "$(id -gn alex)" -m 0700 /mnt/data/run_all_outputs/alex
```

Alex must log out and back in once.

## 2. Alex: one time

```bash
cp -R /mnt/data/Run_All "$HOME/Run_All"
cd "$HOME/Run_All"
nano bags_lists.txt
nano segments_upload.yaml
```

List the input MCAPs in `bags_lists.txt` and set:

```yaml
output_root: "/mnt/data/run_all_outputs/alex"
```

In `segments_upload.yaml`, set the Segments.ai organization and dataset. The
launcher adds `_pre-labelled` to the dataset name.

Create Alex's private host key without placing it in shell history:

```bash
read -rsp "Segments.ai API key: " segments_key
echo
(umask 077; printf '%s\n' "$segments_key" > "$HOME/segments_ai_api_key")
unset segments_key
chmod 600 "$HOME/segments_ai_api_key"
```

The API key must be stored at `$HOME/segments_ai_api_key`.

## 3. Check and run

```bash
cd "$HOME/Run_All"
./run_all.sh --check

session="run_all_$(id -un)_$(date -u +%Y%m%dT%H%M%SZ)"
tmux new-session -d -s "$session" -c "$PWD"
tmux send-keys -t "$session":0.0 './run_all.sh; rc=$?; echo "Run_All finished with exit code: $rc"; exec bash' C-m
tmux attach -t "$session"
```

Detach with `Ctrl+B`, then `D`. After reconnecting:

```bash
tmux ls
tmux attach -t SESSION_NAME
```

Results and `run_all_logs/<run-id>/summary.tsv` are below `output_root`.
Normal runs reuse the shared images; do not use `--rebuild`.
