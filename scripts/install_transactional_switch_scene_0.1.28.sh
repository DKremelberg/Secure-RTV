#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE_PACKAGE="$ROOT/secure_rtv"
GUI_PACKAGE="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv"
BACKEND_PACKAGE="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv"
GUI_PY="$ROOT/.venv-gui/bin/python"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
STAMP="$(date +%Y%m%d-%H%M%S)"
CHECKPOINT="$ROOT/.build-cache/known-good-before-switch-scene-$STAMP"
WORK="$ROOT/.build-cache/switch-scene-candidate-$STAMP"
CANDIDATE_PARENT="$WORK/package"
CANDIDATE_PACKAGE="$CANDIDATE_PARENT/secure_rtv"
ROLLBACK_ARMED=0
INSTALL_COMMITTED=0

fail() {
  printf 'Secure RTV transactional Switch Scene update failed: %s\n' "$*" >&2
  exit 1
}

declare -a RELATIVE_FILES=(
  "app.py"
  "worker.py"
  "backend_krea.py"
)

declare -a PACKAGES=(
  "$SOURCE_PACKAGE"
  "$GUI_PACKAGE"
  "$BACKEND_PACKAGE"
)

declare -a TARGETS=()
declare -a BACKUP_NAMES=()
for package_index in "${!PACKAGES[@]}"; do
  package="${PACKAGES[$package_index]}"
  case "$package_index" in
    0) label="source" ;;
    1) label="gui" ;;
    2) label="backend" ;;
    *) fail "internal package-index error" ;;
  esac
  for relative in "${RELATIVE_FILES[@]}"; do
    TARGETS+=("$package/$relative")
    BACKUP_NAMES+=("$label-$relative")
  done
done

atomic_copy() {
  local source="$1"
  local destination="$2"
  /usr/bin/python3 - "$source" "$destination" <<'PY'
from __future__ import annotations

import os
from pathlib import Path
import shutil
import stat
import sys

source = Path(sys.argv[1])
destination = Path(sys.argv[2])
if not source.is_file() or source.is_symlink():
    raise SystemExit(f"unsafe source file: {source}")
if not destination.is_file() or destination.is_symlink():
    raise SystemExit(f"unsafe destination file: {destination}")

mode = stat.S_IMODE(destination.stat().st_mode)
temporary = destination.with_name(
    f".{destination.name}.secure-rtv-new-{os.getpid()}"
)
try:
    with source.open("rb") as input_stream, temporary.open("xb") as output_stream:
        shutil.copyfileobj(input_stream, output_stream, length=1024 * 1024)
        output_stream.flush()
        os.fsync(output_stream.fileno())
    os.chmod(temporary, mode)
    os.replace(temporary, destination)
    directory_fd = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    try:
        temporary.unlink()
    except FileNotFoundError:
        pass
PY
}

restore_checkpoint() {
  printf '\n==> Restoring the previous known-good Secure RTV files\n' >&2
  local index
  for index in "${!TARGETS[@]}"; do
    atomic_copy "$CHECKPOINT/${BACKUP_NAMES[$index]}" "${TARGETS[$index]}"
    printf 'RESTORE  %s\n' "${TARGETS[$index]}" >&2
  done
  printf 'Known-good restoration completed from:\n  %s\n' "$CHECKPOINT" >&2
}

