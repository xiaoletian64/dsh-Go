#!/usr/bin/env python3
"""The licensed whale-girl companion pack in Android and iOS release builds.

The pack stays out of the repository (docs/design/companion.md), so a fresh
checkout builds without it unless the release machine puts it back.

  tooling/companion_pack.py place SRC   app/assets/companion/whale-girl.zip from SRC,
                                        with the repository's character.json (the credit)
  tooling/companion_pack.py ipa IN.ipa SRC OUT.ipa   add the credited pack before signing
  tooling/companion_pack.py check APK_OR_IPA         verify the credited pack
"""
import importlib.util
import io
import json
import posixpath
import sys
import tempfile
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
ASSET = REPO / 'app/assets/companion/whale-girl.zip'
IN_APK = 'assets/flutter_assets/assets/companion/whale-girl.zip'
IOS_APP = 'Payload/Runner.app/'
IOS_ASSETS = IOS_APP + 'Frameworks/App.framework/flutter_assets/'
IOS_MANIFEST = IOS_ASSETS + 'AssetManifest.bin'
CHARACTER = 'character/character.json'


def _bundle():
    spec = importlib.util.spec_from_file_location('bundle_companion_pack', REPO / 'tooling/ohos/bundle-companion-pack.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def place(src: Path) -> None:
    pending = ASSET.with_suffix('.zip.tmp')
    try:
        pending.write_bytes(_bundle().credited(src))
        pending.replace(ASSET)
    finally:
        pending.unlink(missing_ok=True)
    print(f'companion pack: {ASSET.relative_to(REPO)} from {src}')


def ipa(source: Path, src: Path, out: Path) -> None:
    bundle = _bundle()
    asset = IOS_ASSETS + bundle.ASSET
    if out.exists():
        sys.exit(f'{out} already exists')
    with zipfile.ZipFile(source) as original, tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        if IOS_APP + '_CodeSignature/CodeResources' in original.namelist():
            sys.exit('Cannot change a signed IPA. Use the unsigned archive from iOS CI.')
        if asset in original.namelist():
            sys.exit(f'{source.name} already contains {asset}')
        manifest = bundle.with_companion(original.read(IOS_MANIFEST))
        pack = bundle.credited(src)
        pending = Path(tmp) / 'release.ipa'
        with zipfile.ZipFile(pending, 'w') as target:
            # Keep the executable bits, symlinks and compression from ditto.
            for info in original.infolist():
                target.writestr(info, manifest if info.filename == IOS_MANIFEST else original.read(info))
            entry = zipfile.ZipInfo(asset)
            entry.external_attr = 0o100644 << 16
            target.writestr(entry, pack)
        check(pending)
        pending.replace(out)
    print(f'companion pack: {out.name} ({len(pack)} bytes)')


def _check_ios_pack(pack: zipfile.ZipFile, model: str, archive: str) -> None:
    # A first install has no runtime to borrow. Follow the files the stage
    # awaits before it can draw, relative to the model descriptor.
    files = {entry.filename for entry in pack.infolist() if entry.file_size}
    for entry in ('runtime/live2dcubismcore.min.js', 'runtime/cubism-framework.js', model):
        if entry not in files:
            sys.exit(f'{archive}: incomplete companion pack, missing {entry}')
    try:
        refs = json.loads(pack.read(model))['FileReferences']
        names = [refs['Moc'], *refs.get('Textures', [])]
        names.extend(refs[key] for key in ('Physics', 'Pose') if refs.get(key))
        for name in names:
            entry = posixpath.normpath(posixpath.join(posixpath.dirname(model), name))
            if entry not in files:
                sys.exit(f'{archive}: incomplete companion pack, missing {entry}')
    except (KeyError, TypeError, ValueError):
        sys.exit(f'{archive}: invalid FileReferences in {model}')


def check(archive: Path) -> None:
    character = (REPO / 'tooling/companion/whale-girl.character.json').read_bytes()
    ios = archive.suffix.lower() == '.ipa'
    with zipfile.ZipFile(archive) as outer:
        path = IN_APK
        if ios:
            bundle = _bundle()
            path = IOS_ASSETS + bundle.ASSET
            manifest, _ = bundle.decode(outer.read(IOS_MANIFEST))
            if manifest.get(bundle.ASSET) != [{'asset': bundle.ASSET}]:
                sys.exit(f'{archive.name}: no companion pack in AssetManifest.bin')
        if path not in outer.namelist():
            sys.exit(f'{archive.name}: no companion pack ({path})')
        with zipfile.ZipFile(io.BytesIO(outer.read(path))) as pack:
            if pack.read(CHARACTER) != character:
                sys.exit(f'{archive.name}: the companion pack has its own {CHARACTER}, not the credited one')
            if ios:
                _check_ios_pack(pack, 'character/' + json.loads(character)['model'], archive.name)


if __name__ == '__main__':
    if len(sys.argv) == 5 and sys.argv[1] == 'ipa':
        ipa(*map(Path, sys.argv[2:]))
    elif len(sys.argv) == 3 and sys.argv[1] in ('place', 'check'):
        (place if sys.argv[1] == 'place' else check)(Path(sys.argv[2]))
    else:
        sys.exit(__doc__)
