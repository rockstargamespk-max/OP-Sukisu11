#!/usr/bin/env bash
set -euo pipefail

: "${KSU_FOLDER:?KSU_FOLDER is required}"
: "${COMMON_KERNEL_FOLDER:?COMMON_KERNEL_FOLDER is required}"
: "${ANDROID_VER_LOCAL:?ANDROID_VER_LOCAL is required}"
: "${KERNEL_VER_LOCAL:?KERNEL_VER_LOCAL is required}"
# SELinux-hide is enabled for supported SukiSU layouts across the workflow. The implementation below validates required files/API before modifying the tree.
ensure_backup_sepolicy_api() {
  local root="$1"
  local header="$root/selinux/sepolicy.h"
  local rules="$root/selinux/rules.c"

  [[ -f "$header" ]] || return 0

  if ! grep -qE '^[[:space:]]*extern[[:space:]]+struct[[:space:]]+selinux_policy[[:space:]]*\*[[:space:]]*backup_sepolicy[[:space:]]*;' "$header"; then
    python3 - "$header" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text()
line = 'extern struct selinux_policy *backup_sepolicy;'
if line not in s:
    marker = 'struct selinux_policy *ksu_dup_sepolicy(struct selinux_policy *old_pol);'
    if marker in s:
        s = s.replace(marker, line + '\n\n' + marker, 1)
    else:
        s = s.replace('#endif', line + '\n\n#endif', 1)
    p.write_text(s)
PY
  fi

  if [[ -f "$rules" ]] && ! grep -qE '^[[:space:]]*struct[[:space:]]+selinux_policy[[:space:]]*\*[[:space:]]*backup_sepolicy[[:space:]]*;' "$rules"; then
    python3 - "$rules" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text()
line = 'struct selinux_policy *backup_sepolicy;'
if line not in s:
    marker = '#include "sepolicy.h"'
    if marker in s:
        s = s.replace(marker, marker + '\n\n' + line, 1)
    else:
        s = line + '\n' + s
    p.write_text(s)
PY
  fi

  grep -qE '^[[:space:]]*extern[[:space:]]+struct[[:space:]]+selinux_policy[[:space:]]*\*[[:space:]]*backup_sepolicy[[:space:]]*;' "$header"
  if [[ -f "$rules" ]]; then
    grep -qE '^[[:space:]]*struct[[:space:]]+selinux_policy[[:space:]]*\*[[:space:]]*backup_sepolicy[[:space:]]*;' "$rules"
  fi
}

patch_lsm_hook() {
  local target="$1"
  [[ -f "$target" ]] || return 0

  python3 - "$target" <<'PY'
from pathlib import Path
import re, sys
p = Path(sys.argv[1])
s = p.read_text()

helper = '''static bool ksu_lsm_hook_target_matches(void *current_origin, void *target)
{
    unsigned long start, current_addr;
    unsigned long size = 0, current_size = 0;
    char target_sym[KSYM_SYMBOL_LEN];
    char current_sym[KSYM_SYMBOL_LEN];
    char *p;

    if (!current_origin || !target)
        return false;

    if (current_origin == target)
        return true;

    start = (unsigned long)target;
    current_addr = (unsigned long)current_origin;

    /* First handle normal LTO/ICF aliases which remain inside the symbol. */
    if (kallsyms_lookup_size_offset(start, &size, NULL) && size &&
        current_addr >= start && current_addr < start + size)
        return true;

    /*
     * Some Android 14/6.1 KCFI+LTO builds register a separate local alias
     * (foo.llvm.<hash>) in the LSM hlist.  That alias can sit outside the
     * bare kallsyms symbol range, so compare normalized kallsyms names too.
     */
    if (!kallsyms_lookup(start, &size, NULL, NULL, target_sym))
        return false;
    if (!kallsyms_lookup(current_addr, &current_size, NULL, NULL, current_sym))
        return false;


    p = strstr(target_sym, ".llvm.");
    if (p) *p = '\\0';
    p = strstr(target_sym, ".constprop.");
    if (p) *p = '\\0';
    p = strstr(target_sym, ".isra.");
    if (p) *p = '\\0';
    p = strstr(target_sym, ".part.");
    if (p) *p = '\\0';
    p = strstr(target_sym, ".cfi_jt");
    if (p) *p = '\\0';

    p = strstr(current_sym, ".llvm.");
    if (p) *p = '\\0';
    p = strstr(current_sym, ".constprop.");
    if (p) *p = '\\0';
    p = strstr(current_sym, ".isra.");
    if (p) *p = '\\0';
    p = strstr(current_sym, ".part.");
    if (p) *p = '\\0';
    p = strstr(current_sym, ".cfi_jt");
    if (p) *p = '\\0';

    if (!strcmp(target_sym, current_sym)) {
        pr_info("lsm_hook: alias match %s -> %s\\n", target_sym, current_sym);
        return true;
    }

    return false;
}
'''

if 'ksu_lsm_hook_target_matches' not in s:
    m = re.search(r'\nint\s+ksu_lsm_hook\s*\(\s*struct\s+ksu_lsm_hook\s*\*hook\s*\)\s*\{', s)
    if not m:
        raise SystemExit(f'Cannot locate ksu_lsm_hook() in {p}; refusing unrelated changes')
    s = s[:m.start()] + '\n' + helper + s[m.start():]

pattern = r'if\s*\(\s*current_origin\s*==\s*target\s*\)\s*\{'
s2, n = re.subn(pattern, 'if (ksu_lsm_hook_target_matches(current_origin, target)) {', s)
if n:
    s = s2
elif 'ksu_lsm_hook_target_matches(current_origin, target)' not in s:
    raise SystemExit(f'Cannot locate SukiSU target comparison in {p}; refusing unrelated changes')

# Allow a deliberate no-target hook to replace the first provider in an LSM
# hook head. This is required for setprocattr on Android 14/6.1 LTO builds:
# the registered SELinux function can be an LTO clone whose address/name does
# not match the kallsyms symbol, even though SELinux is the first provider.
missing_target_guard = re.compile(
    r'(?ms)^\s*if\s*\(\s*!target_name\s*\)\s*\{.*?'
    r'goto\s+out_unlock\s*;\s*\}\s*'
)
s2, removed_guard = missing_target_guard.subn('', s, count=1)
if removed_guard:
    s = s2

resolver_call = re.compile(
    r'if\s*\(\s*!target\s*\)\s*\n?\s*'
    r'target\s*=\s*ksu_resolve_symbol_for_functable_hook\s*'
    r'\(\s*target_name\s*\)\s*;'
)
s2, resolver_count = resolver_call.subn(
    'if (!target && target_name)\n        target = ksu_resolve_symbol_for_functable_hook(target_name);',
    s, count=1)
if resolver_count:
    s = s2
elif 'if (!target && target_name)' not in s:
    raise SystemExit(f'Cannot make LSM symbol resolution optional in {p}')

# A targetless setprocattr hook must not fail merely because target is NULL.
# Keep the normal symbol-resolution failure for named hooks only.
s2, n = re.subn(r'if\s*\(\s*!target\s*\)\s*\{',
                 'if (target_name && !target) {', s, count=1)
if n:
    s = s2
elif 'if (target_name && !target)' not in s:
    raise SystemExit(f'Cannot make unresolved-target failure conditional in {p}')

# Restrict targetless matching to the requested hook head and its first
# registered entry, and require that entry to identify itself as SELinux.
loop_anchor = re.compile(r'for\s*\(;\s*head\s*<\s*head_end\s*;\s*head\+\+\)\s*\{')
s2, n = loop_anchor.subn(
    'for (; head < head_end; head++) {\n'
    '    if (!target_name && (unsigned long)head != heads_addr + hook->head_offset)\n'
    '        continue;', s, count=1)
if n:
    s = s2
elif 'if (!target_name && (unsigned long)head != heads_addr + hook->head_offset)' not in s:
    raise SystemExit(f'Cannot restrict targetless lookup to the requested LSM head in {p}')

match_anchor = re.compile(r'if\s*\(\s*ksu_lsm_hook_target_matches\(current_origin,\s*target\)\s*\)\s*\{')
s2, n = match_anchor.subn(
    'if ((!target_name && head->first &&\n'
    '     entry == hlist_entry(head->first, struct security_hook_list, list) &&\n'
    '     entry->lsm && !strcmp(entry->lsm, "selinux")) ||\n'
    '    (target_name && ksu_lsm_hook_target_matches(current_origin, target))) {', s, count=1)
if n:
    s = s2
elif 'entry->lsm && !strcmp(entry->lsm, "selinux")' not in s:
    raise SystemExit(f'Cannot add verified first-SELinux-entry matching in {p}')

if 'if (!target_name &&' not in s or 'entry->lsm && !strcmp(entry->lsm, "selinux")' not in s:
    raise SystemExit(f'LSM hook has no safe first-entry fallback for targetless hooks in {p}')

p.write_text(s)
PY
}