on_exit() {
  local code=$?
  if (( code != 0 && ROLLBACK_ARMED == 1 && INSTALL_COMMITTED == 0 )); then
    set +e
    restore_checkpoint
    local rollback_code=$?
    set -e
    if (( rollback_code != 0 )); then
      printf '\nAUTOMATIC ROLLBACK ALSO FAILED.\n' >&2
      printf 'Preserve this checkpoint and do not make further changes:\n  %s\n' "$CHECKPOINT" >&2
    else
      printf '\nThe Switch Scene update failed, so the previous working files were restored automatically.\n' >&2
    fi
  fi
  exit "$code"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '\n==> Confirming Secure RTV is closed\n'
RUNNING="$({ ps -eo pid=,args= | awk -v root="$ROOT" '
  index($0, root) && ($0 ~ /secure_rtv[.]app/ || $0 ~ /secure_rtv[.]worker/) { print }
'; } )"
if [[ -n "$RUNNING" ]]; then
  printf '%s\n' "$RUNNING" >&2
  fail "close Secure RTV before applying this update"
fi

printf '\n==> Validating the current continuous-mode installation\n'
[[ -x "$GUI_PY" ]] || fail "GUI interpreter is missing: $GUI_PY"
[[ -x "$BACKEND_PY" ]] || fail "backend interpreter is missing: $BACKEND_PY"
[[ -x "$ROOT/scripts/verify_sandbox.sh" ]] || fail "sandbox verifier is missing"

for target in "${TARGETS[@]}"; do
  [[ -f "$target" && ! -L "$target" ]] ||
    fail "required regular file is missing or is a symlink: $target"
  [[ -r "$target" && -w "$target" ]] ||
    fail "required file is not readable and writable: $target"
done

for relative in "${RELATIVE_FILES[@]}"; do
  source_hash="$(sha256sum "$SOURCE_PACKAGE/$relative" | awk '{print $1}')"
  gui_hash="$(sha256sum "$GUI_PACKAGE/$relative" | awk '{print $1}')"
  backend_hash="$(sha256sum "$BACKEND_PACKAGE/$relative" | awk '{print $1}')"
  [[ "$source_hash" == "$gui_hash" && "$source_hash" == "$backend_hash" ]] ||
    fail "the three $relative copies are not synchronized; no changes were made"
done

for token in \
  'Continuous mode: automatic temporal refresh is disabled to avoid' \
  'Queued live prompt transition in continuous mode for %d blocks' \
  'def update_prompt(self, prompt: str, interpolation_blocks: int) -> None:'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/backend_krea.py" ||
    fail "backend_krea.py is not the expected continuous-mode version: $token"
done

for token in \
  'if kind == "prompt":' \
  'backend.update_prompt(' \
  '"type": "prompt_applied"'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/worker.py" ||
    fail "worker.py is missing the expected live-prompt path: $token"
done

if grep -Fq 'def switch_scene(self, prompt: str) -> None:' "$SOURCE_PACKAGE/backend_krea.py" ||
   grep -Fq 'if kind == "switch_scene":' "$SOURCE_PACKAGE/worker.py" ||
   grep -Fq 'Switch Scene Now' "$SOURCE_PACKAGE/app.py"; then
  fail "the Switch Scene update appears to be already installed; no changes were made"
fi

"$ROOT/scripts/verify_sandbox.sh"

printf '\n==> Creating a named known-good checkpoint\n'
mkdir -p "$CHECKPOINT"
for index in "${!TARGETS[@]}"; do
  cp --preserve=mode,timestamps \
    "${TARGETS[$index]}" \
    "$CHECKPOINT/${BACKUP_NAMES[$index]}"
done
(
  cd "$CHECKPOINT"
  sha256sum "${BACKUP_NAMES[@]}" > SHA256SUMS
  sha256sum --check SHA256SUMS
)

cat > "$CHECKPOINT/restore-known-good.sh" <<EOF2
#!/usr/bin/env bash
set -Eeuo pipefail

CHECKPOINT="$CHECKPOINT"

declare -a SOURCES=(
$(for name in "${BACKUP_NAMES[@]}"; do printf '  "$CHECKPOINT/%s"\n' "$name"; done)
)

declare -a DESTINATIONS=(
$(for target in "${TARGETS[@]}"; do printf '  "%s"\n' "$target"; done)
)

cd "\$CHECKPOINT"
sha256sum --check SHA256SUMS

for index in "\${!SOURCES[@]}"; do
  /usr/bin/python3 - "\${SOURCES[\$index]}" "\${DESTINATIONS[\$index]}" <<'PY'
from pathlib import Path
import os
import shutil
import stat
import sys

source = Path(sys.argv[1])
destination = Path(sys.argv[2])
if not source.is_file() or source.is_symlink():
    raise SystemExit(f"unsafe checkpoint source: {source}")
if not destination.is_file() or destination.is_symlink():
    raise SystemExit(f"unsafe restore destination: {destination}")
mode = stat.S_IMODE(destination.stat().st_mode)
temporary = destination.with_name(f".{destination.name}.restore-{os.getpid()}")
try:
    with source.open("rb") as src, temporary.open("xb") as dst:
        shutil.copyfileobj(src, dst, length=1024 * 1024)
        dst.flush()
        os.fsync(dst.fileno())
    os.chmod(temporary, mode)
    os.replace(temporary, destination)
finally:
    try:
        temporary.unlink()
    except FileNotFoundError:
        pass
PY
  printf 'RESTORE  %s\n' "\${DESTINATIONS[\$index]}"
done

printf '\nKnown-good Secure RTV files restored.\n'
EOF2
chmod 700 "$CHECKPOINT/restore-known-good.sh"
printf 'Known-good checkpoint:\n  %s\n' "$CHECKPOINT"
printf 'Manual one-command restoration:\n  %s\n' "$CHECKPOINT/restore-known-good.sh"

printf '\n==> Building the complete candidate package away from the live installation\n'
mkdir -p "$CANDIDATE_PACKAGE"
# app.py imports package-level version data and additional secure_rtv modules.
# Copy the complete current source package into the temporary candidate, then
# patch only app.py, worker.py, and backend_krea.py inside that isolated copy.
cp -a "$SOURCE_PACKAGE/." "$CANDIDATE_PACKAGE/"
for relative in "${RELATIVE_FILES[@]}" "__init__.py"; do
  [[ -f "$CANDIDATE_PACKAGE/$relative" && ! -L "$CANDIDATE_PACKAGE/$relative" ]] ||
    fail "candidate package copy is missing a required regular file: $relative"
done

printf '\n==> Adding the fresh text-to-video scene switch to the candidate backend\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
from __future__ import annotations

import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
tree = ast.parse(text, filename=str(path))

classes = [node for node in tree.body if isinstance(node, ast.ClassDef)]
backend_class = next(
    (
        node
        for node in classes
        if any(
            isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef))
            and item.name == "update_prompt"
            for item in node.body
        )
        and any(
            isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef))
            and item.name == "_new_session"
            for item in node.body
        )
    ),
    None,
)
if backend_class is None:
    raise SystemExit("could not identify the Krea backend class")
