# shellcheck shell=bash
# lib/noctalia.sh — optional Noctalia (v5+) custom button integration.
# Safety principles:
#   * Never edit Noctalia files unless integration is enabled (auto + detected, yes, or --noctalia).
#   * Edit only specific dotted keys in config.toml (or settings.toml if that file overrides the key).
#   * Preserve user customizations (glyph, label, tooltip, bar position) when already present.
#   * Validate every edit with Python tomllib AND `noctalia config validate` (when available);
#     roll back both files from backup on any failure caused by our edit.
#   * Keep an original pre-install snapshot so uninstall restores pre-install values surgically
#     without clobbering unrelated changes the user made after installation.
#   * Never write backup *.toml files inside ~/.config/noctalia (Noctalia loads every *.toml there).

ds_noctalia_config_dir() {
    printf '%s/noctalia' "${XDG_CONFIG_HOME:-$HOME/.config}"
}

ds_noctalia_config_file() {
    printf '%s/config.toml' "$(ds_noctalia_config_dir)"
}

ds_noctalia_state_dir() {
    printf '%s/noctalia' "${XDG_STATE_HOME:-$HOME/.local/state}"
}

ds_noctalia_settings_file() {
    printf '%s/settings.toml' "$(ds_noctalia_state_dir)"
}

ds_noctalia_restore_dir() {
    printf '%s/restore/noctalia' "$(ds_state_dir)"
}

ds_noctalia_manifest_path() {
    printf '%s/manifest.json' "$(ds_noctalia_restore_dir)"
}

ds_noctalia_is_installed() {
    command -v noctalia >/dev/null 2>&1 && return 0
    [[ -d "$(ds_noctalia_config_dir)" ]] && return 0
    return 1
}

ds_noctalia_is_running() {
    if [[ -n "${DS_NOCTALIA_RUNNING_OVERRIDE:-}" ]]; then
        [[ "$DS_NOCTALIA_RUNNING_OVERRIDE" == "1" ]]
        return $?
    fi
    command -v pgrep >/dev/null 2>&1 && pgrep -x noctalia >/dev/null 2>&1
}

ds_noctalia_reload() {
    command -v noctalia >/dev/null 2>&1 || return 0
    if ds_noctalia_is_running; then
        if noctalia msg config-reload >/dev/null 2>&1; then
            ds_debug "Requested running Noctalia instance to reload config."
            return 0
        fi
        ds_warn "Noctalia is running but 'noctalia msg config-reload' failed; button updates apply on next restart."
    fi
    return 0
}

ds_noctalia_validate_merged() {
    command -v noctalia >/dev/null 2>&1 || return 0
    noctalia config validate >/dev/null 2>&1
}

ds_noctalia_enabled_for_install() {
    # $1 = optional CLI override: "yes", "no", or "" (use config NOCTALIA_INTEGRATION)
    local cli_override="${1:-}"
    local mode="$NOCTALIA_INTEGRATION"
    case "$cli_override" in
        yes|no) mode="$cli_override" ;;
    esac
    case "$mode" in
        no) return 1 ;;
        yes) return 0 ;;
        auto)
            ds_noctalia_is_installed
            return $?
            ;;
    esac
    return 1
}

ds_noctalia_action_value() {
    printf 'exec %s toggle' "$(ds_bin_path)"
}

ds_noctalia_backup_files() {
    # Copy current Noctalia config/state files into $1 and record exactly which existed.
    local dest="$1"
    mkdir -p -- "$dest" || return 1
    : > "$dest/existing.list"
    local key file
    for key in config settings manifest; do
        case "$key" in
            config) file="$(ds_noctalia_config_file)" ;;
            settings) file="$(ds_noctalia_settings_file)" ;;
            manifest) file="$(ds_noctalia_manifest_path)" ;;
        esac
        if [[ -f "$file" ]]; then
            cp -p -- "$file" "$dest/$key.bak" || return 1
            if [[ "$key" == "settings" || "$key" == "manifest" ]]; then
                chmod 0600 "$dest/$key.bak" 2>/dev/null || true
            fi
            printf '%s\n' "$key" >> "$dest/existing.list"
        fi
    done
    return 0
}

