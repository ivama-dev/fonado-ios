"""Read-only validation of an iPhone build and its embedded Odoo extension."""
from pathlib import Path
import argparse,plistlib,subprocess
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('app',type=Path)
p.add_argument('--signed',action='store_true')
args=p.parse_args()
app=args.app
ext=app/'Extensions/OdooContacts.appex'
with (app/'Info.plist').open('rb') as f: host=plistlib.load(f)
with (ext/'Info.plist').open('rb') as f: provider=plistlib.load(f)
for k in ('CFBundleShortVersionString','CFBundleVersion'): assert host[k]==provider[k],k
assert host['MinimumOSVersion']=='17.0' and provider['MinimumOSVersion']=='18.0'
assert provider['CFBundleDisplayName']=='Fonado · Odoo'
assert provider['CFBundlePackageType']=='XPC!'
assert provider['CFBundleIdentifier']==host['CFBundleIdentifier']+'.odoo'=='ai.fonado.ios.odoo'
assert provider['EXAppExtensionAttributes']['EXExtensionPointIdentifier']=='com.apple.contact.provider.extension'
assert not any(x in provider for x in ('NSContactsUsageDescription','NSExtension','UIBackgroundModes'))
assert (ext/'PrivacyInfo.xcprivacy').is_file()
assert (ext/provider['CFBundleExecutable']).is_file()
print('PASS: Odoo contact provider embedded in Extensions, host iOS 17, extension iOS 18, matching app and extension versions',provider['CFBundleShortVersionString'],provider['CFBundleVersion'])
if args.signed:
    for bundle in (app,ext):
        ent=plistlib.loads(subprocess.check_output(['codesign','-d','--entitlements','-','--xml',str(bundle)],stderr=subprocess.DEVNULL))
        assert 'group.ai.fonado.ios.odoo' in ent['com.apple.security.application-groups']
        assert ent['application-identifier'].endswith('.'+('ai.fonado.ios.odoo' if bundle==ext else 'ai.fonado.ios'))
        if bundle==ext:
            assert not set(ent).intersection({'aps-environment','com.apple.developer.siri','com.apple.developer.carplay-communication'})
    print('PASS: signed App Group, correct identifiers, no push/Siri/CarPlay entitlement for provider')