ensure_backup_sepolicy_api "$KSU_FOLDER/kernel"
ensure_backup_sepolicy_api "$COMMON_KERNEL_FOLDER/drivers/kernelsu"

# On some Android 16 / 6.12 trees, the SELinux-hide patch adds a call to
# security_context_to_sid_with_policy() in hooks.c but the matching policy-
# specific helper is not present in services.c. In my_setprocattr, the active
# policy is the current SELinux policy, so use the standard current-policy API
# only when the policy-specific implementation is genuinely absent.
repair_missing_policy_context_helper() {
  local root="$1"
  python3 - "$root" <<'PYPOLICY'
from pathlib import Path
import re, sys
root = Path(sys.argv[1])
hooks = root / "security/selinux/hooks.c"
services = root / "security/selinux/ss/services.c"
header = root / "security/selinux/include/security.h"
if not hooks.is_file() or not services.is_file():
    raise SystemExit(f"::error::SELinux policy helper check missing required source: {hooks} or {services}")
h = hooks.read_text()
s = services.read_text()
helper = "security_context_to_sid_with_policy"
body = re.search(r'(?m)^\s*(?:static\s+)?(?:int|void)\s+' + helper + r'\s*\([^;]*\)\s*\{', s)
if body:
    print("SELinux policy-specific context helper implementation exists; leaving hooks.c unchanged")
else:
    standard = "security_context_to_sid"
    header_text = header.read_text() if header.is_file() else ""
    if not re.search(r'\b' + standard + r'\s*\(', s + header_text):
        raise SystemExit(f"::error::Neither {helper} nor standard {standard} API was found; refusing to invent an implementation")

    # Convert only actual six-argument calls. The policy and default SID
    # arguments do not exist in the current-policy API (4 arguments).
    call_pattern = re.compile(r'\b' + helper + r'\s*\(([^()]*)\)')
    converted = [0]
    def split_args(raw):
        parts, begin, depth = [], 0, 0
        for i, ch in enumerate(raw):
            if ch == '(':
                depth += 1
            elif ch == ')':
                depth -= 1
            elif ch == ',' and depth == 0:
                parts.append(raw[begin:i].strip())
                begin = i + 1
        parts.append(raw[begin:].strip())
        return parts
    def replace_call(match):
        line_start = h.rfind('\n', 0, match.start()) + 1
        prefix = h[line_start:match.start()]
        # Leave prototypes/declarations untouched; only rewrite calls.
        if re.search(r'\b(?:extern|static)\s+(?:int|void)\s*$', prefix):
            return match.group(0)
        args = split_args(match.group(1))
        if len(args) != 6:
            return match.group(0)
        converted[0] += 1
        return standard + '(' + ', '.join((args[1], args[2], args[3], args[5])) + ')'
    h2 = call_pattern.sub(replace_call, h)

    # Repair a partially adapted call left by older versions of this script.
    # security_context_to_sid() in this tree takes (context, length, sid, gfp).
    bad_call = re.compile(r'\bsecurity_context_to_sid\s*\(\s*([^,()]+)\s*,\s*([^,()]+)\s*,\s*([^,()]+)\s*,\s*(?:SECSID_NULL|(?:0|SECINITSID_UNLABELED))\s*,\s*(GFP_[A-Z_]+)\s*\)')
    h2, repaired = bad_call.subn(r'security_context_to_sid(\1, \2, \3, \4)', h2)

    # Older regex-based versions could accidentally rename the helper's
    # extern prototype to the incompatible five-argument standard API.
    bad_proto = re.compile(r'(?ms)^[ \t]*extern[ \t]+int[ \t]+security_context_to_sid[ \t]*\([^;]*\b(?:default_sid|SECSID_NULL)\b[^;]*\);[ \t]*\n?')
    h2, removed_proto = bad_proto.subn('', h2)
    helper_proto = re.compile(r'(?ms)^[ \t]*extern[ \t]+int[ \t]+' + helper + r'[ \t]*\([^;]*\);[ \t]*\n?')
    h2, removed_helper_proto = helper_proto.subn('', h2)
    if converted[0] or repaired or removed_proto or removed_helper_proto:
        hooks.write_text(h2)
        print(f"Adapted {converted[0]} policy-specific call(s); repaired {repaired} stale call(s); removed {removed_proto} conflicting standard prototype(s) and {removed_helper_proto} obsolete helper prototype(s) in {hooks.relative_to(root)}")
    elif re.search(r'\b' + helper + r'\s*\([^;]*\)\s*(?!;)', h2):
        raise SystemExit(f"::error::Found an unadapted {helper} call in {hooks}")
    else:
        print("No policy-specific context helper call in hooks.c; nothing to adapt")
PYPOLICY
}