ds_noctalia_restore_from_dir() {
    # Restore exact pre-edit file state recorded by ds_noctalia_backup_files.
    local src="$1"
    local key file rc=0
    [[ -f "$src/existing.list" ]] || return 0
    for key in config settings manifest; do
        case "$key" in
            config) file="$(ds_noctalia_config_file)" ;;
            settings) file="$(ds_noctalia_settings_file)" ;;
            manifest) file="$(ds_noctalia_manifest_path)" ;;
        esac
        if grep -qx -- "$key" "$src/existing.list" 2>/dev/null; then
            if ! mkdir -p -- "$(dirname -- "$file")"; then
                ds_error "Failed creating directory for Noctalia rollback: $(dirname -- "$file")"
                rc=1
                continue
            fi
            if ! { cp -p -- "$src/$key.bak" "$file.ds-tmp" && mv -f -- "$file.ds-tmp" "$file"; }; then
                rm -f -- "$file.ds-tmp" 2>/dev/null || true
                ds_error "Failed rolling back Noctalia file: $file"
                rc=1
            fi
        else
            if [[ -e "$file" || -L "$file" ]] && ! rm -f -- "$file"; then
                ds_error "Failed removing Noctalia file created during failed edit: $file"
                rc=1
            fi
        fi
    done
    return "$rc"
}

