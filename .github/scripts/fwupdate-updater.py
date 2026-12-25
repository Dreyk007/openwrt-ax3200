#!/usr/bin/env python3
"""Build the updater package of luci-app-fwupdate: fwupdate-<tag>.tar.gz.

The package carries the updater code of the source tree under the four directories ucode/,
cmd/, htdocs/ and i18n/, its manifest.json and the usign signature manifest.sig. Only the
files of the features the seed config enables are included. The same tree and tag give the
same bytes. A secret key file given with --sign-key is copied to a private temporary file
and removed on every exit; it is never printed.
"""

import argparse
import gzip
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

API = [1]


def config_bool(text, name, default):
    for raw in text.splitlines():
        line = raw.strip()
        if line == f'CONFIG_{name}=y':
            return True
        if line == f'# CONFIG_{name} is not set':
            return False
    return default


def config_string(text, name):
    for raw in text.splitlines():
        line = raw.strip()
        key, sep, val = line.partition('=')
        if sep and key == f'CONFIG_{name}' and len(val) >= 2 and val[0] == '"' and val[-1] == '"':
            return val[1:-1]
    return ''


def po_unquote(s):
    out = []
    i = 0
    while i < len(s):
        c = s[i]
        if c != '\\':
            out.append(c)
            i += 1
            continue
        i += 1
        if i >= len(s):
            break
        e = s[i]
        i += 1
        simple = {'n': '\n', 't': '\t', 'r': '\r', '"': '"', '\\': '\\',
                  'a': '\a', 'b': '\b', 'f': '\f', 'v': '\v'}
        if e in simple:
            out.append(simple[e])
        elif e == 'x':
            m = re.match(r'[0-9a-fA-F]{2}', s[i:])
            if m:
                out.append(chr(int(m.group(0), 16)))
                i += 2
        elif e in '01234567':
            m = re.match(r'[0-7]{1,3}', s[i - 1:])
            out.append(chr(int(m.group(0), 8)))
            i += len(m.group(0)) - 1
        else:
            out.append(e)
    return ''.join(out)


def po_quoted(tok):
    tok = tok.strip()
    if len(tok) >= 2 and tok[0] == '"' and tok[-1] == '"':
        return po_unquote(tok[1:-1])
    return po_unquote(tok)


def parse_po(path):
    entries = []
    cur = None
    field = None
    fuzzy = False

    def finish():
        nonlocal cur, field, fuzzy
        if cur is not None and ('msgid' in cur or 'msgctxt' in cur):
            cur['fuzzy'] = fuzzy
            entries.append(cur)
        cur = None
        field = None
        fuzzy = False

    def start():
        nonlocal cur
        if cur is None:
            cur = {'msgstr': {}}

    def set_quoted(key, raw):
        nonlocal field
        start()
        cur[key] = po_quoted(raw)
        field = key

    for raw in Path(path).read_text(encoding='utf-8').splitlines():
        line = raw.strip()
        if not line:
            finish()
            continue
        if line.startswith('#'):
            if cur is None:
                cur = {'msgstr': {}}
            if line.startswith('#,') and 'fuzzy' in line:
                fuzzy = True
            continue
        if line.startswith('msgctxt '):
            start()
            cur['msgctxt'] = po_quoted(line[len('msgctxt '):])
            field = 'msgctxt'
        elif line.startswith('msgid_plural '):
            set_quoted('msgid_plural', line[len('msgid_plural '):].strip())
        elif line.startswith('msgid '):
            start()
            cur['msgid'] = po_quoted(line[len('msgid '):])
            field = 'msgid'
        elif line.startswith('msgstr['):
            m = re.match(r'msgstr\[(\d+)\]\s+(.*)$', line)
            if m:
                start()
                idx = int(m.group(1))
                cur['msgstr'][idx] = po_quoted(m.group(2))
                field = ('msgstr', idx)
        elif line.startswith('msgstr '):
            start()
            cur['msgstr'][0] = po_quoted(line[len('msgstr '):])
            field = ('msgstr', 0)
        elif line.startswith('"') and line.endswith('"') and field is not None:
            val = po_unquote(line[1:-1])
            if isinstance(field, tuple):
                cur['msgstr'][field[1]] += val
            else:
                cur[field] = cur.get(field, '') + val
    finish()
    return entries