# The SUSFS enable patch is generated against a newer SukiSU revision than the
# pinned source. On the OP13R Android 14 / 6.1 tree, its SELinux-hide hunks can
# reject while the patch driver removes the .rej files and continues. That leaves
# symbols referenced by SELinux core with file-local (static) definitions. Repair
# only those known cross-translation-unit definitions, then verify each one.
repair_selinux_hide_linkage() {
  local root="$1"
  python3 - "$root" <<'PYLINK'
from pathlib import Path
import re, sys
root = Path(sys.argv[1])
ksu = root / "drivers/kernelsu/feature/selinux_hide.c"
selinuxfs = root / "security/selinux/selinuxfs.c"
for path in (ksu, selinuxfs):
    if not path.is_file():
        raise SystemExit(f"::error::Required SELinux Hide source missing: {path}")

# These symbols are defined by SukiSU's feature/selinux_hide.c. The SUSFS
# compatibility patch may reject the hunk that removes static linkage, so repair
# the definitions in their owning translation unit rather than duplicating them
# in selinuxfs.c.
s = ksu.read_text()
for pat, repl in [
    (r'(?m)^([\t ]*)static[\t ]+bool[\t ]+ksu_selinux_hide_enabled\b', r'\1bool ksu_selinux_hide_enabled'),
    (r'(?m)^([\t ]*)static[\t ]+bool[\t ]+ksu_selinux_hide_running\b', r'\1bool ksu_selinux_hide_running'),
    (r'(?m)^([\t ]*)static[\t ]+struct[\t ]+selinux_state[\t ]+fake_state[\t ]*;', r'\1struct selinux_state fake_state;'),
    (r'(?m)^([\t ]*)static[\t ]+(DEFINE_STATIC_KEY_FALSE[\t ]*\([\t ]*fake_status_initialize_key[\t ]*\)[\t ]*;)', r'\1\2'),
    (r'(?m)^([\t ]*)static[\t ]+(struct[\t ]+page[\t ]*\*[\t ]*fake_status[\t ]*=)', r'\1\2'),
    (r'(?m)^([\t ]*)static[\t ]+void[\t ]+initialize_fake_status[\t ]*\(', r'\1void initialize_fake_status('),
]:
    s = re.sub(pat, repl, s)
ksu.write_text(s)

# The hide implementation from newer SukiSU revisions may call policy-specific
# helpers that do not exist in older Android SELinux trees. If a helper is absent,
# adapt only its recognized selinuxfs.c call sites to the equivalent current-policy
# API, provided that API exists in this source tree. Do not fail merely because an
# unused compatibility helper is absent.
services = root / "security/selinux/ss/services.c"
header = root / "security/selinux/include/security.h"
if not services.is_file():
    raise SystemExit(f"::error::Required SELinux policy helper source missing: {services}")
sv = services.read_text()
fs = selinuxfs.read_text()
hdr = header.read_text() if header.is_file() else ""

def api_exists(name):
    return bool(re.search(r"\b" + re.escape(name) + r"\s*\(", sv) or
                re.search(r"\b" + re.escape(name) + r"\s*\(", hdr))

def split_args(raw):
    parts, begin, depth = [], 0, 0
    for i, ch in enumerate(raw):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        elif ch == "," and depth == 0:
            parts.append(raw[begin:i].strip())
            begin = i + 1
    parts.append(raw[begin:].strip())
    return parts

def replace_policy_call_args(source, old, new):
    # Convert complete calls, preserving balanced parentheses. The policy
    # parameter is removed from all three APIs; context-to-SID also drops the
    # obsolete default-SID argument because current API takes four arguments.
    token = re.compile(r"\b" + re.escape(old) + r"\s*\(")
    out = []
    pos = 0
    count = 0
    while True:
        match = token.search(source, pos)
        if not match:
            out.append(source[pos:])
            break
        out.append(source[pos:match.start()])
        open_paren = source.find("(", match.start(), match.end())
        depth = 1
        i = open_paren + 1
        while i < len(source) and depth:
            ch = source[i]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            i += 1
        if depth != 0:
            out.append(source[match.start():match.end()])
            pos = match.end()
            continue
        args = split_args(source[open_paren + 1:i - 1])
        # Do not rewrite prototypes, malformed calls, or unexpected signatures.
        line_start = source.rfind("\n", 0, match.start()) + 1
        prefix = source[line_start:match.start()]
        if re.search(r"\b(?:extern|static)\s+(?:int|void)\s*$", prefix):
            out.append(source[match.start():i])
            pos = i
            continue
        if old == "security_context_to_sid_with_policy" and len(args) == 6:
            args = [args[1], args[2], args[3], args[5]]
        elif old in ("security_sid_to_context_with_policy", "security_compute_av_user_with_policy") and len(args) in (4, 5):
            args = args[1:]
        else:
            out.append(source[match.start():i])
            pos = i
            continue
        out.append(new + "(" + ", ".join(args) + ")")
        count += 1
        pos = i
    return "".join(out), count

policy_helpers = (
    ("security_context_to_sid_with_policy", "security_context_to_sid"),
    ("security_sid_to_context_with_policy", "security_sid_to_context"),
    ("security_compute_av_user_with_policy", "security_compute_av_user"),
)
for old, current_api in policy_helpers:
    definition = re.search(r"\b" + re.escape(old) + r"\s*\([^;{}]*\)\s*\{", sv, re.S)
    if definition:
        line_start = sv.rfind("\n", 0, definition.start()) + 1
        line_end = sv.find("\n", definition.start())
        if line_end < 0:
            line_end = len(sv)
        first_line = sv[line_start:line_end]
        if re.match(r"^[\t ]*static\b", first_line):
            sv = sv[:line_start] + re.sub(r"^([\t ]*)static[\t ]+", r"\1", first_line, count=1) + sv[line_end:]
            print(f"Removed file-local static linkage from {old} in {services.relative_to(root)}")
        continue

    if re.search(r"\b" + re.escape(old) + r"\s*\(", fs):
        if not api_exists(current_api):
            raise SystemExit(f"::error::SELinux helper {old} is absent and compatible API {current_api} was not found; refusing unsafe rewrite")
        fs2, count = replace_policy_call_args(fs, old, current_api)
        if count == 0:
            raise SystemExit(f"::error::Found {old} consumer in {selinuxfs}, but could not safely adapt its arguments")
        fs = fs2
        print(f"Adapted {count} selinuxfs.c call(s): {old} -> {current_api}")
    else:
        print(f"SELinux helper {old} is absent but unused in selinuxfs.c; no compatibility change needed")

selinuxfs.write_text(fs)
services.write_text(sv)
# Validate only consumers that actually exist in this kernel revision.
# Newer OnePlus/Android 16 trees may not use selinuxfs.c for the fake-status
# implementation; requiring every legacy identifier in that file rejects a
# valid tree before compilation. Keep ownership of the fake-status symbols in
# selinux_hide.c and inspect known SELinux integration files without injecting
# duplicate declarations or function bodies.
fs = selinuxfs.read_text()
services = root / "security/selinux/ss/services.c"
consumer_files = [selinuxfs]
if services.is_file():
    consumer_files.append(services)
found_consumers = []
for path in consumer_files:
    content = path.read_text()
    symbols = [symbol for symbol in ("fake_status_initialize_key", "fake_status", "initialize_fake_status") if symbol in content]
    if symbols:
        found_consumers.append(f"{path.relative_to(root)}: {', '.join(symbols)}")

print(f"Fixed SELinux Hide cross-file linkage: {ksu.relative_to(root)}")
if found_consumers:
    print("Validated SELinux Hide consumer references: " + " | ".join(found_consumers))
else:
    print("No legacy fake-status consumers found in selinuxfs.c/services.c; keeping symbol definitions in selinux_hide.c")

checks = {
    ksu: [
        r'(?m)^[\t ]*bool[\t ]+ksu_selinux_hide_enabled\b',
        r'(?m)^[\t ]*bool[\t ]+ksu_selinux_hide_running\b',
        r'(?m)^[\t ]*DEFINE_STATIC_KEY_FALSE[\t ]*\([\t ]*fake_status_initialize_key[\t ]*\)[\t ]*;',
        r'(?m)^[\t ]*struct[\t ]+page[\t ]*\*[\t ]*fake_status[\t ]*=',
        r'(?m)^[\t ]*void[\t ]+initialize_fake_status[\t ]*\(',
    ],
}
for path, patterns in checks.items():
    content = path.read_text()
    for pattern in patterns:
        if not re.search(pattern, content):
            raise SystemExit(f"::error::SELinux Hide global definition missing after repair: {path} / {pattern}")

# Older SukiSU SELinux-hide variants do not declare fake_state at all. Require
# the global only when another SELinux source file actually consumes it; don't
# reject otherwise-valid trees just because this optional legacy symbol is absent.
external_fake_state_use = False
for path in (selinuxfs, services, root / "security/selinux/hooks.c"):
    if path.is_file() and re.search(r"\bfake_state\b", path.read_text()):
        external_fake_state_use = True
        break
if external_fake_state_use and not re.search(
        r'(?m)^[\t ]*struct[\t ]+selinux_state[\t ]+fake_state[\t ]*;',
        ksu.read_text()):
    raise SystemExit(f"::error::SELinux Hide fake_state is referenced by SELinux consumers but has no global definition in {ksu}")
print("SELinux Hide cross-file symbol definitions validated")
PYLINK
}

