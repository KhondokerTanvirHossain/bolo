# Shared settings for scripts that reach the server (the GCP VM eliooo-sg-01). Source it; don't run it.
# The VM's IP isn't reserved: if it changes, update it here, and its host key in ~/.ssh/known_hosts (docs/RUNBOOK.md).
BOX_HOST="${BOX_HOST:-tanvirhossain@35.187.237.116}"
BOX_KEY="${BOX_KEY:-$HOME/.ssh/google_compute_engine}"
BOLO_URL="${BOLO_URL:-https://bolo.eliooo.org}"
box() { ssh -o BatchMode=yes -o ConnectTimeout=15 -i "$BOX_KEY" "$BOX_HOST" "$@"; }
