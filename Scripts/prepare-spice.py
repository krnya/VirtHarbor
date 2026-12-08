"""Bundle an architecture-specific SPICE runtime from a local dependency prefix."""
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
src = root / 'ThirdParty/Spice'
prefix = Path(sys.argv[1]).resolve()
arch = os.uname().machine
output = src / arch
output.mkdir(exist_ok=True)
env = dict(os.environ, PKG_CONFIG_PATH='', PKG_CONFIG_LIBDIR=os.pathsep.join(map(str, [
    prefix / 'lib/pkgconfig', prefix / 'share/pkgconfig', prefix.parent / 'sdk-pc'])))
flags = subprocess.check_output(['pkg-config', '--cflags', '--libs', 'spice-client-glib-2.0'],
                                env=env, text=True)
shim = output / 'libHarborSpice.dylib'
subprocess.run(['xcrun', 'clang', '-arch', arch, '-dynamiclib', '-O2', '-mmacosx-version-min=14.0',
                '-Wl,-headerpad_max_install_names', str(src / 'spice_shim.c'), '-o', str(shim),
                *shlex.split(flags)], check=True)
queue = [shim]
seen = set()
while queue:
    item = queue.pop()
    if item in seen:
        continue
    seen.add(item)
    dependencies = subprocess.check_output(['otool', '-L', item], text=True).splitlines()[2:]
    changes = ['-id', '@rpath/' + item.name]
    for line in dependencies:
        dep = line.strip().split(' (compatibility')[0]
        if dep.startswith(('/usr/lib/', '/System/')):
            continue
        library = Path(dep)
        if not library.resolve().is_relative_to(prefix):
            raise ValueError(f'Unexpected library: {dep}')
        dest = output / library.name
        if dest not in seen:
            shutil.copyfile(library, dest)
            dest.chmod(0o755)
            queue.append(dest)
        changes.extend(['-change', dep, '@loader_path/' + dest.name])
    subprocess.run(['install_name_tool', *changes, item], check=True)
    subprocess.run(['codesign', '--force', '--sign', '-', item], check=True)