patch_lsm_hook "$KSU_FOLDER/kernel/hook/lsm_hook.c"
patch_lsm_hook "$COMMON_KERNEL_FOLDER/drivers/kernelsu/hook/lsm_hook.c"

# SUSFS 10_enable_susfs_for_ksu.patch is generated against upstream KernelSU
# and can partially rewrite/reject hunks in SukiSU's SELinux Hide engine. A
# successful build can therefore retain the Manager feature handler while
# losing the actual SELinux write/setprocattr/status interception. Restore the
# complete SELinux Hide implementation from the exact SukiSU commit before
# applying the narrow cross-file exports required by SUSFS selinuxfs.c.
restore_pristine_selinux_hide_implementation() {
  local target="$1"
  local commit="${KSU_COMMIT_SHA:-}"
  local pristine

  if [[ ! "$commit" =~ ^[0-9a-fA-F]{40}$ ]]; then
    commit="$(git -C "$KSU_FOLDER" rev-parse HEAD 2>/dev/null || true)"
  fi
  if [[ ! "$commit" =~ ^[0-9a-fA-F]{40}$ ]]; then
    echo "::error::Cannot identify the exact SukiSU commit for SELinux Hide restoration"
    return 1
  fi

  pristine="$(mktemp "${RUNNER_TEMP:-/tmp}/sukisu-selinux-hide-pristine.XXXXXX.c")"
  if ! git -C "$KSU_FOLDER" show "$commit:kernel/feature/selinux_hide.c" > "$pristine"; then
    rm -f "$pristine"
    echo "::error::Cannot restore SELinux Hide from SukiSU commit $commit"
    return 1
  fi

  python3 - "$pristine" <<'PYCHECK'
from pathlib import Path
import re, sys
source = Path(sys.argv[1]).read_text()
required = (
    "my_write_context", "my_write_access", "my_setprocattr",
    "ksu_selinux_hide_enable", "selinux_hide_feature_set",
    "my_sel_open_handle_status", "hook_selinux_status_open",
    "ksu_selinux_hide_init",
)
for name in required:
    if not re.search(r"\b" + re.escape(name) + r"\s*\(", source):
        raise SystemExit(f"::error::Pristine SukiSU SELinux Hide source is missing {name}")
for name in ("my_write_context", "my_write_access", "my_setprocattr",
             "ksu_selinux_hide_enable", "selinux_hide_feature_set",
             "my_sel_open_handle_status", "hook_selinux_status_open",
             "ksu_selinux_hide_init"):
    if not re.search(r"(?m)^\s*(?:static\s+)?(?:int|void|ssize_t)\s+(?:__[a-zA-Z0-9_]+\s+)*" +
                     re.escape(name) + r"\s*\([^;{}]*\)\s*\{", source):
        raise SystemExit(f"::error::Pristine SukiSU SELinux Hide implementation lacks function body: {name}")
if "ksu_lsm_hook(&selinux_setprocattr_hook)" not in source:
    raise SystemExit("::error::Pristine SELinux Hide source lacks the setprocattr LSM interception")
if "ksu_lsm_hook(&selinux_inode_setxattr_hook)" not in source:
    raise SystemExit("::error::Pristine SELinux Hide source lacks the inode_setxattr LSM interception")
if "ksu_patch_text(context_write" not in source or "ksu_patch_text(access_write" not in source:
    raise SystemExit("::error::Pristine SELinux Hide source lacks SELinux context/access write interception")
if "ksu_register_feature_handler(&selinux_hide_handler)" not in source:
    raise SystemExit("::error::Pristine SELinux Hide source lacks Manager feature registration")
PYCHECK

  cat "$pristine" > "$target"
  rm -f "$pristine"
  echo "Restored complete SELinux Hide engine from SukiSU commit ${commit:0:12}"
}

