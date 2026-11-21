import sys, json
sys.path.insert(0, '/tmp/uatk_pointer_exp')
from mcp_stdio import Serve

BIN = '/Users/antonio/xs/universal_automation_ai_device_use/pkgs/universal_automation_toolkit/build/cli/macos_arm64/bundle/bin/universal_automation'
s = Serve([BIN, 'serve', '--os'])
s.initialize()

apps = s.tool('automation_list_apps')
total = len(apps.get('apps', []))
safari = [a for a in apps.get('apps', [])
          if 'safari' in str(a.get('bundleId', '')).lower()
          or a.get('name') == 'Safari']
print('STEP1 apps_total=%d' % total)
print('STEP1 safari=%s' % json.dumps(safari))
front = [a for a in apps.get('apps', []) if a.get('active')]
print('STEP1 frontmost=%s' % json.dumps(front))
s.close()
