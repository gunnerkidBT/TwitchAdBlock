# Sourced by the other scripts: how to run pymobiledevice3 on this machine.
# Windows pip --user installs don't put it on PATH; python -m always works.
if command -v pymobiledevice3 >/dev/null 2>&1; then PMD=(pymobiledevice3)
elif command -v python >/dev/null 2>&1; then PMD=(python -m pymobiledevice3)
else PMD=(python3 -m pymobiledevice3); fi
"${PMD[@]}" version >/dev/null 2>&1 || { echo "error: pymobiledevice3 not installed (pip install --user pymobiledevice3)" >&2; exit 1; }
export PYTHONIOENCODING=utf-8
# Python block-buffers stdout into a pipe: without this the last ~8 KB of
# lines sit unwritten until more arrive, so a run looks cut short.
export PYTHONUNBUFFERED=1
