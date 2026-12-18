#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
  python3 "$DIR/switch_model.py" --help
  exec python3 "$DIR/model_stack.py" --help
fi
case "${1:-}" in
  --dry-run|--list) exec python3 "$DIR/model_stack.py" "$@" ;;
esac
if ((EUID != 0)); then
  exec sudo -- "$DIR/switch-model.sh" "$@"
fi
case "${1:-}" in
  --serve|--ai2|--ai2-qwen4|--single) exec python3 "$DIR/model_stack.py" "$@" ;;
esac
exec python3 "$DIR/switch_model.py" "$@"
