# Pre-registration: the pid-posted pointer rung (ADR 0008 amendment candidate)

**Status: REGISTERED 2026-11-21, RUN BLOCKED — session locked at run time**
(loginwindow frontmost; SCK window capture refuses while locked — itself a
new measured row in the ADR 0009 background matrix). The probe scripts in
this directory execute as-is once the session is unlocked and Safari holds
the pub.dev admin form. Owner presence required (session unlock is
authentication — never automated).

## Freeze (the target state, verified before any arm)

- Safari running in background (`com.apple.Safari`, measured pid 48987 at
  registration; re-read at run time), NOT frontmost.
- The pub.dev admin settings form visible in the Safari window
  (verified by `step2_capture_probe.py`'s PNG — the ADR 0009 receipt
  showed this exact page signed in).
- Resident serve: the AOT bundle
  `pkgs/universal_automation_toolkit/build/cli/macos_arm64/bundle`
  (2026-11-21 build, zero-activation law included) over
  `serve --os`, driven stdio by `mcp_stdio.py`.

## Gates (all must hold for a PASS)

| Gate | Check | Tool |
|---|---|---|
| G1 frontmost unchanged | `automation_list_apps` before/after each arm: Safari `active:false` and the same frontmost pid throughout | list_apps |
| G2 act receipt | every arm returns `ok:true` (or a typed refusal — never silent) | act receipts |
| G3 pixel/state effect | SCK PNG before/after differs exactly in the field region (caret/selection/typed char), no navigation, no layout shift elsewhere | burst diff by eye + byte hash |
| G4 revert | after arm 2 the typed char is removed (select-all + delete); the form is back to its frozen state, nothing submitted | final PNG == freeze PNG (modulo caret) |

## Arms

- **Arm 1 — pointer**: `automation_act`
  `clickAt` at the admin form's first text field, window-local
  coordinates read from the freeze PNG, `pixelInjection: true`
  (pid-scoped pointer injection — the rung ADR 0008 deferred), app
  anchor `com.apple.Safari`. Effect: the field gains focus (caret).
- **Arm 2 — keyboard**: `automation_act` `type` with text `x` (single
  char, pid-posted keyboard — proven bg-TextEdit 2026-10-12, unproven
  for a background browser until now), same anchor. Effect: `x` appears
  in the focused field. Revert: `key` cmd+a, then delete — field empty.

## Success criterion

Both arms PASS G1–G4 → the pid-posted pointer rung is REAL for
background browsers: record the amendment in ADR 0008 (background
matrix gains "pointer: proven") and the lens's agent-presence pointers
gain a real coordinate source. Any arm failing G1 (activation!) or G3
(no effect) → the rung stays closed for that vector; record which link
broke (event posted but ignored? field not focused? capture blind?).

## Registration receipts (gate 0, 2026-11-21 ~06:55 local)

- Serve up: `automation_list_apps` → 115 apps.
- Safari row: `{"pid": 48987, "name": "Safari",
  "bundleId": "com.apple.Safari", "active": false, "hidden": false}` —
  background, as frozen.
- Frontmost: `loginwindow` (pid 414) — LOCKED SESSION; run deferred.
- SCK capture attempt under lock: `protocol: screenshot failed` —
  **ScreenCaptureKit refuses window capture while the session is
  locked**. This extends the ADR 0009 background matrix: SCK observes
  background windows but NOT a locked session.

## Run procedure

```
python3 -I step1_tcc_gate.py        # gates + Safari row (must show unlocked)
python3 -I step2_capture_probe.py   # freeze PNG (verify admin form by eye)
# then the arm scripts (arms.py) — pre-registered, one run, no retries
```

Honest constraints: no form submission, single-char typed and reverted,
no activation anywhere, the serve never spawns safaridriver.
