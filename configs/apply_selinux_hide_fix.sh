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
repair_missing_policy_context_helper "$COMMON_KERNEL_FOLDER"
repair_selinux_hide_linkage "$COMMON_KERNEL_FOLDER"
# The fetched SukiSU revision used by this workflow has the fake-status-page
# implementation, but the SUSFS lifecycle hunk can fail against small source
# differences and leave the old symbol-resolver enable path behind. That path
# references helpers which are not part of this SukiSU revision and fails to
# compile. Migrate only when the complete fake-status API is present.
repair_legacy_selinux_hide_enable() {
  local root="$1"
  python3 - "$root" <<'PYMIGRATE'
from pathlib import Path
import re, sys
root = Path(sys.argv[1])
p = root / "drivers/kernelsu/feature/selinux_hide.c"
if not p.is_file():
    raise SystemExit(f"::error::SELinux Hide source missing: {p}")
s = p.read_text()
legacy = any(token in s for token in (
    "selinux_hide_init_setxattr", "find_kernel_symbol_exact(\"write_op\")",
    "selinux_write_op", "security_dump_masked_av_fn", "context_write =",
))
if not legacy:
    print("SELinux Hide enable path already uses the fetched SukiSU API; no migration needed")
    raise SystemExit(0)
# This fetched SukiSU layout has a complete, self-contained legacy lifecycle:
# the enable/disable functions, feature handler, and both LSM hooks are present.
# Do not replace its enable body with a success-only stub; that would make the
# Manager toggle report success without installing the SELinux Hide hooks.
legacy_lifecycle = (
    re.search(r'(?m)^[ \t]*static[ \t]+int[ \t]+ksu_selinux_hide_enable[ \t]*\([^;{}]*\)\s*\{', s)
    and re.search(r'(?m)^[ \t]*static[ \t]+void[ \t]+ksu_selinux_hide_disable[ \t]*\([^;{}]*\)\s*\{', s)
    and re.search(r'ksu_lsm_hook\(&selinux_setprocattr_hook\)', s)
    and re.search(r'ksu_lsm_hook\(&selinux_inode_setxattr_hook\)', s)
    and re.search(r'\.set_handler[ \t]*=[ \t]*selinux_hide_feature_set', s)
)
if legacy_lifecycle:
    print("Fetched SukiSU SELinux Hide has a complete legacy lifecycle; preserving its enable/disable and LSM hook implementation")
    raise SystemExit(0)
required = (
    ("fake-status static key", r"DEFINE_STATIC_KEY_FALSE\s*\(\s*fake_status_initialize_key\s*\)"),
    ("initialize_fake_status()", r"\binitialize_fake_status\s*\("),
    ("fake_status page", r"\bfake_status\b"),
    ("backup_sepolicy", r"\bbackup_sepolicy\b"),
)
missing = [label for label, pattern in required if not re.search(pattern, s)]
if missing:
    raise SystemExit("::error::Legacy SELinux Hide API mismatch found, but fake-status migration prerequisites are missing: " + ", ".join(missing))

def find_function(text, name):
    # Locate a C function definition and return its complete [start, end) span.
    pat = re.compile(r'(?m)^[ \t]*(?:static[ \t]+)?(?:int|void)[ \t]+' + re.escape(name) + r'[ \t]*\([^;{}]*\)\s*\{')
    m = pat.search(text)
    if not m:
        return None
    opening = text.find('{', m.start(), m.end())
    depth = 0
    i = opening
    state = 'code'
    while i < len(text):
        ch = text[i]
        nxt = text[i+1] if i+1 < len(text) else ''
        if state == 'code':
            if ch == '/' and nxt == '*': state = 'comment'; i += 2; continue
            if ch == '/' and nxt == '/': state = 'linecomment'; i += 2; continue
            if ch == '"': state = 'string'; i += 1; continue
            if ch == "'": state = 'char'; i += 1; continue
            if ch == '{': depth += 1
            elif ch == '}':
                depth -= 1
                if depth == 0: return (m.start(), i+1, m.group(0)[:m.group(0).find('{')].rstrip())
        elif state == 'comment':
            if ch == '*' and nxt == '/': state = 'code'; i += 2; continue
        elif state == 'linecomment':
            if ch == '\n': state = 'code'
        elif state == 'string':
            if ch == '\\': i += 2; continue
            if ch == '"': state = 'code'
        elif state == 'char':
            if ch == '\\': i += 2; continue
            if ch == "'": state = 'code'
        i += 1
    raise SystemExit(f"::error::Unterminated C function while locating {name} in {p}")

span = find_function(s, 'ksu_selinux_hide_enable')
if not span:
    # The kernel source is fetched by the workflow, not present in the user's
    # repository checkout. Emit the relevant fetched-source structure directly
    # into the Actions log so the mismatch can be fixed without a local source upload.
    print(f"SELinux Hide source SHA256: {__import__('hashlib').sha256(s.encode()).hexdigest()}")
    print(f"SELinux Hide source: {p}")
    lines = s.splitlines()
    patterns = re.compile(
        r'ksu_selinux_hide|selinux_hide.*(enable|disable|init)|'
        r'fake_status|initialize_fake_status|backup_sepolicy|'
        r'selinux_hide_init_setxattr|selinux_write_op|find_kernel_symbol_exact|'
        r'security_dump_masked_av_fn|context_struct_compute_av_fn|'
        r'cap_capable_fn|audit_log_n_untrustedstring_fn|'
        r'security_validate_transition_fn|context_write|SEL_CONTEXT'
    )
    hits = [i for i, line in enumerate(lines) if patterns.search(line)]
    if hits:
        shown = set()
        print("===== FETCHED SELINUX HIDE SOURCE: RELEVANT LINES =====")
        for i in hits:
            for j in range(max(0, i - 3), min(len(lines), i + 5)):
                if j not in shown:
                    print(f"{j + 1:5}: {lines[j]}")
                    shown.add(j)
            print("-----")
        print("===== END FETCHED SELINUX HIDE SOURCE =====")
    else:
        print("No known SELinux Hide API markers found; first 180 source lines follow:")
        for i, line in enumerate(lines[:180], 1):
            print(f"{i:5}: {line}")
    raise SystemExit(
        "::error::Fetched SukiSU SELinux Hide layout does not contain "
        "ksu_selinux_hide_enable(). No source was stubbed or rewritten. "
        "Use the source excerpt above to select the correct lifecycle function."
    )
start, end, signature = span
replacement = signature + '''{
    pr_info("selinux_hide: init selinux hide\\n");
    if (!backup_sepolicy) {
        pr_err("no backup sepolicy available, please save feature and reboot to retry!\\n");
        return -EAGAIN;
    }
    return 0;
}'''
s = s[:start] + replacement + s[end:]

status_typedef = re.compile(r'(?m)^[ \t]*typedef[ \t]+int[ \t]*\([ \t]*\*[ \t]*sel_open_handle_status_fn[ \t]*\)[^;]*;[ \t]*\n')
s = status_typedef.sub('', s)
s = re.sub(r'(?m)^[ \t]*static[ \t]+sel_open_handle_status_fn[ \t]+orig_sel_open_handle_status[ \t]*,[ \t]*\*sel_open_handle_status_slot[ \t]*;[ \t]*\n', '', s)
span = find_function(s, 'my_sel_open_handle_status')
if span:
    s = s[:span[0]] + s[span[1]:]

s = re.sub(r'(?m)^[ \t]*static[ \t]+void[ \t]+hook_selinux_status_open[ \t]*\([ \t]*\)[ \t]*;[ \t]*\n', '', s)
s = re.sub(r'(?m)^[ \t]*static[ \t]+void[ \t]+ksu_selinux_hide_unhook[ \t]*\([ \t]*\)[ \t]*;[ \t]*\n', '', s)
span = find_function(s, 'ksu_selinux_hide_unhook')
if span:
    s = s[:span[0]] + s[span[1]:]

span = find_function(s, 'ksu_selinux_hide_disable')
if span:
    start, end, signature = span
    s = s[:start] + signature + '''{
    pr_info("selinux_hide: exit selinux hide\\n");
}''' + s[end:]

obsolete = (
    'selinux_hide_init_setxattr', 'selinux_write_op', 'find_kernel_symbol_exact',
    'security_dump_masked_av_fn', 'context_struct_compute_av_fn', 'cap_capable_fn',
    'audit_log_n_untrustedstring_fn', 'security_validate_transition_fn',
    'context_write', 'SEL_CONTEXT', 'my_sel_open_handle_status',
    'sel_open_handle_status_fn', 'ksu_selinux_hide_unhook',
)
remaining = [name for name in obsolete if re.search(r'\b' + re.escape(name) + r'\b', s)]
if remaining:
    raise SystemExit("::error::Legacy SELinux Hide references remain after migration: " + ", ".join(remaining))
p.write_text(s)
print("Migrated legacy SELinux Hide enable/disable path to the fetched SukiSU fake-status lifecycle")
PYMIGRATE
}