if any(
    isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef))
    and item.name == "switch_scene"
    for item in backend_class.body
):
    raise SystemExit("candidate backend already contains switch_scene")

update_method = next(
    item
    for item in backend_class.body
    if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef))
    and item.name == "update_prompt"
)
lines = text.splitlines(keepends=True)
insert_at = update_method.end_lineno
method = '''
    def switch_scene(self, prompt: str) -> None:
        """Start a fresh text-to-video scene while keeping the outer run alive."""
        clean_prompt = prompt.strip()
        if not clean_prompt:
            raise ValueError("scene prompt cannot be empty")
        if self._models is None or self._module is None or self._config is None:
            raise RuntimeError("backend has not been loaded")

        self._current_prompt = clean_prompt
        old_session = self._session
        if old_session is not None:
            old_session.dispose()
        self._session = None
        del old_session
        gc.collect()

        # This is an intentional scene cut, not a drift-prevention refresh.
        # Keep the overall generation/recording counters and remaining duration,
        # but remove all visual conditioning from the previous scene.
        self._latest_frame = None
        self._frames_since_refresh = 0
        self._frames_since_anchor_reset = 0
        self._prompt_transition_blocks_remaining = 0
        self._identity_anchor = None
        self._identity_anchor_source = None
        self._new_session(None)
        self._finished = False
        log.info("Started a fresh text-to-video scene from the new prompt")
'''
lines[insert_at:insert_at] = [method]
path.write_text("".join(lines), encoding="utf-8")
PY

printf '\n==> Adding the Switch Scene command to the candidate worker\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/worker.py" <<'PY'
from __future__ import annotations

import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
tree = ast.parse(text, filename=str(path))