def trimws(s):
    return re.sub(r'[ \t\n]+', ' ', s.strip())


def sfh(s):
    data = s.encode('utf-8')
    if not data:
        return '00000000'
    n = len(data)
    h = n & 0xffffffff
    i = 0
    words = n >> 2

    def u16(off):
        return data[off] | (data[off + 1] << 8)

    def s8(off):
        v = data[off]
        return v - 256 if v >= 128 else v

    while words:
        h = (h + u16(i)) & 0xffffffff
        tmp = ((u16(i + 2) << 11) ^ h) & 0xffffffff
        h = ((h << 16) ^ tmp) & 0xffffffff
        h = (h + (h >> 11)) & 0xffffffff
        i += 4
        words -= 1

    rem = n & 3
    if rem == 3:
        h = (h + u16(i)) & 0xffffffff
        h = (h ^ (h << 16)) & 0xffffffff
        h = (h ^ (s8(i + 2) << 18)) & 0xffffffff
        h = (h + (h >> 11)) & 0xffffffff
    elif rem == 2:
        h = (h + u16(i)) & 0xffffffff
        h = (h ^ (h << 11)) & 0xffffffff
        h = (h + (h >> 17)) & 0xffffffff
    elif rem == 1:
        h = (h + s8(i)) & 0xffffffff
        h = (h ^ (h << 10)) & 0xffffffff
        h = (h + (h >> 1)) & 0xffffffff

    h = (h ^ (h << 3)) & 0xffffffff
    h = (h + (h >> 5)) & 0xffffffff
    h = (h ^ (h << 4)) & 0xffffffff
    h = (h + (h >> 17)) & 0xffffffff
    h = (h ^ (h << 25)) & 0xffffffff
    h = (h + (h >> 6)) & 0xffffffff
    return f'{h:08x}'


def po_to_json(path):
    tr = {}
    for e in parse_po(path):
        msgid = e.get('msgid')
        if msgid is None:
            continue
        ctx = e.get('msgctxt')
        prefix = (trimws(ctx) + '\x01') if ctx is not None else ''
        if msgid == '' and ctx is None:
            for val in e.get('msgstr', {}).values():
                m = re.search(r'(?m)^Plural-Forms:\s*(.*)$', val)
                if m:
                    form = m.group(1).strip()
                    if not form.endswith(';'):
                        form += ';'
                    tr['00000000'] = form
            continue
        if e.get('fuzzy'):
            continue
        strs = e.get('msgstr', {})
        if 'msgid_plural' in e:
            for idx in sorted(strs):
                val = strs[idx]
                if not val:
                    continue
                key = prefix + trimws(msgid) + '\x02' + str(idx)
                tr[sfh(key)] = val
        else:
            val = strs.get(0, '')
            if val:
                key = prefix + trimws(msgid)
                tr[sfh(key)] = val
    return tr


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def strip_packages(text):
    """Delete the /* BEGIN PACKAGES */ ... /* END PACKAGES */ blocks (lines inclusive)."""
    out = []
    skip = False
    for line in text.splitlines(keepends=True):
        if not skip and 'BEGIN PACKAGES' in line:
            skip = True
            continue
        if skip:
            if 'END PACKAGES' in line:
                skip = False
            continue
        out.append(line)
    if skip:
        raise SystemExit('unclosed BEGIN PACKAGES block')
    return ''.join(out)


