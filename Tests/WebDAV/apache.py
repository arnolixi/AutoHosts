import base64
import getpass
import grp
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from urllib.request import urlopen
from urllib.error import HTTPError, URLError


def certificate(root):
    key, pem = root / "key.pem", root / "cert.pem"
    config = root / "cert.cnf"
    config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=v3\n"
                      "[dn]\nCN=AutoHosts loopback\n[v3]\nsubjectAltName=IP:127.0.0.1\n"
                      "basicConstraints=critical,CA:TRUE\n")
    subprocess.run(["/usr/bin/openssl", "req", "-new", "-x509", "-nodes", "-sha256", "-days", "2",
                    "-newkey", "rsa:2048", "-config", str(config), "-keyout", str(key), "-out", str(pem)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem.read_text())).hexdigest()


def verify(conf, endpoint, binary, arguments, env, context):
    server = subprocess.Popen(["/usr/sbin/httpd", "-X", "-f", str(conf)], stdout=subprocess.DEVNULL)
    try:
        for _ in range(70):
            if server.poll() is not None:
                log = conf.parent / "error.log"
                raise SystemExit(log.read_text() if log.exists() else "server exited")
            try: urlopen(endpoint + "AutoHosts.json", timeout=1, context=context)
            except HTTPError as e:
                if e.code == 401: break
            except URLError: pass
            time.sleep(.06)
        else: raise SystemExit("local WebDAV did not start")
        subprocess.run([str(binary), *arguments], check=True, timeout=100, env=env)
    finally:
        if server.poll() is None:
            server.terminate()
            server.wait(timeout=10)


with tempfile.TemporaryDirectory(prefix="autohosts-dav-") as dirname:
    root = Path(dirname)
    www = root / "www"
    www.mkdir()
    (www / "webdav").mkdir()
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    accounts = root / "users"
    accounts.write_text("dav-fixture:{SHA}" + base64.b64encode(hashlib.sha1(b"fixture-password").digest()).decode() + "\n")
    modules = ["mpm_prefork", "unixd", "authn_core", "authn_file", "authz_core", "authz_user", "auth_basic", "dav", "dav_fs"]
    no_tag = "--no-etag" in sys.argv
    tls = "--tls" in sys.argv
    if no_tag: modules.append("headers")
    if tls: modules.append("ssl")
    env = os.environ.copy()
    if tls: env["AUTOHOSTS_TEST_CERT_SHA256"] = certificate(root)
    conf = root / "httpd.conf"
    conf.write_text("\n".join(f"LoadModule {name}_module /usr/libexec/apache2/mod_{name}.so" for name in modules) + f'''
ServerRoot "{root}"
DefaultRuntimeDir "{root}"
KeepAlive Off
PidFile "{root}/httpd.pid"
Listen 127.0.0.1:{port}
ServerName 127.0.0.1
User {getpass.getuser()}
Group {grp.getgrgid(os.getgid()).gr_name}
ErrorLog "{root}/error.log"
DavLockDB "{root}/locks"
DocumentRoot "{www}"
<Directory "{www}">
    Dav On
    {'Header unset ETag' if no_tag else ''}
    AuthType Basic
    AuthName "AutoHosts test"
    AuthUserFile "{accounts}"
    Require valid-user
</Directory>
''')
    if tls:
        with conf.open("a") as f:
            f.write(f'SSLEngine on\nSSLCertificateFile "{root}/cert.pem"\nSSLCertificateKeyFile "{root}/key.pem"\n')
    # Run URLSession in an application bundle with the production transport settings.
    bundle = root / "DAVFixture.app" / "Contents"
    binary = bundle / "MacOS" / "DAVFixture"
    binary.parent.mkdir(parents=True)
    shutil.copy2(".build/dav-tests", binary)
    info = plistlib.loads(Path("Resources/Info.plist").read_bytes())
    info.update(CFBundleIdentifier="local.autohosts.test.dav", CFBundleExecutable=binary.name)
    (bundle / "Info.plist").write_bytes(plistlib.dumps(info))
    endpoint = f"{'https' if tls else 'http'}://127.0.0.1:{port}/"
    for address in [endpoint + "webdav", endpoint.rstrip("/")]:
        verify(conf, endpoint, binary, ["--loopback-no-etag" if no_tag else "--loopback", address], env,
               ssl.create_default_context(cafile=root / "cert.pem") if tls else None)
    assert (www / "autohosts/AutoHosts.json").is_file()
    assert not (www / "AutoHosts.json").exists()
    assert (www / "webdav/autohosts/AutoHosts.json").is_file()
    assert (www / "webdav/办公 网络/mac/AutoHosts.json").is_file()
    assert not (www / "webdav/AutoHosts.json").exists()
    if tls:
        old = env["AUTOHOSTS_TEST_CERT_SHA256"]
        new = certificate(root)
        verify(conf, endpoint, binary, ["--rotated-tls", endpoint, old, new], env,
               ssl.create_default_context(cafile=root / "cert.pem"))