def is_prompt_test(test: ast.AST) -> bool:
    if not isinstance(test, ast.Compare) or len(test.ops) != 1:
        return False
    if not isinstance(test.ops[0], ast.Eq) or len(test.comparators) != 1:
        return False
    left = test.left
    right = test.comparators[0]
    return (
        isinstance(left, ast.Name)
        and left.id == "kind"
        and isinstance(right, ast.Constant)
        and right.value == "prompt"
    ) or (
        isinstance(right, ast.Name)
        and right.id == "kind"
        and isinstance(left, ast.Constant)
        and left.value == "prompt"
    )

prompt_nodes = []
for node in ast.walk(tree):
    if isinstance(node, ast.If) and is_prompt_test(node.test):
        segment = ast.get_source_segment(text, node) or ""
        if "backend.update_prompt" in segment and "prompt_applied" in segment:
            prompt_nodes.append(node)
if len(prompt_nodes) != 1:
    raise SystemExit(
        "expected exactly one active live-prompt worker branch, "
        f"found {len(prompt_nodes)}"
    )
prompt_node = prompt_nodes[0]
line = text.splitlines()[prompt_node.lineno - 1]
indent = line[: len(line) - len(line.lstrip())]
body_indent = indent + "    "
lines = text.splitlines(keepends=True)
insert_at = prompt_node.end_lineno

branch_lines = [
    f'{indent}if kind == "switch_scene":\n',
    f'{body_indent}prompt = prompt_text(\n',
    f'{body_indent}    message.header.get("prompt", "")\n',
    f'{body_indent})\n',
    f'{body_indent}if not active:\n',
    f'{body_indent}    writer.send(\n',
    f'{body_indent}        {{\n',
    f'{body_indent}            "type": "error",\n',
    f'{body_indent}            "message": (\n',
    f'{body_indent}                "Switch Scene Now requires an active generation"\n',
    f'{body_indent}            ),\n',
    f'{body_indent}        }}\n',
    f'{body_indent}    )\n',
    f'{body_indent}else:\n',
    f'{body_indent}    writer.send(\n',
    f'{body_indent}        {{\n',
    f'{body_indent}            "type": "status",\n',
    f'{body_indent}            "state": "generating",\n',
    f'{body_indent}            "message": "Starting new scene...",\n',
    f'{body_indent}        }}\n',
    f'{body_indent}    )\n',
    f'{body_indent}    current_prompt = prompt\n',
    f'{body_indent}    event = {{\n',
    f'{body_indent}        "event": "scene_switch",\n',
    f'{body_indent}        "frame": total_frame_count,\n',
    f'{body_indent}        "video_seconds": (\n',
    f'{body_indent}            total_frame_count / active_fps\n',
    f'{body_indent}        ),\n',
    f'{body_indent}        "wall_seconds": (\n',
    f'{body_indent}            time.monotonic() - generation_started\n',
    f'{body_indent}        ),\n',
    f'{body_indent}        "blend_blocks": 0,\n',
    f'{body_indent}        "prompt": prompt,\n',
    f'{body_indent}    }}\n',
    f'{body_indent}    if len(prompt_history) < 8:\n',
    f'{body_indent}        prompt_history.append(event)\n',
    f'{body_indent}    else:\n',
    f'{body_indent}        prompt_history_truncated = True\n',
    f'{body_indent}        prompt_history[-1] = event\n',
    f'{body_indent}    backend.switch_scene(prompt)\n',
    f'{body_indent}    refresh_recorder_metadata()\n',
    f'{body_indent}    writer.send(\n',
    f'{body_indent}        {{\n',
    f'{body_indent}            "type": "status",\n',
    f'{body_indent}            "state": "generating",\n',
    f'{body_indent}            "message": "New scene started",\n',
    f'{body_indent}        }}\n',
    f'{body_indent}    )\n',
]
lines[insert_at:insert_at] = branch_lines
path.write_text("".join(lines), encoding="utf-8")
PY

printf '\n==> Adding separate Apply Prompt and Switch Scene controls to the candidate GUI\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/app.py" <<'PY'
from __future__ import annotations