restore_pristine_selinux_hide_implementation "$COMMON_KERNEL_FOLDER/drivers/kernelsu/feature/selinux_hide.c"

# Do not resolve selinux_setprocattr by kallsyms on Android 14/6.1 LTO.
# The actual LSM slot may hold an LTO clone whose address differs from the
# kallsyms symbol. The setprocattr hook head is provided by SELinux alone on
# these kernels, so take its first slot and save that displaced function as
# the original callback (same strategy as the upstream LSM-hook fix).
repair_selinux_setprocattr_slot() {
  local root="$1"
  python3 - "$root/drivers/kernelsu/feature/selinux_hide.c" <<'PYSET'
from pathlib import Path
import re, sys
p = Path(sys.argv[1])
s = p.read_text()
name = "selinux_setprocattr_hook"
# Find the existing macro initializer and retain its replacement callback.
pattern = re.compile(
    r'(?ms)(?P<prefix>^[ \t]*(?:static[ \t]+)?struct[ \t]+ksu_lsm_hook[ \t]+'
    + name + r'[ \t]*=[ \t]*)KSU_LSM_HOOK_INIT[ \t]*\((?P<args>.*?)\)[ \t]*;'
)
m = pattern.search(s)
if m:
    args = [x.strip() for x in m.group('args').split(',')]
    if len(args) != 4 or args[0] != 'setprocattr':
        raise SystemExit(f"::error::Unexpected {name} initializer in {p}: {m.group('args')}")
    replacement = args[2]
    block = (m.group('prefix') + "{\n"
             + '\t.head_name = "setprocattr",\n'
             + '\t.head_offset = offsetof(KSU_LSM_HOOK_HEADS_TYPE, setprocattr),\n'
             + '\t.hook_offset = offsetof(struct security_hook_list, hook.setprocattr),\n'
             + f'\t.replacement = (void *){replacement},\n'
             + "};")
    s = s[:m.start()] + block + s[m.end():]
elif not re.search(r'(?m)^\s*static\s+struct\s+ksu_lsm_hook\s+' + name + r'\s*=\s*\{', s):
    raise SystemExit(f"::error::Cannot locate {name} initializer in {p}")

# The designated initializer intentionally leaves target_name/original unset.
block = re.search(r'(?ms)^\s*(?:static\s+)?struct\s+ksu_lsm_hook\s+' + name + r'\s*=\s*\{(.*?)\};', s)
if not block or '.head_name = "setprocattr"' not in block.group(1) or '.replacement' not in block.group(1):
    raise SystemExit(f"::error::Targetless setprocattr hook initializer validation failed in {p}")
if '"selinux_setprocattr"' in block.group(1):
    raise SystemExit(f"::error::Symbol-based setprocattr target remains in {p}")
p.write_text(s)
print(f"Configured {name} to take the SELinux setprocattr LSM slot directly")
PYSET
}
repair_selinux_setprocattr_slot "$COMMON_KERNEL_FOLDER"
repair_missing_policy_context_helper "$COMMON_KERNEL_FOLDER"
repair_selinux_hide_linkage "$COMMON_KERNEL_FOLDER"
repair_selinux_hide_late_hooks() {
  local root="$1"
  python3 - "$root" <<'PYLATE'
from pathlib import Path
import re, sys
root = Path(sys.argv[1])
hide = root / "drivers/kernelsu/feature/selinux_hide.c"
ksud = root / "drivers/kernelsu/runtime/ksud_integration.c"
boot = root / "drivers/kernelsu/runtime/boot_event.c"
if not hide.is_file():
    raise SystemExit(f"::error::SELinux Hide source missing: {hide}")
s = hide.read_text()
# This is a built-in SukiSU kernel, not an LKM. Older compatibility patches
# left ksu_late_loaded references in selinux_hide.c; keeping them can select
# the wrong initialization path even though the kernel links. Remove the
# obsolete state and make the built-in branch explicit.
s = re.sub(r'(?m)^[ \t]*(?:static[ \t]+)?bool[ \t]+ksu_late_loaded[ \t]*;[ \t]*\n?', '', s)
s = re.sub(r'(?m)^[ \t]*ksu_late_loaded[ \t]*=[^;]*;[ \t]*\n?', '', s)
s = re.sub(r'!\s*ksu_late_loaded\b', '1', s)
s = re.sub(r'\bksu_late_loaded\b', '0', s)
# selinux_hide.c calls both symbol-resolver APIs directly. Their declarations
# are owned by infra/symbol_resolver.h; include that header instead of adding
# local prototypes that can drift from the implementation.
resolver_header = root / "drivers/kernelsu/infra/symbol_resolver.h"
if not resolver_header.is_file():
    raise SystemExit(f"::error::KernelSU symbol resolver header missing: {resolver_header}")
resolver_api = resolver_header.read_text()
for symbol in ("ksu_resolve_symbol_for_functable_hook", "find_kernel_symbol_exact"):
    if not re.search(r"\b" + re.escape(symbol) + r"\s*\(", resolver_api):
        raise SystemExit(f"::error::KernelSU symbol resolver declaration missing: {symbol} in {resolver_header}")
if not re.search(r'(?m)^\s*#include\s+[<\"](?:infra/)?symbol_resolver\.h[>\"]', s):
    # Match the include convention already used by drivers/kernelsu/hook/lsm_hook.c.
    lines = s.splitlines(keepends=True)
    insert_at = 0
    for i, line in enumerate(lines):
        if line.lstrip().startswith("#include "):
            insert_at = i + 1
        elif insert_at and line.strip() == "":
            break
    lines.insert(insert_at, '#include "infra/symbol_resolver.h"\n')
    s = ''.join(lines)
# The current SUSFS patch replaces the old status-open fops hook with the
# fake-status-page/static-key implementation. Remove stale declaration/call
# only when the hook has no function body in this source.
if not re.search(r'(?m)^\s*(?:static\s+)?(?:int|void)\s+hook_selinux_status_open\s*\([^;]*\)\s*\{', s):
    s = re.sub(r'(?m)^\s*static\s+void\s+hook_selinux_status_open\s*\([^;]*\)\s*;\s*\n', '', s)
    s = re.sub(r'(?m)^\s*hook_selinux_status_open\s*\(\s*\)\s*;\s*\n', '', s)

# The newer SUSFS integration calls these two lifecycle callbacks. Older
# SukiSU snapshots may not contain their definitions even though call sites
# were patched in. Implement the callbacks using the fake-status API already
# owned by selinux_hide.c; do not stub them out.
if 'ksu_selinux_hide_handle_second_stage' not in s:
    if 'initialize_fake_status' not in s or 'fake_status_initialize_key' not in s or 'fake_status' not in s:
        raise SystemExit(f"::error::Cannot safely add second-stage SELinux Hide callback in {hide}: fake-status implementation missing")
    s += "\n\nvoid ksu_selinux_hide_handle_second_stage(void)\n{\n    initialize_fake_status();\n    if (fake_status)\n        static_key_disable(&fake_status_initialize_key.key);\n    else\n        pr_warn(\"selinux_hide: fake status need late initialization\\n\");\n}\n"
if 'ksu_selinux_hide_handle_post_fs_data' not in s:
    if 'fake_status_initialize_key' not in s or 'fake_status' not in s:
        raise SystemExit(f"::error::Cannot safely add post-fs-data SELinux Hide callback in {hide}: fake-status implementation missing")
    s += "\n\nvoid ksu_selinux_hide_handle_post_fs_data(void)\n{\n    static_key_disable(&fake_status_initialize_key.key);\n    if (!fake_status)\n        pr_err(\"selinux_hide: fake status is not initialized after post-fs-data!\\n\");\n}\n"
hide.write_text(s)
for name in ('ksu_selinux_hide_handle_second_stage', 'ksu_selinux_hide_handle_post_fs_data'):
    if len(re.findall(r'(?m)^\s*void\s+' + name + r'\s*\(', s)) != 1:
        raise SystemExit(f"::error::Expected exactly one definition of {name} in {hide}")
for path, name in ((ksud, 'ksu_selinux_hide_handle_second_stage'), (boot, 'ksu_selinux_hide_handle_post_fs_data')):
    if path.is_file() and name in path.read_text() and name not in s:
        raise SystemExit(f"::error::Missing implementation for {name} referenced by {path}")
if re.search(r'(?m)^\s*static\s+void\s+hook_selinux_status_open\s*\(', s) and not re.search(r'(?m)^\s*(?:static\s+)?(?:int|void)\s+hook_selinux_status_open\s*\([^;]*\)\s*\{', s):
    raise SystemExit(f"::error::Stale hook_selinux_status_open declaration remains in {hide}")
print(f"Repaired SELinux Hide lifecycle callbacks and stale status-hook reference in {hide}")
PYLATE
}