ds_noc_py() {
    python3 - "$@" <<'DS_NOC_PYTHON_EOF'
import json
import os
import re
import sys
import tomllib

HEADER_RE = re.compile(r'^\s*(\[\[?)([^\[\]]+)(\]\]?)\s*(?:#.*)?$')


def to_toml(v):
    if isinstance(v, str):
        out = '"'
        for ch in v:
            o = ord(ch)
            if ch == '"':
                out += '\\"'
            elif ch == '\\':
                out += '\\\\'
            elif ch == '\b':
                out += '\\b'
            elif ch == '\t':
                out += '\\t'
            elif ch == '\n':
                out += '\\n'
            elif ch == '\f':
                out += '\\f'
            elif ch == '\r':
                out += '\\r'
            elif o < 0x20 or o == 0x7f:
                out += '\\u%04x' % o
            else:
                out += ch
        return out + '"'
    if isinstance(v, bool):
        return 'true' if v else 'false'
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return repr(v)
    if isinstance(v, list):
        if not v:
            return '[]'
        return '[ ' + ', '.join(to_toml(x) for x in v) + ' ]'
    raise ValueError('Unsupported TOML value type: %r' % type(v))


def split_dotted(path):
    return [p for p in path.split('.') if p]


def get_path(data, parts):
    cur = data
    for p in parts:
        if not isinstance(cur, dict) or p not in cur:
            return False, None
        cur = cur[p]
    return True, cur


def table_exists(data, parts):
    cur = data
    for p in parts:
        if not isinstance(cur, dict) or p not in cur:
            return False
        cur = cur[p]
    return isinstance(cur, dict)


def parse_header(line):
    s = line.strip()
    if not s.startswith('['):
        return None
    m = HEADER_RE.match(s)
    if not m:
        return None
    open_b, inner, close_b = m.groups()
    is_array = (open_b == '[[')
    parts = []
    cur = ''
    q = None
    for ch in inner.strip():
        if q:
            if ch == q:
                q = None
            else:
                cur += ch
        else:
            if ch in ('"', "'"):
                q = ch
            elif ch == '.':
                parts.append(cur.strip())
                cur = ''
            else:
                cur += ch
    parts.append(cur.strip())
    return (is_array, parts)


def find_table_block(lines, parts):
    start = None
    for i, line in enumerate(lines):
        h = parse_header(line)
        if h is None:
            continue
        if start is None:
            if not h[0] and h[1] == parts:
                start = i
        else:
            return (start, start + 1, i)
    if start is not None:
        return (start, start + 1, len(lines))
    return None


def parse_key_lhs(lhs):
    lhs = lhs.strip()
    parts = []
    cur = ''
    q = None
    i = 0
    while i < len(lhs):
        ch = lhs[i]
        if q:
            if ch == q:
                q = None
            elif ch == '\\' and q == '"' and i + 1 < len(lhs):
                i += 1
                cur += lhs[i]
            else:
                cur += ch
        else:
            if ch in ('"', "'"):
                q = ch
            elif ch == '.':
                parts.append(cur.strip())
                cur = ''
            else:
                cur += ch
        i += 1
    if cur.strip() or not parts:
        parts.append(cur.strip())
    return parts


def find_key_in_lines(lines, start, end, key_parts):
    i = start
    while i < end:
        line = lines[i]
        if parse_header(line) is not None:
            break
        m = re.match(r'^(\s*)([^=]+?)\s*=\s*(.*)$', line.rstrip('\r\n'))
        if m:
            try:
                kp = parse_key_lhs(m.group(2))
            except Exception:
                kp = []
            if kp == key_parts:
                j = i
                while True:
                    chunk = ''.join(lines[i:j + 1])
                    # Split on first '=' outside quotes
                    val_part = None
                    q = None
                    for idx, ch in enumerate(chunk):
                        if q:
                            if ch == q and (q != '"' or chunk[idx - 1] != '\\'):
                                q = None
                        elif ch in ('"', "'"):
                            q = ch
                        elif ch == '=':
                            val_part = chunk[idx + 1:]
                            break
                    if val_part is None:
                        return (i, i + 1)
                    try:
                        tomllib.loads('__k = ' + val_part)
                        return (i, j + 1)
                    except Exception:
                        j += 1
                        if j >= end or j - i > 200:
                            return (i, i + 1)
        i += 1
    return None


def find_key_location(lines, parts):
    tbl = parts[:-1]
    key = parts[-1]
    blk = find_table_block(lines, tbl)
    if blk is not None:
        found = find_key_in_lines(lines, blk[1], blk[2], [key])
        if found is not None:
            return found
    for cut in range(len(parts) - 1, 0, -1):
        anc_tbl = parts[:cut]
        rel_key = parts[cut:]
        blk = find_table_block(lines, anc_tbl)
        if blk is not None:
            found = find_key_in_lines(lines, blk[1], blk[2], rel_key)
            if found is not None:
                return found
    return None


def insert_key_in_table(lines, tbl_parts, key, value_str):
    rendered = '%s = %s\n' % (key, value_str)
    blk = find_table_block(lines, tbl_parts)
    if blk is not None:
        _, bstart, bend = blk
        ins = bend
        while ins > bstart and lines[ins - 1].strip() == '':
            ins -= 1
        lines[ins:ins] = [rendered]
        return lines

    new_block = ['[%s]\n' % '.'.join(tbl_parts), rendered]
    prefix = '.'.join(tbl_parts) + '.'
    first_sub = None
    for i, line in enumerate(lines):
        h = parse_header(line)
        if h is not None and '.'.join(h[1]) + '.' == prefix:
            first_sub = i
            break
    if first_sub is not None:
        pre = []
        if first_sub > 0 and lines[first_sub - 1].strip() != '':
            pre.append('\n')
        post = ['\n']
        lines[first_sub:first_sub] = pre + new_block + post
    else:
        if lines and not lines[-1].endswith('\n'):
            lines[-1] += '\n'
        if lines and lines[-1].strip() != '':
            lines.append('\n')
        lines.extend(new_block)
    return lines


def remove_table_header_if_empty(lines, parts):
    blk = find_table_block(lines, parts)
    if blk is None:
        return lines
    hidx, bstart, bend = blk
    if any(l.strip() and not l.strip().startswith('#') for l in lines[bstart:bend]):
        return lines
    for l in lines:
        h = parse_header(l)
        if h is not None and len(h[1]) > len(parts) and h[1][:len(parts)] == parts:
            # Has descendant table headers elsewhere -> keep parent header
            return lines
    end_del = hidx + 1
    if end_del < len(lines) and lines[end_del].strip() == '':
        end_del += 1
    del lines[hidx:end_del]
    return lines


def apply_set_or_remove(text, parts, value, remove=False, prune_table=False):
    lines = text.splitlines(keepends=True)
    loc = find_key_location(lines, parts)
    if remove:
        if loc is not None:
            del lines[loc[0]:loc[1]]
        if prune_table:
            lines = remove_table_header_if_empty(lines, parts[:-1])
        new_text = ''.join(lines)
        if new_text.strip():
            tomllib.loads(new_text)
        return new_text

    val_str = to_toml(value)
    if loc is not None:
        i, j = loc
        chunk = ''.join(lines[i:j])
        eq_pos = chunk.find('=')
        if eq_pos != -1:
            try:
                existing_val = tomllib.loads('__k = ' + chunk[eq_pos + 1:])['__k']
                if existing_val == value:
                    return text
            except Exception:
                pass
        raw_lhs = lines[i].split('=', 1)[0]
        indent = raw_lhs[:len(raw_lhs) - len(raw_lhs.lstrip())]
        lhs_clean = raw_lhs.strip()
        lines[i:j] = ['%s%s = %s\n' % (indent, lhs_clean, val_str)]
    else:
        lines = insert_key_in_table(lines, parts[:-1], parts[-1], val_str)
    new_text = ''.join(lines)
    if new_text.strip():
        tomllib.loads(new_text)
    return new_text


def load_toml_file(path):
    if not os.path.exists(path):
        return {}, False, ''
    with open(path, 'r', encoding='utf-8') as f:
        raw = f.read()
    data = tomllib.loads(raw) if raw.strip() else {}
    return data, True, raw


def write_atomic(path, content, default_mode):
    parent = os.path.dirname(path)
    os.makedirs(parent, exist_ok=True)
    mode = (os.stat(path).st_mode & 0o777) if os.path.exists(path) else default_mode
    tmp = os.path.join(parent, '.ds-noc-%d.tmp' % os.getpid())
    with open(tmp, 'w', encoding='utf-8') as f:
        f.write(content)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def merge_dicts(a, b):
    out = dict(a)
    for k, v in b.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = merge_dicts(out[k], v)
        else:
            out[k] = v
    return out


def save_manifest(path, manifest):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + '.tmp.%d' % os.getpid()
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(manifest, f, indent=2)
        f.write('\n')
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def managed_paths(widget, bar, pos):
    return [
        'bar.%s.%s' % (bar, pos),
        'widget.%s.type' % widget,
        'widget.%s.glyph' % widget,
        'widget.%s.label' % widget,
        'widget.%s.tooltip' % widget,
        'widget.%s.actions.left' % widget,
    ]


def mode_install():
    mpath, cfg_path, set_path, widget, bar, pos, action = sys.argv[2:9]
    cfg_data, cfg_existed, cfg_raw = load_toml_file(cfg_path)
    set_data, set_existed, set_raw = load_toml_file(set_path)
    texts = {'config': cfg_raw, 'settings': set_raw}

    if os.path.exists(mpath):
        with open(mpath, 'r', encoding='utf-8') as f:
            manifest = json.load(f)
    else:
        entries = {}
        for p in managed_paths(widget, bar, pos):
            parts = split_dotted(p)
            in_set, _ = get_path(set_data, parts)
            target = 'settings' if in_set else 'config'
            src = set_data if target == 'settings' else cfg_data
            present, val = get_path(src, parts)
            entries[p] = {
                'file': target,
                'present': present,
                'value': val,
                'table_existed': table_exists(src, parts[:-1]),
            }
        manifest = {
            'version': 1,
            'widget': widget,
            'bar': bar,
            'position': pos,
            'action': action,
            'config_path': cfg_path,
            'settings_path': set_path,
            'config_existed': cfg_existed,
            'settings_existed': set_existed,
            'entries': entries,
            'applied': {'config': {}, 'settings': {}},
        }

    manifest.setdefault('applied', {'config': {}, 'settings': {}})
    manifest['applied'].setdefault('config', {})
    manifest['applied'].setdefault('settings', {})
    manifest['action'] = action

    # Ensure entries exist for all managed paths (in case widget/bar changed on reinstall)
    for p in managed_paths(manifest.get('widget', widget), manifest.get('bar', bar), manifest.get('position', pos)):
        if p not in manifest['entries']:
            parts = split_dotted(p)
            in_set, _ = get_path(set_data, parts)
            target = 'settings' if in_set else 'config'
            src = set_data if target == 'settings' else cfg_data
            present, val = get_path(src, parts)
            manifest['entries'][p] = {
                'file': target, 'present': present, 'value': val,
                'table_existed': table_exists(src, parts[:-1]),
            }

    widget_eff = manifest.get('widget', widget)
    bar_eff = manifest.get('bar', bar)
    pos_eff = manifest.get('position', pos)

    desired_ops = [
        ('bar.%s.%s' % (bar_eff, pos_eff), 'bar_add', widget_eff, True),
        ('widget.%s.type' % widget_eff, 'set', 'custom_button', True),
        ('widget.%s.glyph' % widget_eff, 'ensure', 'device-tv', True),
        ('widget.%s.label' % widget_eff, 'ensure', 'TV', True),
        ('widget.%s.tooltip' % widget_eff, 'ensure', 'Toggle TV-only / dual-display mode', True),
        ('widget.%s.actions.left' % widget_eff, 'set', action, True),
    ]

    # Ensure action path target follows manifest entry if already recorded
    for path, op, val, _ in desired_ops:
        info = manifest['entries'].get(path)
        if info is None:
            continue
        target = info['file']
        parts = split_dotted(path)
        cur_text = texts[target]
        cur_data = tomllib.loads(cur_text) if cur_text.strip() else {}
        present, cur_val = get_path(cur_data, parts)

        if op == 'bar_add':
            arr = list(cur_val) if (present and isinstance(cur_val, list)) else []
            if val not in arr:
                arr.append(val)
            new_text = apply_set_or_remove(cur_text, parts, arr)
            texts[target] = new_text
            manifest['applied'][target][path] = arr
        elif op == 'set':
            new_text = apply_set_or_remove(cur_text, parts, val)
            texts[target] = new_text
            manifest['applied'][target][path] = val
        elif op == 'ensure':
            if not present:
                new_text = apply_set_or_remove(cur_text, parts, val)
                texts[target] = new_text
                manifest['applied'][target][path] = val

    # Validate final texts parse cleanly
    for k, t in texts.items():
        if t.strip():
            tomllib.loads(t)

    if texts['config'] != cfg_raw:
        write_atomic(cfg_path, texts['config'], 0o644)
    elif not os.path.exists(cfg_path) and texts['config'].strip():
        write_atomic(cfg_path, texts['config'], 0o644)

    if texts['settings'] != set_raw:
        write_atomic(set_path, texts['settings'], 0o600)
    elif not os.path.exists(set_path) and texts['settings'].strip():
        write_atomic(set_path, texts['settings'], 0o600)

    save_manifest(mpath, manifest)
    print(json.dumps({'ok': True, 'widget': widget_eff, 'bar': bar_eff, 'position': pos_eff, 'action': action}))


def mode_uninstall():
    mpath = sys.argv[2]
    if not os.path.exists(mpath):
        print(json.dumps({'ok': True, 'had_manifest': False}))
        return
    with open(mpath, 'r', encoding='utf-8') as f:
        m = json.load(f)
    cfg_path = m['config_path']
    set_path = m['settings_path']
    cfg_data, _, cfg_raw = load_toml_file(cfg_path)
    set_data, _, set_raw = load_toml_file(set_path)
    datas = {'config': cfg_data, 'settings': set_data}
    texts = {'config': cfg_raw, 'settings': set_raw}
    widget = m['widget']
    applied_map = m.get('applied', {})

    # Detect whether user customized a widget table that WE created from scratch.
    # If so, leave that widget (and its bar entry) fully intact so we never strip 'type'
    # out from under a user-customized button.
    widget_existed_before = True
    for p, info in m['entries'].items():
        if p.startswith('widget.%s.' % widget) and info.get('table_existed', True) is False:
            widget_existed_before = False
            break

    user_modified_new_widget = False
    if not widget_existed_before:
        for p in m['entries']:
            if not p.startswith('widget.%s.' % widget):
                continue
            target = m['entries'][p]['file']
            if p not in applied_map.get(target, {}):
                continue
            cur_d = datas[target]
            present, cur_v = get_path(cur_d, split_dotted(p))
            if not present or cur_v != applied_map[target][p]:
                user_modified_new_widget = True
                break
        # Also check for extra keys user added into widget table (not managed by us)
        if not user_modified_new_widget:
            managed_keys = set()
            for p in m['entries']:
                if p.startswith('widget.%s.' % widget):
                    managed_keys.add(p[len('widget.%s.' % widget):].split('.')[0])
            merged_cfg = merge_dicts(datas['config'], datas['settings'])
            wtbl = merged_cfg.get('widget', {}).get(widget, {})
            if isinstance(wtbl, dict):
                extra = set(wtbl.keys()) - managed_keys
                if extra:
                    user_modified_new_widget = True

    for p, info in m['entries'].items():
        if user_modified_new_widget and (p.startswith('widget.%s.' % widget) or p == 'bar.%s.%s' % (m['bar'], m['position'])):
            continue
        target = info['file']
        parts = split_dotted(p)
        # Only operate if this file's current text still has relevant content
        cur_data = tomllib.loads(texts[target]) if texts[target].strip() else {}
        present, cur_val = get_path(cur_data, parts)
        applied_for_target = applied_map.get(target, {})
        if p not in applied_for_target:
            continue
        applied_val = applied_for_target[p]
        prune = (not info.get('table_existed', True)) and (not info['present'])

        if p == 'bar.%s.%s' % (m['bar'], m['position']) or (parts[0] == 'bar' and parts[-1] in ('start', 'end') and len(parts) == 3):
            if present and isinstance(cur_val, list) and widget in cur_val:
                before_arr = info['value'] if (info['present'] and isinstance(info['value'], list)) else []
                if widget not in before_arr:
                    if cur_val == applied_val:
                        if info['present']:
                            texts[target] = apply_set_or_remove(texts[target], parts, info['value'], prune_table=False)
                        else:
                            texts[target] = apply_set_or_remove(texts[target], parts, None, remove=True, prune_table=prune)
                    else:
                        new_arr = [x for x in cur_val if x != widget]
                        texts[target] = apply_set_or_remove(texts[target], parts, new_arr, prune_table=False)
        else:
            if present and cur_val == applied_val:
                if info['present']:
                    texts[target] = apply_set_or_remove(texts[target], parts, info['value'], prune_table=False)
                else:
                    texts[target] = apply_set_or_remove(texts[target], parts, None, remove=True, prune_table=prune)

    # Prune now-empty tables that we created from scratch during install (deepest first).
    created_tables = set()
    for p, info in m['entries'].items():
        if (not info.get('table_existed', True)) and (not info['present']):
            parts = split_dotted(p)
            if len(parts) >= 2:
                created_tables.add((info['file'], tuple(parts[:-1])))
    for target, tbl in sorted(created_tables, key=lambda item: -len(item[1])):
        tbl_lines = texts[target].splitlines(keepends=True)
        tbl_lines = remove_table_header_if_empty(tbl_lines, list(tbl))
        texts[target] = ''.join(tbl_lines)
        while texts[target].endswith('\n\n'):
            texts[target] = texts[target][:-1]

    for t in texts.values():
        if t.strip():
            tomllib.loads(t)

    # Write config.toml
    if texts['config'] != cfg_raw:
        write_atomic(cfg_path, texts['config'], 0o644)
    # Write settings.toml; if settings.toml did not exist pre-install and is now empty table(s) only, remove it
    if texts['settings'] != set_raw:
        new_set_data = tomllib.loads(texts['settings']) if texts['settings'].strip() else {}

        def is_all_empty_tables(d):
            if not isinstance(d, dict):
                return False
            for v in d.values():
                if isinstance(v, dict):
                    if not is_all_empty_tables(v):
                        return False
                else:
                    return False
            return True

        if not m.get('settings_existed', False) and is_all_empty_tables(new_set_data):
            if os.path.exists(set_path):
                os.remove(set_path)
        else:
            write_atomic(set_path, texts['settings'], 0o600)

    print(json.dumps({'ok': True, 'had_manifest': True, 'left_customized_widget': user_modified_new_widget}))


if __name__ == '__main__':
    cmd = sys.argv[1]
    if cmd == 'install':
        mode_install()
    elif cmd == 'uninstall':
        mode_uninstall()
    else:
        sys.stderr.write('Unknown mode: %s\n' % cmd)
        sys.exit(2)
DS_NOC_PYTHON_EOF
}