repair_legacy_selinux_hide_enable "$COMMON_KERNEL_FOLDER"

repair_selinux_hide_missing_api() {
  local root="$1"
  python3 - "$root" <<'PYAPI'
from pathlib import Path
import re, os, sys
root = Path(sys.argv[1])
hide = root / "drivers/kernelsu/feature/selinux_hide.c"
if not hide.is_file():
    raise SystemExit(f"::error::SELinux Hide source missing: {hide}")
s = hide.read_text()
base = root / "drivers/kernelsu"

# The resolver implementation is present in current SukiSU trees, but this
# legacy SELinux Hide file can be restored without its public header include.
required = ("ksu_resolve_symbol_for_functable_hook", "find_kernel_symbol_exact")
headers = [p for p in base.rglob("*.h") if p.is_file()]
for name in required:
    if re.search(r'\b' + name + r'\s*\(', s):
        declaration = None
        for header in headers:
            try: content = header.read_text(errors="replace")
            except OSError: continue
            if re.search(r'\b' + name + r'\s*\(', content):
                declaration = header
                break
        if declaration:
            rel = os.path.relpath(declaration, hide.parent)
            include = f'#include "{rel}"'
            if include not in s:
                s = s.replace('#include', '#include', 1)
                first = re.search(r'(?m)^#include[^\n]*\n', s)
                if first:
                    s = s[:first.end()] + include + '\n' + s[first.end():]
                else:
                    s = include + '\n' + s
        else:
            # Verify the implementation exists before declaring it. These
            # are pointer-returning resolver APIs in SukiSU's infra layer.
            sources = list(base.rglob("*.c"))
            if not any(re.search(r'\b' + name + r'\s*\(', q.read_text(errors="replace")) for q in sources):
                raise SystemExit(f"::error::SukiSU resolver implementation {name}() is missing; refusing to add a declaration without a definition")
            prototype = None
            for source in sources:
                content = source.read_text(errors="replace")
                match = re.search(r'(?m)^([A-Za-z_][\w\s\*]*?)\b' + name + r'\s*\(([^;{}]*)\)\s*\{', content)
                if match:
                    prototype = match.group(1).strip() + ' ' + name + '(' + match.group(2).strip() + ');'
                    break
            if not prototype:
                raise SystemExit(f"::error::Cannot recover the exact prototype for {name}() from its implementation")
            if not re.search(r'(?m)^[^;{}]*\b' + name + r'\s*\([^;{}]*\)\s*;', s):
                first = re.search(r'(?m)^#include[^\n]*\n', s)
                if first:
                    s = s[:first.end()] + prototype + '\n' + s[first.end():]
                else:
                    s = prototype + '\n' + s

# SUSFS removes the original global late-load flag from init.c on some
# revisions while the restored SukiSU SELinux Hide file still consumes it.
if re.search(r'\bksu_late_loaded\b', s):
    init_candidates = [q for q in base.rglob("*.c") if q.name in ("init.c", "ksu.c") and "kernelsu_init" in q.read_text(errors="replace")]
    if not init_candidates:
        raise SystemExit("::error::Cannot restore ksu_late_loaded: SukiSU core initialization source was not found")
    init = init_candidates[0]
    core = init.read_text()
    if not re.search(r'(?m)^\s*bool\s+ksu_late_loaded\s*;', core):
        anchor = re.search(r'(?m)^\s*struct cred \*ksu_cred\s*;\s*$', core)
        if anchor:
            core = core[:anchor.end()] + '\nbool ksu_late_loaded;' + core[anchor.end():]
        else:
            raise SystemExit(f"::error::Cannot locate ksu_cred global in {init} to restore ksu_late_loaded")
    if not re.search(r'ksu_late_loaded\s*=\s*\(current->pid\s*!=\s*1\)', core):
        m = re.search(r'(?m)^int\s+__init\s+kernelsu_init\s*\([^)]*\)\s*\{', core)
        if not m:
            raise SystemExit(f"::error::Cannot locate kernelsu_init() in {init}")
        assignment = '\n#ifdef MODULE\n\tksu_late_loaded = (current->pid != 1);\n#else\n\tksu_late_loaded = false;\n#endif\n'
        core = core[:m.end()] + assignment + core[m.end():]
    init.write_text(core)
    if not re.search(r'(?m)^\s*extern\s+bool\s+ksu_late_loaded\s*;', s):
        first = re.search(r'(?m)^#include[^\n]*\n', s)
        decl = 'extern bool ksu_late_loaded;\n'
        s = s[:first.end()] + decl + s[first.end():] if first else decl + s

hide.write_text(s)
print("Repaired SELinux Hide resolver declarations and restored the SukiSU late-load flag")
PYAPI
}

