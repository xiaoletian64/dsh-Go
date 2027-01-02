"""Exercise release packaging without the proprietary runtime or an iOS SDK."""

import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from zipfile import ZipFile, ZipInfo

TOOL = Path(__file__).with_name('companion_pack.py')
ROOT = 'Payload/Runner.app/'
ASSETS = ROOT + 'Frameworks/App.framework/flutter_assets/'
PACK = 'assets/companion/whale-girl.zip'
CHARACTER = 'character/character.json'
MANIFEST = ASSETS + 'AssetManifest.bin'


class CompanionPackTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.source = Path(tmp.name) / 'unsigned.ipa'
        self.pack = Path(tmp.name) / 'companion.zip'
        self.out = Path(tmp.name) / 'release.ipa'
        with ZipFile(self.pack, 'w') as pack:
            pack.writestr(CHARACTER, '{}')
            pack.writestr('character/newfish.model3.json', '{"FileReferences":{"Moc":"model.moc3"}}')
            pack.writestr('character/model.moc3', 'fixture')
            pack.writestr('runtime/cubism-framework.js', 'fixture')
            pack.writestr('runtime/live2dcubismcore.min.js', 'fixture')
        with ZipFile(self.source, 'w') as ipa:
            app = ZipInfo(ROOT + 'Runner')
            app.external_attr = 0o100755 << 16
            ipa.writestr(app, 'binary')
            # Flutter StandardMessageCodec for {"a": [{"asset": "a"}]}.
            ipa.writestr(MANIFEST, b'\r\x01\x07\x01a\x0c\x01\r\x01\x07\x05asset\x07\x01a')

    def invoke(self, *args):
        return subprocess.run([sys.executable, '-B', TOOL, *args], capture_output=True, text=True)

    def test_unsigned_ipa_has_both_credited_pack_and_flutter_manifest_entry(self):
        original = self.source.read_bytes()
        result = self.invoke('ipa', self.source, self.pack, self.out)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.source.read_bytes(), original)
        with ZipFile(self.out) as ipa:
            self.assertEqual(ipa.read(ROOT + 'Runner'), b'binary')
            self.assertEqual(ipa.getinfo(ROOT + 'Runner').external_attr >> 16, 0o100755)
            self.assertEqual(ipa.getinfo(ASSETS + PACK).external_attr >> 16, 0o100644)
            name = b'\x07' + bytes([len(PACK)]) + PACK.encode()
            self.assertEqual(ipa.read(MANIFEST),
                             b'\r\x02\x07\x01a\x0c\x01\r\x01\x07\x05asset\x07\x01a'
                             + name + b'\x0c\x01\r\x01\x07\x05asset' + name)
            with ZipFile(io.BytesIO(ipa.read(ASSETS + PACK))) as pack:
                self.assertEqual(pack.read(CHARACTER), (TOOL.parent / 'companion/whale-girl.character.json').read_bytes())
                self.assertEqual(pack.read('character/model.moc3'), b'fixture')
        result = self.invoke('check', self.out)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_zip_alone_does_not_make_the_pack_discoverable(self):
        with ZipFile(self.source, 'a') as ipa:
            ipa.writestr(ASSETS + PACK, self.pack.read_bytes())
        result = self.invoke('check', self.source)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('AssetManifest.bin', result.stderr)

    def test_signed_ipa_is_not_repacked(self):
        with ZipFile(self.source, 'a') as ipa:
            ipa.writestr(ROOT + '_CodeSignature/CodeResources', b'signature')
        result = self.invoke('ipa', self.source, self.pack, self.out)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('signed IPA', result.stderr)
        self.assertFalse(self.out.exists())

    def test_character_only_pack_cannot_bootstrap_a_new_phone(self):
        with ZipFile(self.pack, 'w') as pack:
            pack.writestr(CHARACTER, '{}')
        result = self.invoke('ipa', self.source, self.pack, self.out)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('runtime/', result.stderr)
        self.assertFalse(self.out.exists())

    def test_runtime_without_the_credited_model_cannot_bootstrap_a_new_phone(self):
        with ZipFile(self.pack, 'w') as pack:
            pack.writestr(CHARACTER, '{}')
            pack.writestr('runtime/cubism-framework.js', 'fixture')
            pack.writestr('runtime/live2dcubismcore.min.js', 'fixture')
        result = self.invoke('ipa', self.source, self.pack, self.out)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('newfish.model3.json', result.stderr)
        self.assertFalse(self.out.exists())

    def test_first_launch_requires_the_referenced_model_and_textures(self):
        refs = {'Moc': './model.moc3', 'Textures': ['绘制/texture 1.png'], 'Physics': 'motion.json',
                'Pose': 'pose.json', 'DisplayInfo': 'optional.json'}
        files = ['model.moc3', '绘制/texture 1.png', 'motion.json', 'pose.json']
        for missing in [*files, None]:
            with self.subTest(missing=missing):
                output = self.out.with_name(f'release-{files.index(missing) if missing else "ok"}.ipa')
                with ZipFile(self.pack, 'w') as pack:
                    pack.writestr(CHARACTER, '{}')
                    pack.writestr('runtime/cubism-framework.js', 'fixture')
                    pack.writestr('runtime/live2dcubismcore.min.js', 'fixture')
                    pack.writestr('character/newfish.model3.json', json.dumps({'FileReferences': refs}))
                    for name in files:
                        if name != missing:
                            pack.writestr('character/' + name, 'fixture')
                result = self.invoke('ipa', self.source, self.pack, output)
                if missing is None:
                    self.assertEqual(result.returncode, 0, result.stderr)
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(missing, result.stderr)
                    self.assertFalse(output.exists())

    def test_ohos_keeps_its_original_aot_artifact(self):
        aot = self.source.parent / 'aot'
        assets = aot / 'flutter_assets'
        (assets / 'assets/companion').mkdir(parents=True)
        (assets / 'AssetManifest.bin').write_bytes(b'\r\0')
        out = self.source.parent / 'release'
        result = subprocess.run([sys.executable, '-B', TOOL.parent / 'ohos/bundle-companion-pack.py',
                                 '--aot', aot, '--pack', self.pack, '--out', out], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((assets / 'AssetManifest.bin').read_bytes(), b'\r\0')
        self.assertFalse((assets / PACK).exists())
        self.assertIn(PACK.encode(), (out / 'flutter_assets/AssetManifest.bin').read_bytes())
        self.assertTrue((out / 'flutter_assets' / PACK).is_file())


if __name__ == '__main__':
    unittest.main()