def collect_files(src, packages_on):
    files = {}
    ucode = src / 'root/usr/share/ucode/fwupdate'
    mods = ['common', 'build', 'defaults', 'fetch', 'rollback', 'release', 'image', 'cli_fwupdate']
    if packages_on:
        mods += ['packages', 'cli_packages']
    for name in mods:
        files[f'ucode/fwupdate/{name}.uc'] = (ucode / f'{name}.uc').read_bytes()
    cmds = ['fwupdate'] + (['fwupdate-packages'] if packages_on else [])
    for name in cmds:
        files[f'cmd/{name}.uc'] = (src / 'root/usr/share/fwupdate/cmd' / f'{name}.uc').read_bytes()
    htdocs = src / 'htdocs/luci-static/resources/fwupdate'
    js = ['page', 'notice', 'common'] + (['packages'] if packages_on else [])
    for name in js:
        data = (htdocs / f'{name}.js').read_text(encoding='utf-8')
        if not packages_on:
            data = strip_packages(data)
        files[f'htdocs/fwupdate/{name}.js'] = data.encode('utf-8')
    for po in sorted((src / 'po').glob('*/fwupdate.po')):
        lang = po.parent.name
        if lang == 'templates':
            continue
        tr = po_to_json(po)
        files[f'i18n/{lang}.json'] = (json.dumps(tr, ensure_ascii=False, sort_keys=True,
                                                   separators=(',', ':')) + '\n').encode('utf-8')
    return files


def write_archive(out, files, manifest_bytes, sig_bytes):
    fd, tmpname = tempfile.mkstemp(prefix='fwupdate-pkg-', suffix='.tmp',
                                   dir=str(Path(out).resolve().parent))
    os.close(fd)
    entries = {}
    for name, data in files.items():
        entries[name] = data
        parts = name.split('/')[:-1]
        for i in range(1, len(parts) + 1):
            d = '/'.join(parts[:i]) + '/'
            entries.setdefault(d, None)
    entries['manifest.json'] = manifest_bytes
    if sig_bytes is not None:
        entries['manifest.sig'] = sig_bytes

    try:
        with open(tmpname, 'wb') as raw:
            with gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0, compresslevel=9) as gz:
                with tarfile.open(fileobj=gz, mode='w', format=tarfile.USTAR_FORMAT) as tar:
                    for name in sorted(entries):
                        data = entries[name]
                        info = tarfile.TarInfo(name)
                        info.mtime = 0
                        info.uid = 0
                        info.gid = 0
                        info.uname = ''
                        info.gname = ''
                        if data is None:
                            info.type = tarfile.DIRTYPE
                            info.mode = 0o755
                            info.size = 0
                            tar.addfile(info)
                        else:
                            info.type = tarfile.REGTYPE
                            info.mode = 0o644
                            info.size = len(data)
                            tar.addfile(info, io.BytesIO(data))
        os.chmod(tmpname, 0o644)
        os.replace(tmpname, out)
    except BaseException:
        try:
            os.unlink(tmpname)
        except OSError:
            pass
        raise