import ast
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
tree = ast.parse(text, filename=str(path))
lines = text.splitlines(keepends=True)


def is_self_attr(node: ast.AST, name: str | None = None) -> bool:
    return (
        isinstance(node, ast.Attribute)
        and isinstance(node.value, ast.Name)
        and node.value.id == "self"
        and (name is None or node.attr == name)
    )

# Locate the button whose visible label contains both Apply and Prompt.
button_matches: list[tuple[ast.AST, str]] = []
for node in ast.walk(tree):
    target = None
    value = None
    if isinstance(node, ast.Assign) and len(node.targets) == 1:
        target = node.targets[0]
        value = node.value
    elif isinstance(node, ast.AnnAssign):
        target = node.target
        value = node.value
    if not is_self_attr(target) or not isinstance(value, ast.Call):
        continue
    func_name = ""
    if isinstance(value.func, ast.Name):
        func_name = value.func.id
    elif isinstance(value.func, ast.Attribute):
        func_name = value.func.attr
    if func_name != "QPushButton" or not value.args:
        continue
    label = value.args[0]
    if (
        isinstance(label, ast.Constant)
        and isinstance(label.value, str)
        and "apply" in label.value.casefold()
        and "prompt" in label.value.casefold()
    ):
        button_matches.append((node, target.attr))
if len(button_matches) != 1:
    raise SystemExit(
        "expected exactly one Apply Prompt button assignment, "
        f"found {len(button_matches)}"
    )
button_node, button_attr = button_matches[0]

# Find the method connected to that button.
handler_names: list[str] = []
for node in ast.walk(tree):
    if not isinstance(node, ast.Call) or not isinstance(node.func, ast.Attribute):
        continue
    if node.func.attr != "connect" or not node.args:
        continue
    clicked = node.func.value
    if not (
        isinstance(clicked, ast.Attribute)
        and clicked.attr == "clicked"
        and is_self_attr(clicked.value, button_attr)
    ):
        continue
    callback = node.args[0]
    if is_self_attr(callback):
        handler_names.append(callback.attr)
handler_names = sorted(set(handler_names))
if len(handler_names) != 1:
    raise SystemExit(
        "expected exactly one Apply Prompt click handler, "
        f"found {handler_names}"
    )
handler_name = handler_names[0]

classes = [node for node in tree.body if isinstance(node, ast.ClassDef)]
window_class = next(
    (
        node
        for node in classes
        if any(
            isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef))
            and item.name == handler_name
            for item in node.body
        )
    ),
    None,
)
if window_class is None:
    raise SystemExit("could not identify the GUI window class")
handler = next(
    item
    for item in window_class.body
    if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef))
    and item.name == handler_name
)
handler_text = "".join(lines[handler.lineno - 1 : handler.end_lineno])
if not re.search(
    r'(["\'])type\1\s*:\s*(["\'])prompt\2',
    handler_text,
):
    raise SystemExit(
        "Apply Prompt handler does not send a type=prompt message"
    )

# Find where the Apply Prompt button is inserted into its layout/form.
layout_statements: list[tuple[ast.Expr, ast.Call]] = []
for node in ast.walk(tree):
    if not isinstance(node, ast.Expr) or not isinstance(node.value, ast.Call):
        continue
    call = node.value
    if not isinstance(call.func, ast.Attribute) or call.func.attr not in {
        "addWidget",
        "addRow",
    }:
        continue
    if any(is_self_attr(argument, button_attr) for argument in call.args):
        layout_statements.append((node, call))
if len(layout_statements) != 1:
    raise SystemExit(
        "expected exactly one layout insertion for Apply Prompt, "
        f"found {len(layout_statements)}"
    )
layout_statement, layout_call = layout_statements[0]
layout_source = "".join(
    lines[layout_statement.lineno - 1 : layout_statement.end_lineno]
)
layout_copy = layout_source.replace(
    f"self.{button_attr}", "self.scene_switch_button"
)
if layout_copy == layout_source:
    raise SystemExit("could not clone the Apply Prompt layout insertion")
