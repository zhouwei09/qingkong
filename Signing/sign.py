"""Local signing for this Mac only. Never include .signing in the app or source control."""
import os, re, subprocess as sp, sys, tempfile
from pathlib import Path
os.umask(0o077)
root=Path(__file__).resolve().parent.parent
store=root/'.signing'
store.mkdir(mode=0o700,exist_ok=True)
key=store/'device.blob'
cert=store/'leaf.pem'
p12=store/'signer.p12'
pin=root/'Signing/leaf.sha1'
def run(*args, **kw):
    return sp.run(args,check=True,stdout=sp.PIPE,**kw).stdout
if len(sys.argv)!=2:raise SystemExit('Pass the staged app bundle to sign.')
bundle=Path(sys.argv[1]).resolve()
if not bundle.is_relative_to(root/'build') or bundle.name!='轻控.app':raise SystemExit('Expected staged QingKong app.')
init=not any(f.exists() for f in (key,cert,p12))
if init and pin.exists():raise SystemExit('Restore .signing. Refusing to rotate the signing identity silently.')
password=run(root/'build/keychain-key','init' if init else 'use',key)
if not re.fullmatch(b'[a-f0-9]{64}',password):raise SystemExit('Signing key unavailable')
if init:
    with tempfile.TemporaryDirectory(dir=root/'build') as tmp:
        rsa=Path(tmp)/'encrypted.pem'
        run('/usr/bin/openssl','req','-new','-x509','-sha256','-days','3650','-newkey','rsa:3072',
            '-config',root/'Signing/identity.cnf','-keyout',rsa,'-out',cert,'-passout','stdin',
            input=password+b'\n',stderr=sp.DEVNULL)
        run('/usr/bin/openssl','pkcs12','-export','-inkey',rsa,'-in',cert,'-out',p12,'-passin','stdin','-passout','stdin',
            input=(password+b'\n')*2)
fp=run('/usr/bin/openssl','x509','-in',cert,'-fingerprint','-sha1','-noout').decode().strip().split('=')[-1].replace(':','')
if not re.fullmatch('[A-F0-9]{40}',fp):raise SystemExit('Invalid certificate')
if pin.exists() and pin.read_text().strip()!=fp:raise SystemExit('Unexpected signing identity')
req='identifier "local.zhou.qingkong" and certificate leaf = H"'+fp+'"'
rules=root/'build/signing.req'
run('/usr/bin/csreq','-r','=designated => '+req,'-b',rules)
run(root/'build/sign-local',p12,rules,bundle,input=password)
run('/usr/bin/codesign','--verify','--strict','-R','='+req,bundle)
if not pin.exists():pin.write_text(fp+'\n')
print('Verified local signing identity:',fp)
