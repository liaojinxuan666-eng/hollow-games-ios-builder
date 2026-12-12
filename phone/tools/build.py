#!/usr/bin/env python3
"""Build Hollow Builder IPA/TIPA (supports --donor-ipa for CI builds and --trollstore direct install)."""
from pathlib import Path
import argparse, subprocess, shutil, plistlib, zipfile, json, os, hashlib, struct, tempfile

root = Path(__file__).resolve().parent.parent
p = argparse.ArgumentParser()
p.add_argument('--output', type=Path, required=True)
p.add_argument('--profiles', type=Path, required=True)
p.add_argument('--donor-ipa', type=Path, help='Official HollowLoader-Builder-Unsigned.ipa to supply libHollowToolchain.dylib and base libShim_*.dylib')
p.add_argument('--trollstore', action='store_true', help='Sign binaries with TrollStore extended-memory entitlements and emit .tipa')
p.add_argument('--toolchain-library', type=Path)
p.add_argument('--builder-support-app', type=Path)
p.add_argument('--silksong-support-app', type=Path)
p.add_argument('--identity')
p.add_argument('--provision', type=Path)
p.add_argument('--bundle-id', default='com.example.hollowbuilder')
a = p.parse_args()

builder_root = a.profiles.resolve().parent
out = a.output.expanduser().resolve()
out.mkdir(parents=True, exist_ok=True)
app = out / 'HollowLoader.app'
if app.exists():
    shutil.rmtree(app)
app.mkdir()
(app / 'Profiles').mkdir()

for target, origin in [
    ('hollow-knight-native.json', 'hk-all-native-imports.json'),
    ('hollow-knight-mono-imports.json', 'hk-mono-imports.json'),
    ('silksong-native.json', 'sk-all-native-imports.json'),
    ('silksong-mono-imports.json', 'sk-mono-imports.json'),
    ('compiler-adaptations.json', 'compiler-adaptations.json'),
    ('type-bridge-guard.json', 'type-bridge-guard.json'),
]:
    shutil.copy2(root / 'Toolchain' / origin, app / 'Profiles' / target)

for game in ['hollow-knight', 'silksong']:
    shutil.copy2(a.profiles / game / 'manifest.json', app / 'Profiles' / (game + '.json'))

# Compile HollowLoader binary from modified Sources/
subprocess.run([
    'xcrun', '--sdk', 'iphoneos', 'clang', '-O2', '-target', 'arm64-apple-ios17.0',
    '-fobjc-arc', '-Wno-deprecated-declarations',
    '-framework', 'UIKit', '-framework', 'Foundation', '-framework', 'UniformTypeIdentifiers',
    '-framework', 'QuartzCore', '-framework', 'CoreGraphics', '-lz', '-lbz2', '-lcompression',
    '-Wl,-rpath,@executable_path/Frameworks',
    *[str(f) for f in sorted((root / 'Sources').glob('*.m'))],
    str(root / 'Vendor/lz4/lz4.c'), str(root / 'Vendor/lz4/lz4hc.c'),
    '-o', str(app / 'HollowLoader')
], check=True)

info = {
    'CFBundleExecutable': 'HollowLoader',
    'CFBundleIdentifier': a.bundle_id,
    'CFBundleName': 'Hollow Builder',
    'CFBundleDisplayName': 'Hollow Builder',
    'CFBundlePackageType': 'APPL',
    'CFBundleVersion': '5',
    'CFBundleShortVersionString': '1.1.0',
    'CFBundleSupportedPlatforms': ['iPhoneOS'],
    'MinimumOSVersion': '17.0',
    'UIDeviceFamily': [1, 2],
    'UILaunchScreen': {},
    'UIFileSharingEnabled': True,
    'LSSupportsOpeningDocumentsInPlace': True,
    'UISupportedInterfaceOrientations': [
        'UIInterfaceOrientationPortrait',
        'UIInterfaceOrientationLandscapeLeft',
        'UIInterfaceOrientationLandscapeRight',
    ],
    'UIApplicationSceneManifest': {
        'UIApplicationSupportsMultipleScenes': False,
        'UISceneConfigurations': {
            'UIWindowSceneSessionRoleApplication': [{
                'UISceneConfigurationName': 'Loader',
                'UISceneDelegateClassName': 'HLSceneDelegate',
            }]
        }
    }
}