indent = re.match(r"\s*", lines[layout_statement.lineno - 1]).group(0)
button_block = (
    f'{indent}self.scene_switch_button = QPushButton("Switch Scene Now")\n'
    f'{indent}self.scene_switch_button.setToolTip(\n'
    f'{indent}    "Start a fresh text-to-video scene from the current prompt "\n'
    f'{indent}    "without closing the preview or recording."\n'
    f'{indent})\n'
    f'{indent}self.scene_switch_button.clicked.connect(\n'
    f'{indent}    self._switch_scene_now\n'
    f'{indent})\n'
    + layout_copy
)

# Clone the known-working Apply Prompt method, but send switch_scene and use
# an immediate scene-start status instead of claiming a gradual transition.
method_copy = handler_text
method_copy = re.sub(
    rf"(\bdef\s+){re.escape(handler_name)}\b",
    r"\1_switch_scene_now",
    method_copy,
    count=1,
)
method_copy, type_replacements = re.subn(
    r'(["\'])type\1\s*:\s*(["\'])prompt\2',
    r'\1type\1: \2switch_scene\2',
    method_copy,
    count=1,
)
if type_replacements != 1:
    raise SystemExit("could not convert the cloned method to switch_scene")
method_copy = re.sub(
    r"Prompt transition queued",
    "Starting new scene...",
    method_copy,
    flags=re.IGNORECASE,
)

# A gradual-prompt handler may intentionally suppress re-sending the same
# prompt. Switch Scene must not inherit that suppression: the user may first
# try Apply Prompt and then deliberately request a hard scene cut with the
# exact same text. Remove only early-return guards that compare the prompt to
# a previously/currently sent prompt; retain empty-prompt and not-generating
# safety checks.
import textwrap
_dedented = textwrap.dedent(method_copy)
_dedented_tree = ast.parse(_dedented)
_dedented_lines = _dedented.splitlines(keepends=True)
_removals: list[tuple[int, int]] = []
for _node in ast.walk(_dedented_tree):
    if not isinstance(_node, ast.If):
        continue
    if not any(isinstance(item, ast.Return) for item in ast.walk(_node)):
        continue
    _test = ast.get_source_segment(_dedented, _node.test) or ""
    _lower = _test.casefold()
    if "prompt" in _lower and any(
        marker in _lower
        for marker in ("last", "current", "sent", "applied")
    ):
        _removals.append((_node.lineno - 1, _node.end_lineno))
for _start, _end in sorted(_removals, reverse=True):
    del _dedented_lines[_start:_end]
_method_indent = re.match(r"\s*", method_copy).group(0)
method_copy = textwrap.indent("".join(_dedented_lines), _method_indent)

method_lines = method_copy.splitlines(keepends=True)
if not method_lines:
    raise SystemExit("empty cloned scene-switch method")
method_indent = re.match(r"\s*", method_lines[0]).group(0)
body_indent = method_indent + "    "
method_lines.insert(1, f"{body_indent}self.prompt_timer.stop()\n")
method_copy = "".join(method_lines)

# Prevent a pending debounce timer from sending a duplicate gradual prompt when
# the user explicitly clicks Apply Prompt Now.
original_handler_lines = lines[handler.lineno - 1 : handler.end_lineno]
if not any("self.prompt_timer.stop()" in line for line in original_handler_lines):
    original_handler_lines.insert(1, f"{body_indent}self.prompt_timer.stop()\n")
    lines[handler.lineno - 1 : handler.end_lineno] = original_handler_lines
    handler_delta = 1
else:
    handler_delta = 0

# Apply insertions from bottom to top after accounting for the handler edit.
layout_insert_index = layout_statement.end_lineno
if handler.lineno <= layout_insert_index:
    layout_insert_index += handler_delta
method_insert_index = handler.end_lineno + handler_delta

insertions = [
    (layout_insert_index, button_block),
    (method_insert_index, "\n" + method_copy),
]
for index, payload in sorted(insertions, key=lambda item: item[0], reverse=True):
    lines[index:index] = [payload]

candidate = "".join(lines)