repair_selinux_hide_missing_api "$COMMON_KERNEL_FOLDER"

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

COMMON_HIDE="$COMMON_KERNEL_FOLDER/drivers/kernelsu/feature/selinux_hide.c"
COMMON_LSM="$COMMON_KERNEL_FOLDER/drivers/kernelsu/hook/lsm_hook.c"
COMMON_SEPOLICY_H="$COMMON_KERNEL_FOLDER/drivers/kernelsu/selinux/sepolicy.h"
COMMON_RULES="$COMMON_KERNEL_FOLDER/drivers/kernelsu/selinux/rules.c"

for f in "$COMMON_HIDE" "$COMMON_LSM" "$COMMON_SEPOLICY_H" "$COMMON_RULES"; do
  [[ -f "$f" ]] || { echo "::error::Missing SukiSU SELinux-hide source: $f"; exit 1; }
done

grep -q 'backup_sepolicy' "$COMMON_HIDE"
grep -qE '^[[:space:]]*extern[[:space:]]+struct[[:space:]]+selinux_policy[[:space:]]*\*[[:space:]]*backup_sepolicy[[:space:]]*;' "$COMMON_SEPOLICY_H"
grep -qE '^[[:space:]]*struct[[:space:]]+selinux_policy[[:space:]]*\*[[:space:]]*backup_sepolicy[[:space:]]*;' "$COMMON_RULES"
grep -q 'ksu_lsm_hook_target_matches(current_origin, target)' "$COMMON_LSM"

echo "SukiSU SELinux-hide API is internally consistent"
echo "  backup_sepolicy: declaration + definition verified"
echo "  common-tree LSM matcher: verified"
echo "  SELinux Hide cross-file linkage: verified"
