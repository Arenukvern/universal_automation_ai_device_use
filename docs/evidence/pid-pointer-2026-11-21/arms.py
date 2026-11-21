"""The pre-registered arms — one run, no retries (ADR discipline).

Run ONLY after step1 shows an unlocked session and step2's freeze PNG
verifies the pub.dev admin form. Coordinates are read from the freeze
PNG at run time (the field's window-local pixel position, recorded in
run-verdict.md before the arms fire).
"""
import sys, json
sys.path.insert(0, '/tmp/uatk_pointer_exp')
from mcp_stdio import Serve

BIN = ('/Users/antonio/xs/universal_automation_ai_device_use/pkgs/'
       'universal_automation_toolkit/build/cli/macos_arm64/bundle/bin/'
       'universal_automation')

def arms(field_xy):
    s = Serve([BIN, 'serve', '--os'])
    s.initialize()
    anchor = {'app': {'bundleId': 'com.apple.Safari'}}
    receipts = {}

    def frontmost():
        apps = s.tool('automation_list_apps', {})
        return [(a.get('pid'), a.get('name')) for a in apps.get('apps', [])
                if a.get('active')]

    receipts['frontmost_before'] = frontmost()

    # Arm 1 — pointer (pixel injection, pid-scoped)
    receipts['arm1_clickAt'] = s.tool('automation_act', {
        **anchor, 'action': 'clickAt', 'x': field_xy[0], 'y': field_xy[1],
        'pixelInjection': True,
    })
    receipts['frontmost_after_arm1'] = frontmost()

    # Arm 2 — keyboard (pid-posted), one char
    receipts['arm2_type'] = s.tool('automation_act', {
        **anchor, 'action': 'type', 'text': 'x',
    })
    receipts['frontmost_after_arm2'] = frontmost()

    # G4 revert: select-all + delete, never submit
    receipts['revert_select_all'] = s.tool('automation_act', {
        **anchor, 'action': 'key', 'key': 'a', 'modifiers': ['meta'],
    })
    receipts['revert_delete'] = s.tool('automation_act', {
        **anchor, 'action': 'key', 'key': 'delete',
    })
    receipts['frontmost_final'] = frontmost()

    print(json.dumps(receipts, indent=1)[:4000])
    s.close()

if __name__ == '__main__':
    # field_xy placeholder — the run verdict records the real value first.
    arms((int(sys.argv[1]), int(sys.argv[2])))