# Mirror the Apply Prompt button's enabled state wherever the current GUI
# updates it. The method itself still refuses invalid/no-generation actions.
post_tree = ast.parse(candidate, filename=str(path))
post_lines = candidate.splitlines(keepends=True)
enable_nodes: list[ast.Expr] = []
for node in ast.walk(post_tree):
    if not isinstance(node, ast.Expr) or not isinstance(node.value, ast.Call):
        continue
    call = node.value
    if not isinstance(call.func, ast.Attribute) or call.func.attr != "setEnabled":
        continue
    if is_self_attr(call.func.value, button_attr):
        enable_nodes.append(node)
for node in sorted(enable_nodes, key=lambda item: item.end_lineno, reverse=True):
    source = "".join(post_lines[node.lineno - 1 : node.end_lineno])
    copy = source.replace(
        f"self.{button_attr}", "self.scene_switch_button"
    )
    post_lines[node.end_lineno:node.end_lineno] = [copy]

path.write_text("".join(post_lines), encoding="utf-8")
PY

printf '\n==> Running static and behavioral tests against the temporary candidate\n'
/usr/bin/python3 - \
  "$CANDIDATE_PACKAGE/app.py" \
  "$CANDIDATE_PACKAGE/worker.py" \
  "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
import ast
from pathlib import Path
import sys

for raw in sys.argv[1:]:
    path = Path(raw)
    ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    print("PASS syntax:", path)

app_text = Path(sys.argv[1]).read_text(encoding="utf-8")
worker_text = Path(sys.argv[2]).read_text(encoding="utf-8")
backend_text = Path(sys.argv[3]).read_text(encoding="utf-8")
for token in (
    'QPushButton("Switch Scene Now")',
    "def _switch_scene_now(self)",
    '"type": "switch_scene"',
    "self.prompt_timer.stop()",
):
    if token not in app_text:
        raise SystemExit(f"candidate app is missing: {token}")
for token in (
    'if kind == "switch_scene":',
    "backend.switch_scene(prompt)",
    '"message": "New scene started"',
    '"event": "scene_switch"',
):
    if token not in worker_text:
        raise SystemExit(f"candidate worker is missing: {token}")
for token in (
    "def switch_scene(self, prompt: str) -> None:",
    "self._new_session(None)",
    "Started a fresh text-to-video scene from the new prompt",
):
    if token not in backend_text:
        raise SystemExit(f"candidate backend is missing: {token}")
print("PASS candidate Switch Scene markers")
PY

SRTV_INSTALL_JSON="$ROOT/install.json" \
QT_QPA_PLATFORM=offscreen \
"$GUI_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from pathlib import Path
import sys

candidate_parent = Path(sys.argv[1])
sys.path.insert(0, str(candidate_parent))

from secure_rtv.app import MainWindow

assert hasattr(MainWindow, "_switch_scene_now")
print("PASS candidate GUI imports and exposes _switch_scene_now")
PY

"$BACKEND_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from pathlib import Path
from types import SimpleNamespace
import sys

candidate_parent = Path(sys.argv[1])
sys.path.insert(0, str(candidate_parent))

from PIL import Image
from secure_rtv.backend_krea import KreaBackend

backend = KreaBackend(
    Path("/nonexistent/backend"),
    Path("/nonexistent/models"),
    Path("/nonexistent/config"),
    lambda frame: None,
)
backend._module = object()
backend._models = object()
backend._config = object()
backend._current_prompt = "old scene"
backend._blocks_generated = 9
backend._total_blocks = 100
backend._finished = False
backend._latest_frame = object()
backend._frames_since_refresh = 12
backend._frames_since_anchor_reset = 7
backend._prompt_transition_blocks_remaining = 5
backend._identity_anchor = Image.new("RGB", (832, 480))
backend._identity_anchor_source = "old_anchor"
disposed = []
backend._session = SimpleNamespace(dispose=lambda: disposed.append(True))
started = []
backend._new_session = lambda anchor: started.append(anchor)