repair_selinux_hide_late_hooks "$COMMON_KERNEL_FOLDER"

# Some SukiSU tags contain the SELinux Hide call sites and prototypes but lose
# the policy-snapshot helper implementation block during SUSFS patching. Restore
# that block from the pristine file in this exact local SukiSU commit; never
# substitute live-policy APIs for backup_sepolicy operations.
restore_missing_selinux_hide_policy_helpers() {
  local root="$1"
  local hide="$root/drivers/kernelsu/feature/selinux_hide.c"
  local commit="${KSU_COMMIT_SHA:-}"
  local upstream

  if [[ ! "$commit" =~ ^[0-9a-fA-F]{40}$ ]]; then
    commit="$(git -C "$KSU_FOLDER" rev-parse HEAD 2>/dev/null || true)"
  fi
  if [[ ! "$commit" =~ ^[0-9a-fA-F]{40}$ ]]; then
    echo "::error::Cannot identify the exact SukiSU commit for SELinux Hide helper recovery"
    return 1
  fi
  [[ -f "$hide" ]] || { echo "::error::SELinux Hide source missing: $hide"; return 1; }

  upstream="$(mktemp "${RUNNER_TEMP:-/tmp}/sukisu-selinux-hide.XXXXXX.c")"
  trap 'rm -f "$upstream"' RETURN
  if ! git -C "$KSU_FOLDER" show "$commit:kernel/feature/selinux_hide.c" > "$upstream"; then
    echo "::error::Could not recover the original selinux_hide.c from local SukiSU commit $commit"
    return 1
  fi

  python3 - "$root" "$hide" "$upstream" <<'PYHELPERS'
from pathlib import Path
import re, sys
root, hide_path, upstream_path = map(Path, sys.argv[1:])
hide = hide_path.read_text()
upstream = upstream_path.read_text()
expected = (
    "security_context_to_sid_with_policy",
    "security_context_to_sid_live",
    "security_sid_to_context_with_policy",
    "security_compute_av_user_with_policy",
)

def has_definition(source, name):
    return bool(re.search(
        r"(?m)^\s*static\s+(?:int|void)\s+(?:__nocfi\s+)?" +
        re.escape(name) + r"\s*\([^;{}]*\)\s*\{", source))

present = [name for name in expected if has_definition(hide, name)]
missing = [name for name in expected if name not in present]
if not missing:
    print("All four SELinux Hide policy helper implementations are already present")
    raise SystemExit(0)
if present:
    raise SystemExit("::error::Partial SELinux Hide helper block detected; refusing to append duplicate helpers. Present: " +
                     ", ".join(present) + "; missing: " + ", ".join(missing))

support_helpers = (
    "string_to_context_struct", "backup_string_to_context_struct",
    "context_struct_to_string", "sidtab_entry_to_string", "avd_init",
    "type_attribute_bounds_av", "constraint_expr_eval", "context_struct_compute_av",
)
existing_support = [name for name in support_helpers if has_definition(hide, name)]
if existing_support:
    raise SystemExit("::error::SELinux Hide policy helper dependencies already exist without the four entry points; "
                     "refusing duplicate insertion: " + ", ".join(existing_support))

start = re.search(r"(?m)^static\s+int\s+string_to_context_struct\s*\(", upstream)
if not start:
    raise SystemExit("::error::Pinned SukiSU source has no SELinux Hide helper block")
helper_block = upstream[start.start():]
missing_upstream = [name for name in expected if not has_definition(helper_block, name)]
if missing_upstream:
    raise SystemExit("::error::Pinned SukiSU helper block is incomplete: " + ", ".join(missing_upstream))

# This copied block deliberately evaluates contexts against backup_sepolicy.
# Verify the paired original-type API exists before adding it to the kernel.
sepolicy_h = root / "drivers/kernelsu/selinux/sepolicy.h"
sepolicy_c = root / "drivers/kernelsu/selinux/sepolicy.c"
if not sepolicy_h.is_file() or not sepolicy_c.is_file():
    raise SystemExit("::error::SukiSU sepolicy.h/sepolicy.c missing; cannot validate policy snapshot helpers")
if not re.search(r"\bksu_type_is_original\s*\(", sepolicy_h.read_text()) or not re.search(
        r"\bksu_type_is_original\s*\([^;]*\)\s*\{", sepolicy_c.read_text(), re.S):
    raise SystemExit("::error::SukiSU original-type policy API is missing; refusing an incompatible helper transplant")

# The helper implementations depend on these SELinux internal headers. Add only
# missing include directives from the same source revision.
needed_headers = (
    '"selinux/sepolicy.h"', '"ss/policydb.h"', '<security.h>',
    '<ss/context.h>', '<ss/services.h>', '<ss/mls.h>', '<ss/conditional.h>',
    '"avc.h"', '"objsec.h"',
)
source_includes = upstream.splitlines()
for header in needed_headers:
    directive = next((line for line in source_includes
                      if line.startswith("#include ") and header in line), None)
    if directive and directive not in hide:
        lines = hide.splitlines(keepends=True)
        last_include = max((i for i, line in enumerate(lines) if line.lstrip().startswith("#include ")), default=-1)
        lines.insert(last_include + 1, directive + "\n")
        hide = "".join(lines)

# These function pointers are consumed by the copied policy evaluator. Restore
# their canonical declarations too if an older tag omitted them.
for name in ("security_dump_masked_av_fn", "context_struct_compute_av_fn"):
    if not re.search(r"\(\s*\*\s*" + re.escape(name) + r"\s*\)", hide):
        decl = re.search(r"(?ms)^static\s+void\s+\(\*" + re.escape(name) + r"\).*?=\s*NULL;", upstream)
        if not decl:
            raise SystemExit("::error::Pinned SukiSU source has no declaration for " + name)
        lines = hide.splitlines(keepends=True)
        last_include = max((i for i, line in enumerate(lines) if line.lstrip().startswith("#include ")), default=-1)
        lines.insert(last_include + 1, decl.group(0) + "\n")
        hide = "".join(lines)

hide = hide.rstrip() + "\n\n" + helper_block.rstrip() + "\n"
for name in expected:
    if not has_definition(hide, name):
        raise SystemExit("::error::Failed to restore SELinux Hide helper: " + name)
hide_path.write_text(hide)
print("Restored missing SELinux Hide policy-snapshot helper implementations from the pristine SukiSU source")
print("  " + ", ".join(expected))
PYHELPERS
}