donor_tmp = None
if a.donor_ipa:
    donor_tmp = Path(tempfile.mkdtemp(prefix='hl-donor-'))
    with zipfile.ZipFile(a.donor_ipa) as z:
        z.extractall(donor_tmp)
    donor_app = donor_tmp / 'Payload/HollowLoader.app'
    donor_support = donor_app / 'BuilderSupport'
    if not donor_support.is_dir():
        raise SystemExit('Donor IPA does not contain Payload/HollowLoader.app/BuilderSupport')
    support = app / 'BuilderSupport'
    shutil.copytree(donor_support, support)
    # Replace CompilerRunner with freshly compiled HollowLoader
    shutil.copy2(app / 'HollowLoader', support / 'CompilerRunner')
    # Rebuild libHLCompilerMemory.dylib from source
    memory = support / 'CompilerFrameworks/libHLCompilerMemory.dylib'
    subprocess.run([
        'xcrun', '--sdk', 'iphoneos', 'clang', '-O2', '-target', 'arm64-apple-ios17.0', '-dynamiclib',
        str(root / 'Toolchain/CompilerMemory.c'),
        '-Wl,-install_name,@rpath/libHLCompilerMemory.dylib',
        '-Wl,-reexport_library,' + str(support / 'CompilerFrameworks/libShim_libSystem.dylib'),
        '-o', str(memory)
    ], check=True)
    # Rebuild Silksong libShim_AppKit.dylib with our console-like controller/touch overrides
    sk = support / 'Games/silksong'
    shutil.copy2(memory, sk / 'CompilerFrameworks/libHLCompilerMemory.dylib')
    overrides = builder_root / 'profiles/silksong/converter/shim/overrides'
    cmd = [
        'xcrun', '--sdk', 'iphoneos', 'clang', '-O2', '-target', 'arm64-apple-ios17.0',
        '-fobjc-arc', '-dynamiclib', '-install_name', '@rpath/libShim_AppKit.dylib',
        '-Wno-incompatible-library-redeclaration', '-Wno-arc-performSelector-leaks',
    ]
    for fw in ['Foundation', 'UIKit', 'QuartzCore', 'CoreGraphics', 'Metal', 'GameController', 'AVFoundation', 'AudioToolbox']:
        cmd += ['-framework', fw]
    cmd += [
        '-Wl,-reexport_framework,UIKit',
        str(root / 'Support/SilksongAppKitStubs.m'),
        *[str(f) for f in sorted(overrides.glob('AppKit*.m')) if f.name != 'AppKit_UnitySizedDelete.m'],
        '-o', str(sk / 'GameFrameworks/libShim_AppKit.dylib')
    ]
    subprocess.run(cmd, check=True)
    # Rebuild SilksongTypeBridge.s
    subprocess.run([
        'xcrun', '--sdk', 'iphoneos', 'clang', '-O2', '-target', 'arm64-apple-ios17.0',
        '-S', str(root / 'Toolchain/SilksongTypeBridge.c'), '-o', str(sk / 'SilksongTypeBridge.s')
    ], check=True)
    # Update GameBase.plist with SHIMBoundedReservations=True for 4GB RAM devices
    for plist_path in [support / 'GameBase.plist', sk / 'GameBase.plist']:
        if plist_path.is_file():
            baseInfo = plistlib.loads(plist_path.read_bytes())
            baseInfo.update(
                CADisableMinimumFrameDurationOnPhone=True,
                SKFrameRateOptions=True,
                SHIMBoundedReservations=True,
                GCSupportedGameControllers=[{'ProfileName': 'ExtendedGamepad'}],
                GCSupportsControllerUserInteraction=True,
                GCSupportsGameMode=True,
            )
            plist_path.write_bytes(plistlib.dumps(baseInfo))
    shutil.copy2(root / 'Support/entitlements-trollstore.plist', support / 'TrollStoreEntitlements.plist')
    shutil.copy2(root / 'Support/entitlements-trollstore.plist', sk / 'TrollStoreEntitlements.plist')
    info['HLBuilderSupportAvailable'] = True