backend.switch_scene("new outdoor swimming scene")
assert disposed == [True]
assert started == [None]
assert backend._current_prompt == "new outdoor swimming scene"
assert backend._blocks_generated == 9
assert backend._total_blocks == 100
assert backend._latest_frame is None
assert backend._identity_anchor is None
assert backend._prompt_transition_blocks_remaining == 0
assert backend._finished is False
print("PASS fresh scene cut preserves run duration counters")
print("PASS fresh scene cut removes previous visual conditioning")
PY

printf '\n==> Confirming live files remained unchanged during candidate testing\n'
for relative in "${RELATIVE_FILES[@]}"; do
  source_hash="$(sha256sum "$SOURCE_PACKAGE/$relative" | awk '{print $1}')"
  gui_hash="$(sha256sum "$GUI_PACKAGE/$relative" | awk '{print $1}')"
  backend_hash="$(sha256sum "$BACKEND_PACKAGE/$relative" | awk '{print $1}')"
  [[ "$source_hash" == "$gui_hash" && "$source_hash" == "$backend_hash" ]] ||
    fail "live $relative copies changed during candidate testing"
done

printf '\n==> Atomically installing the tested candidate\n'
ROLLBACK_ARMED=1
for package in "${PACKAGES[@]}"; do
  for relative in "${RELATIVE_FILES[@]}"; do
    atomic_copy "$CANDIDATE_PACKAGE/$relative" "$package/$relative"
  done
done

printf '\n==> Running post-install checks\n'
for relative in "${RELATIVE_FILES[@]}"; do
  source_hash="$(sha256sum "$SOURCE_PACKAGE/$relative" | awk '{print $1}')"
  gui_hash="$(sha256sum "$GUI_PACKAGE/$relative" | awk '{print $1}')"
  backend_hash="$(sha256sum "$BACKEND_PACKAGE/$relative" | awk '{print $1}')"
  [[ "$source_hash" == "$gui_hash" && "$source_hash" == "$backend_hash" ]] ||
    fail "installed $relative copies are not synchronized"
done

for token in \
  'QPushButton("Switch Scene Now")' \
  'def _switch_scene_now(self)' \
  '"type": "switch_scene"'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/app.py" ||
    fail "installed app is missing: $token"
done
for token in \
  'if kind == "switch_scene":' \
  'backend.switch_scene(prompt)' \
  '"message": "New scene started"'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/worker.py" ||
    fail "installed worker is missing: $token"
done
for token in \
  'def switch_scene(self, prompt: str) -> None:' \
  'self._new_session(None)' \
  'Continuous mode: automatic temporal refresh is disabled to avoid'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/backend_krea.py" ||
    fail "installed backend is missing: $token"
done

SRTV_INSTALL_JSON="$ROOT/install.json" \
QT_QPA_PLATFORM=offscreen \
"$GUI_PY" -B -I - <<'PY'
from secure_rtv.app import MainWindow
assert hasattr(MainWindow, "_switch_scene_now")
print("PASS installed GUI import")
PY

"$ROOT/scripts/verify_sandbox.sh"

INSTALL_COMMITTED=1
trap - EXIT INT TERM

cat <<EOF2

Secure RTV transactional Switch Scene update 0.1.28 PASSED.

Known-good checkpoint:
  $CHECKPOINT

One-command manual restoration:
  $CHECKPOINT/restore-known-good.sh

This update adds two separate prompt actions:

  Apply Prompt Now
    Gradually interpolates the prompt for modest changes such as expression,
    motion, camera direction, color, or nearby objects.

  Switch Scene Now
    Disposes only the active Krea generation session and starts a fresh
    text-to-video scene from the current prompt. The application window and
    active MP4 recording remain open, and automatic temporal refresh remains
    disabled.

The scene switch is recorded in the existing prompt-history MP4 metadata with
an event type of scene_switch. A visible cut is expected at the scene boundary.

Recommended launch:
  cd $ROOT
  SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh

Recommended test:
  1. Start with: Two little girls playing indoors.
  2. Replace the prompt with: Two little girls swimming outside in a pool.
  3. Click Switch Scene Now, not Apply Prompt Now.
  4. Confirm the status becomes: New scene started.
EOF2
