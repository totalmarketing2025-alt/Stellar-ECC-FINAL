"""Build the Android emulator's local control API from a pinned Google schema."""
import hashlib
from pathlib import Path
from urllib.request import urlopen
import grpc_tools
from grpc_tools import protoc

schema = 'https://raw.githubusercontent.com/google/android-emulator-webrtc/ccf3c3223dc95d13c9d34ecc3be7cf8956dcb2a6/proto/emulator_controller.proto'
with urlopen(schema, timeout=25) as response:
    data = response.read().replace(b'\r\n', b'\n')
if hashlib.sha256(data).hexdigest() != '1d62c6bcad5f06621f90ec2bf26c661ba769ccd0f1416b5314d25a68e04eee5f':
    raise ValueError('Unexpected emulator API schema')
proto = Path('qa/emulator_controller.proto')
proto.write_bytes(data)
raise SystemExit(protoc.main(['protoc', '-I'+str(Path(grpc_tools.__file__).parent/'_proto'),
    '-Iqa', '--python_out=qa', '--grpc_python_out=qa', str(proto)]))