ds_noctalia_install() {
    # Optional $1: CLI override "yes"/"no"/"".
    local cli_override="${1:-}"
    if ! ds_noctalia_enabled_for_install "$cli_override"; then
        ds_info "Noctalia integration disabled (or Noctalia not present); skipping bar button changes."
        return 0
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        if [[ "$cli_override" == "yes" || "$NOCTALIA_INTEGRATION" == "yes" ]]; then
            ds_error "python3 (3.11+ with tomllib) is required for Noctalia config editing, but was not found."
            return 1
        fi
        ds_warn "python3 not found; skipping optional Noctalia button integration."
        return 0
    fi

    local cfg_file set_file
    cfg_file="$(ds_noctalia_config_file)"
    set_file="$(ds_noctalia_settings_file)"

    # Back up to timestamped backup dir for safety
    local ts_backup
    ts_backup="$(ds_new_backup_dir)" || {
        ds_error "Could not create backup directory for Noctalia config."
        return 1
    }
    ds_noctalia_backup_files "$ts_backup/noctalia" || {
        ds_error "Failed to back up Noctalia config before editing; aborting Noctalia integration."
        return 1
    }

    # Check if merged config already validates before our change
    local valid_before=1
    if ds_noctalia_validate_merged; then
        valid_before=0
    fi

    local action widget bar pos out
    action="$(ds_noctalia_action_value)"
    widget="$NOCTALIA_WIDGET"
    bar="$NOCTALIA_BAR"
    pos="$NOCTALIA_POSITION"

    if out="$(ds_noc_py install "$(ds_noctalia_manifest_path)" "$cfg_file" "$set_file" "$widget" "$bar" "$pos" "$action")"; then
        ds_debug "Noctalia TOML editor result: $out"
    else
        ds_error "Failed to edit Noctalia config safely. Restoring backup."
        ds_noctalia_restore_from_dir "$ts_backup/noctalia"
        return 1
    fi

    # Validate merged configuration using Noctalia itself when available
    if [[ $valid_before -eq 0 ]] && ! ds_noctalia_validate_merged; then
        ds_error "Noctalia rejected the updated configuration ('noctalia config validate' failed). Rolling back."
        ds_noctalia_restore_from_dir "$ts_backup/noctalia"
        ds_noctalia_reload
        return 1
    fi

    ds_noctalia_reload
    ds_info "Noctalia button configured: widget '$widget' in bar '$bar' ($pos) -> $action"
    return 0
}

