import sys, json, base64
sys.path.insert(0, '/tmp/uatk_pointer_exp')
from mcp_stdio import Serve

BIN = '/Users/antonio/xs/universal_automation_ai_device_use/pkgs/universal_automation_toolkit/build/cli/macos_arm64/bundle/bin/universal_automation'
s = Serve([BIN, 'serve', '--os'])
s.initialize()

out = s.tool('automation_screenshot', {
    'app': {'bundleId': 'com.apple.Safari'},
    'path': '/tmp/uatk_pointer_exp/safari_freeze.png',
    'maxPx': 1280,
    'image': False,
})
print('STEP2 keys=%s' % sorted(out.keys()))
print('STEP2 ok=%s surface=%s' % (out.get('ok'), out.get('surface')))
if 'error' in out:
    print('STEP2 error=%s' % json.dumps(out['error'])[:300])
s.close()