elif a.builder_support_app:
    if not a.toolchain_library:
        raise SystemExit('Builder support requires --toolchain-library')
    support = app / 'BuilderSupport'
    (support / 'GameFrameworks').mkdir(parents=True)
    (support / 'CompilerFrameworks').mkdir()
    for source in sorted((a.builder_support_app / 'Frameworks').glob('libShim_*.dylib')):
        shutil.copy2(source, support / 'GameFrameworks' / source.name)
    for name in ['libShim_Foundation.dylib', 'libShim_libSystem.dylib']:
        shutil.copy2(a.builder_support_app / 'Frameworks' / name, support / 'CompilerFrameworks' / name)
    memory = support / 'CompilerFrameworks/libHLCompilerMemory.dylib'
    subprocess.run([
        'xcrun', '--sdk', 'iphoneos', 'clang', '-O2', '-target', 'arm64-apple-ios17.0', '-dynamiclib',
        str(root / 'Toolchain/CompilerMemory.c'),
        '-Wl,-install_name,@rpath/libHLCompilerMemory.dylib',
        '-Wl,-reexport_library,' + str(support / 'CompilerFrameworks/libShim_libSystem.dylib'),
        '-o', str(memory)
    ], check=True)
    shutil.copy2(a.toolchain_library, support / 'CompilerFrameworks/libHollowToolchain.dylib')
    shutil.copy2(a.builder_support_app / 'Mac/Contents/Resources/Data/Managed/HKInputBridge.dll', support / 'HKInputBridge.dll')
    shutil.copytree(builder_root / 'assets/hollow-knight', support / 'SilksongControls')
    baseInfo = plistlib.loads((builder_root / 'profiles/hollow-knight/converter/shim/Info-ios.plist').read_bytes())
    baseInfo.update(
        CADisableMinimumFrameDurationOnPhone=True, SKFrameRateOptions=True, SHIMMacRoot='Mac',
        SHIMBlockNetwork=True, SHIMBoundedReservations=True, SHIMControllerReplay=False,
        SHIMPathRedirects={}, MetalHudEnabled=False,
        GCSupportedGameControllers=[{'ProfileName': 'ExtendedGamepad'}],
        GCSupportsControllerUserInteraction=True, GCSupportsGameMode=True,
        UISupportedInterfaceOrientations=['UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight'],
    )
    (support / 'GameBase.plist').write_bytes(plistlib.dumps(baseInfo))
    shutil.copy2(app / 'HollowLoader', support / 'CompilerRunner')
    shutil.copy2(root / 'Support/entitlements-trollstore.plist', support / 'TrollStoreEntitlements.plist')
    info['HLBuilderSupportAvailable'] = True
    if a.silksong_support_app:
        sk = support / 'Games/silksong'
        (sk / 'GameFrameworks').mkdir(parents=True)
        (sk / 'CompilerFrameworks').mkdir()
        for source in sorted((a.silksong_support_app / 'Frameworks').glob('libShim_*.dylib')):
            shutil.copy2(source, sk / 'GameFrameworks' / source.name)
        overrides = builder_root / 'profiles/silksong/converter/shim/overrides'
        cmd = [
            'xcrun', '--sdk', 'iphoneos', 'clang', '-O2', '-target', 'arm64-apple-ios17.0',
            '-fobjc-arc', '-dynamiclib', '-install_name', '@rpath/libShim_AppKit.dylib',
            '-Wno-incompatible-library-redeclaration', '-Wno-arc-performSelector-leaks',
        ]
        for fw in ['Foundation', 'UIKit', 'QuartzCore', 'CoreGraphics', 'Metal', 'GameController', 'AVFoundation', 'AudioToolbox']:
            cmd += ['-framework', fw]
        cmd += [
            '-Wl,-reexport_framework,UIKit',
            str(root / 'Support/SilksongAppKitStubs.m'),
            *[str(f) for f in sorted(overrides.glob('AppKit*.m')) if f.name != 'AppKit_UnitySizedDelete.m'],
            '-o', str(sk / 'GameFrameworks/libShim_AppKit.dylib')
        ]
        subprocess.run(cmd, check=True)
        for name in ['libShim_Foundation.dylib', 'libShim_libSystem.dylib']:
            shutil.copy2(a.silksong_support_app / 'Frameworks' / name, sk / 'CompilerFrameworks' / name)
        shutil.copy2(memory, sk / 'CompilerFrameworks/libHLCompilerMemory.dylib')
        shutil.copytree(builder_root / 'assets/silksong', sk / 'SilksongControls')
        shutil.copy2(support / 'GameBase.plist', sk / 'GameBase.plist')
        shutil.copy2(root / 'Support/entitlements-trollstore.plist', sk / 'TrollStoreEntitlements.plist')
        subprocess.run([
            'xcrun', '--sdk', 'iphoneos', 'clang', '-O2', '-target', 'arm64-apple-ios17.0',
            '-S', str(root / 'Toolchain/SilksongTypeBridge.c'), '-o', str(sk / 'SilksongTypeBridge.s')
        ], check=True)