ds_noctalia_uninstall() {
    # Restore pre-install Noctalia state for only the keys we manage.
    local manifest
    manifest="$(ds_noctalia_manifest_path)"
    if [[ ! -f "$manifest" ]]; then
        ds_info "No managed Noctalia integration state found; leaving Noctalia configuration untouched."
        return 0
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        ds_error "python3 not found; cannot surgically restore Noctalia button settings."
        ds_error "Manifest preserved for retry at: $manifest"
        ds_error "Backups are available in: $(ds_backups_dir)"
        return 1
    fi

    local cfg_file set_file
    cfg_file="$(ds_noctalia_config_file)"
    set_file="$(ds_noctalia_settings_file)"

    local ts_backup
    ts_backup="$(ds_new_backup_dir)" || return 1
    ds_noctalia_backup_files "$ts_backup/noctalia" || return 1

    local valid_before=1
    if ds_noctalia_validate_merged; then
        valid_before=0
    fi

    local uout
    if ! uout="$(ds_noc_py uninstall "$manifest")"; then
        ds_error "Failed to restore Noctalia button settings cleanly; restoring backup."
        if ! ds_noctalia_restore_from_dir "$ts_backup/noctalia"; then
            ds_error "Rollback from $ts_backup/noctalia also encountered errors."
        fi
        return 1
    fi
    if grep -q '"left_customized_widget": true' <<< "$uout"; then
        ds_info "You customized Noctalia widget '$NOCTALIA_WIDGET' after installation; left your customized button in place."
    fi

    if [[ $valid_before -eq 0 ]] && ! ds_noctalia_validate_merged; then
        ds_error "Noctalia validation failed after uninstall edits; rolling back to pre-uninstall state."
        if ! ds_noctalia_restore_from_dir "$ts_backup/noctalia"; then
            ds_error "Rollback from $ts_backup/noctalia also encountered errors."
        fi
        ds_noctalia_reload
        return 1
    fi

    # Also restore pre-install config.toml if settings.toml was removed (ds_noctalia_restore_from_dir only used on failure)
    ds_noctalia_reload
    if ! rm -f -- "$manifest"; then
        ds_error "Noctalia config restored, but failed removing manifest: $manifest"
        return 1
    fi
    rmdir "$(ds_noctalia_restore_dir)" 2>/dev/null || true
    ds_info "Noctalia button restored to its pre-install configuration (unrelated settings untouched)."
    return 0
}