def verify_signature(usign, manifest, sig, keys_text):
    keys = [k for k in keys_text.split() if k]
    if not keys:
        raise SystemExit('no verification keys given')
    with tempfile.TemporaryDirectory(prefix='fwupdate-keys-') as td:
        root = Path(td)
        os.chmod(root, 0o700)
        keysdir = root / 'keys'
        keysdir.mkdir(mode=0o700)
        for i, b64 in enumerate(keys):
            if not re.fullmatch(r'[A-Za-z0-9+/=]+', b64):
                raise SystemExit(f'verification key {i + 1} is not a base64 line')
            raw = root / f'key{i}.pub'
            raw.write_text(f'untrusted comment: fwupdate\n{b64}\n', encoding='ascii')
            res = subprocess.run([usign, '-F', '-p', str(raw)], capture_output=True, text=True)
            fp = res.stdout.strip()
            if res.returncode != 0 or not re.fullmatch(r'[0-9a-f]+', fp):
                raise SystemExit(f'verification key {i + 1} is not a valid usign public key')
            (keysdir / fp).write_bytes(raw.read_bytes())
        res = subprocess.run([usign, '-V', '-m', str(manifest), '-x', str(sig),
                              '-P', str(keysdir)], capture_output=True, text=True)
        if res.returncode != 0:
            raise SystemExit('no verification key matches the signature')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--src', required=True, help='the luci-app-fwupdate package directory')
    p.add_argument('--config', required=True, help='the seed config with the feature values')
    p.add_argument('--tag', required=True, help='the release tag of the package')
    p.add_argument('--out', required=True, help='the output fwupdate-<tag>.tar.gz')
    p.add_argument('--min-release', default='', help='the oldest image tag the package needs')
    p.add_argument('--sign-key', default=None,
                   help='secret usign key file to sign with; without it an unsigned tree is written')
    p.add_argument('--verify-keys', default=None,
                   help='public keys as in CONFIG_FWUPDATE_PUBKEYS; fail when none matches')
    p.add_argument('--usign', default='usign', help='the usign binary')
    a = p.parse_args()

    src = Path(a.src)
    cfg = Path(a.config).read_text(encoding='utf-8')
    packages_on = config_bool(cfg, 'FWUPDATE_PACKAGES', True)
    build_id = config_string(cfg, 'FWUPDATE_ID')
    tag_re = (r'^v\d+\.\d+\.\d+-' + (re.escape(build_id) if build_id else r'[A-Za-z0-9_]+') + r'-r\d+$')
    if not re.fullmatch(tag_re, a.tag):
        raise SystemExit(f'unexpected tag {a.tag!r}')
    if a.min_release and not re.fullmatch(tag_re, a.min_release):
        raise SystemExit(f'unexpected min-release {a.min_release!r}')

    files = collect_files(src, packages_on)
    # the build's lowest rollback target travels with the updater code (fwupdate.defaults), so
    # that an image whose build.json predates CONFIG_FWUPDATE_ROLLBACK_MIN still offers them
    rb_min = config_string(cfg, 'FWUPDATE_ROLLBACK_MIN')
    if rb_min and not re.fullmatch(tag_re, rb_min):
        raise SystemExit(f'unexpected FWUPDATE_ROLLBACK_MIN {rb_min!r}')
    defs = files['ucode/fwupdate/defaults.uc'].decode('utf-8').splitlines(keepends=True)
    hits = [i for i, l in enumerate(defs) if l == "export const rollback_min = '';\n"]
    if len(hits) != 1:
        raise SystemExit("ucode/fwupdate/defaults.uc must hold the line "
                         "export const rollback_min = ''; exactly once")
    defs[hits[0]] = "export const rollback_min = '%s';\n" % rb_min
    files['ucode/fwupdate/defaults.uc'] = ''.join(defs).encode('utf-8')
    manifest = {
        'schema': 1,
        'tag': a.tag,
        'api': API,
        'min_release': a.min_release,
        'files': {name: sha256_hex(data) for name, data in sorted(files.items())},
    }
    manifest_bytes = json.dumps(manifest, separators=(',', ':')).encode('utf-8')

    with tempfile.TemporaryDirectory(prefix='fwupdate-updater-') as td:
        stage = Path(td)
        manifest_path = stage / 'manifest.json'
        manifest_path.write_bytes(manifest_bytes)
        sig_path = stage / 'manifest.sig'
        secret_path = None

        try:
            sig_bytes = None
            if a.sign_key:
                fd, secret_path = tempfile.mkstemp(prefix='fwupdate-key-', suffix='.sec')
                try:
                    os.fchmod(fd, 0o600)
                    with os.fdopen(fd, 'wb') as f:
                        f.write(Path(a.sign_key).read_bytes())
                except BaseException:
                    os.close(fd)
                    raise
                res = subprocess.run([a.usign, '-S', '-m', str(manifest_path),
                                      '-s', secret_path, '-x', str(sig_path)],
                                     capture_output=True, text=True)
                if res.returncode != 0:
                    raise SystemExit('usign could not sign manifest.json: '
                                     + (res.stderr or res.stdout or 'unknown error').strip())
                sig_bytes = sig_path.read_bytes()

            if a.verify_keys is not None:
                if sig_bytes is None:
                    raise SystemExit('--verify-keys needs a signature: pass --sign-key too')
                verify_signature(a.usign, manifest_path, sig_path, a.verify_keys)

            out = Path(a.out)
            out.parent.mkdir(parents=True, exist_ok=True)
            write_archive(out, files, manifest_bytes, sig_bytes)
        finally:
            if secret_path:
                try:
                    os.unlink(secret_path)
                except OSError:
                    pass


if __name__ == '__main__':
    main()