for size, name in [(120, 'AppIcon60x60@2x.png'), (180, 'AppIcon60x60@3x.png'), (1024, 'AppIcon1024.png')]:
    subprocess.run(['sips', '-z', str(size), str(size), str(root / 'Assets/BuilderIcon1024.png'), '--out', str(app / name)], check=True, capture_output=True)
info['CFBundleIcons'] = {'CFBundlePrimaryIcon': {'CFBundleIconFiles': ['AppIcon60x60']}}
notices = app / 'Notices'
notices.mkdir()
shutil.copy2(root / 'LICENSE', notices / 'MIT-LICENSE.txt')
shutil.copy2(root / 'Toolchain/LLVM-LICENSE.txt', notices / 'LLVM-LICENSE.txt')
shutil.copy2(root / 'Vendor/lz4/LICENSE', notices / 'LZ4-LICENSE.txt')
shutil.copytree(root / 'Assets/Branding', app / 'Branding')
(app / 'Info.plist').write_bytes(plistlib.dumps(info))

ent_file = root / 'Support/entitlements-trollstore.plist'
for f in app.rglob('*'):
    if f.is_file():
        with f.open('rb') as handle:
            magic = handle.read(4)
        if magic == b'\xcf\xfa\xed\xfe':
            if a.trollstore and f.name in ('HollowLoader', 'CompilerRunner'):
                subprocess.run(['codesign', '-f', '-s', '-', '--entitlements', str(ent_file), str(f)], check=True, capture_output=True)
            else:
                subprocess.run(['codesign', '-f', '-s', '-', str(f)], check=True, capture_output=True)

if donor_tmp:
    shutil.rmtree(donor_tmp, ignore_errors=True)

ext = 'tipa' if a.trollstore else 'ipa'
ipa_name = f'HollowBuilder-TrollStore.{ext}' if a.trollstore else 'HollowLoader-Builder-Unsigned.ipa'
ipa = out / ipa_name
with zipfile.ZipFile(ipa, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for f in app.rglob('*'):
        if f.is_file():
            z.write(f, 'Payload/HollowLoader.app/' + f.relative_to(app).as_posix())
with zipfile.ZipFile(ipa) as z:
    assert z.testzip() is None
print(json.dumps({'package': str(ipa), 'bytes': ipa.stat().st_size, 'trollstore': bool(a.trollstore)}), flush=True)