restore_missing_selinux_hide_policy_helpers "$COMMON_KERNEL_FOLDER"

COMMON_HIDE="$COMMON_KERNEL_FOLDER/drivers/kernelsu/feature/selinux_hide.c"
COMMON_LSM="$COMMON_KERNEL_FOLDER/drivers/kernelsu/hook/lsm_hook.c"
COMMON_SEPOLICY_H="$COMMON_KERNEL_FOLDER/drivers/kernelsu/selinux/sepolicy.h"
COMMON_RULES="$COMMON_KERNEL_FOLDER/drivers/kernelsu/selinux/rules.c"

for f in "$COMMON_HIDE" "$COMMON_LSM" "$COMMON_SEPOLICY_H" "$COMMON_RULES"; do
  [[ -f "$f" ]] || { echo "::error::Missing SukiSU SELinux-hide source: $f"; exit 1; }
done

# Match the reset_avc_cache() API exposed by this kernel tree. The current
# SELinux AVC implementation declares reset_avc_cache(void), while older SukiSU
# rules.c revisions may pass pol->latest_granting and fail with too many args.
python3 - "$COMMON_RULES" <<'PYAVC'
from pathlib import Path
import re, sys
path = Path(sys.argv[1])
source = path.read_text()
pattern = re.compile(r'(?m)^(\s*)reset_avc_cache\(\s*pol->latest_granting\s*\)\s*;')
source, count = pattern.subn(r'\1reset_avc_cache();', source)
if count:
    path.write_text(source)
    print(f"Fixed {count} obsolete reset_avc_cache() call(s) in {path}")