ds_noctalia_status_line() {
    if ! ds_noctalia_is_installed; then
        printf 'Noctalia: not detected'
        return 0
    fi
    local action="(unknown)"
    if command -v python3 >/dev/null 2>&1; then
        local cfg set
        cfg="$(ds_noctalia_config_file)"
        set="$(ds_noctalia_settings_file)"
        action="$(python3 - "$cfg" "$set" "$NOCTALIA_WIDGET" <<'PY' 2>/dev/null || printf '(not set)'
import sys, tomllib
cfg, setf, w = sys.argv[1:4]
d = {}
for p in (cfg, setf):
    try:
        with open(p, 'rb') as f:
            part = tomllib.load(f)
        # shallow deep-merge for widget.<w>.actions.left
        wd = part.get('widget', {}).get(w, {})
        if 'actions' in wd and isinstance(wd['actions'], dict):
            d.setdefault('widget', {}).setdefault(w, {}).setdefault('actions', {}).update(wd['actions'])
        for k, v in wd.items():
            if k != 'actions':
                d.setdefault('widget', {}).setdefault(w, {})[k] = v
    except Exception:
        pass
val = d.get('widget', {}).get(w, {}).get('actions', {}).get('left', '(not set)')
print(val)
PY
)"
    fi
    printf 'Noctalia: button %s -> %s' "$NOCTALIA_WIDGET" "$action"
}