elif re.search(r'\breset_avc_cache\(\s*pol->latest_granting\s*\)', source):
    raise SystemExit(f"::error::Unable to repair reset_avc_cache() call in {path}")
else:
    print("reset_avc_cache() call already matches the no-argument API")
PYAVC

grep -q 'backup_sepolicy' "$COMMON_HIDE"
python3 - "$COMMON_HIDE" <<'PYFINAL'
from pathlib import Path
import re, sys
source = Path(sys.argv[1]).read_text()
checks = {
    "my_write_context body": r"(?m)^\s*static\s+ssize_t\s+my_write_context\s*\([^;{}]*\)\s*\{",
    "my_write_access body": r"(?m)^\s*static\s+ssize_t\s+my_write_access\s*\([^;{}]*\)\s*\{",
    "my_setprocattr body": r"(?m)^\s*static\s+int\s+(?:__nocfi\s+)?my_setprocattr\s*\([^;{}]*\)\s*\{",
    "SELinux setprocattr hook": r"ksu_lsm_hook\(&selinux_setprocattr_hook\)",
    "SELinux inode_setxattr hook": r"ksu_lsm_hook\(&selinux_inode_setxattr_hook\)",
    "SELinux context write patch": r"ksu_patch_text\(context_write",
    "SELinux access write patch": r"ksu_patch_text\(access_write",
    "SELinux status-page hook": r"ksu_patch_text\(sel_open_handle_status_slot",
    "Manager feature registration": r"ksu_register_feature_handler\(&selinux_hide_handler\)",
}
for label, pattern in checks.items():
    if not re.search(pattern, source):
        raise SystemExit(f"::error::SELinux Hide runtime implementation missing: {label}")
print("SELinux Hide runtime interception validated: context, access, setprocattr, setxattr and fake status")
PYFINAL
grep -qE '^[[:space:]]*extern[[:space:]]+struct[[:space:]]+selinux_policy[[:space:]]*\*[[:space:]]*backup_sepolicy[[:space:]]*;' "$COMMON_SEPOLICY_H"
grep -qE '^[[:space:]]*struct[[:space:]]+selinux_policy[[:space:]]*\*[[:space:]]*backup_sepolicy[[:space:]]*;' "$COMMON_RULES"
grep -q 'ksu_lsm_hook_target_matches(current_origin, target)' "$COMMON_LSM"
grep -q 'if (!target && target_name)' "$COMMON_LSM"
grep -q 'entry->lsm && !strcmp(entry->lsm, "selinux")' "$COMMON_LSM"
python3 - "$COMMON_HIDE" <<'PYLSMFINAL'
from pathlib import Path
import re, sys
s = Path(sys.argv[1]).read_text()
m = re.search(r'(?ms)^\s*(?:static\s+)?struct\s+ksu_lsm_hook\s+selinux_setprocattr_hook\s*=\s*\{(.*?)\};', s)
if not m:
    raise SystemExit("::error::Targetless selinux_setprocattr_hook initializer is missing")
body = m.group(1)
for required in ('.head_name = "setprocattr"', '.head_offset = offsetof(KSU_LSM_HOOK_HEADS_TYPE, setprocattr)', '.hook_offset = offsetof(struct security_hook_list, hook.setprocattr)', '.replacement'):
    if required not in body:
        raise SystemExit("::error::Targetless setprocattr initializer missing: " + required)
if 'target_name' in body or 'selinux_setprocattr' in body:
    raise SystemExit("::error::setprocattr hook still relies on symbol-name resolution")
PYLSMFINAL

echo "SukiSU SELinux-hide API is internally consistent"
echo "  backup_sepolicy: declaration + definition verified"
echo "  common-tree LSM matcher: verified"
echo "  SELinux Hide cross-file linkage: verified"
