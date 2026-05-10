# Phase 1 trace-capture runbook

**Goal:** prove (or refute) that the `recv_loop` in `drivers/ude/wsk_receive.cpp`
is the bottleneck causing the 5-7s-up / 30s-stall MBIM cycle.

The patched driver (this branch, `phase1-instrumentation`) emits two timing lines
per recv-loop iteration via the existing FLAG_WSK WPP channel:

```
[phase1.a] iter=N  seq=S  hdr_us=A  payload_us=B
[phase1.b] iter=N  submit_us=C  complete_us=D  total_us=E
```

If `total_us` is consistently > 2000 under MBIM load (and > 200 even at idle),
the synchronous recv loop is the bottleneck. Phase 2 then rewrites it to use a
WinDivert-style async pool.

## Prereqs

- Spare physical PC running Windows 11 Pro (`bcdedit /set testsigning on` + reboot).
- Patched driver built via `build.cmd` from this branch on your dev PC.
- The MiFi 8000 (or equivalent MBIM device) attached to the PC running
  `usbipd-win` server (your daily-driver / customer PC).
- Vultr SSH tunnel up between server and test PC.
- WinDbg + tracelog.exe installed on the test PC. Both ship in the Windows
  SDK Debugging Tools — they're already installed alongside the EWDK on the dev
  PC, but the test PC needs them separately. Quick install:

  ```powershell
  winget install --id Microsoft.WinDbg --silent
  ```

## 1 — Install the patched driver on the test PC

On dev PC, copy the freshly-built drivers to a flash drive or share:

```
x64\Release\usbip2_ude.sys
x64\Release\usbip2_ude.inf
x64\Release\usbip2_ude\usbip2_ude.cat
x64\Release\usbip2_ude\usbip2_ude.cer
x64\Release\usbip2_filter.sys
x64\Release\usbip2_filter.inf
x64\Release\usbip2_filter\usbip2_filter.cat
x64\Release\usbip2_filter\usbip2_filter.cer
```

On the test PC (admin shell), import the test-signing certs first:

```powershell
certutil -addstore -f Root usbip2_ude.cer
certutil -addstore -f TrustedPublisher usbip2_ude.cer
certutil -addstore -f Root usbip2_filter.cer
certutil -addstore -f TrustedPublisher usbip2_filter.cer
```

Uninstall any existing usbip-win2 install:

```powershell
pnputil /enum-drivers | Select-String -Pattern 'usbip2|vhci_ude' -Context 0,3
# For each matching OEM*.inf, run:
pnputil /delete-driver oemNN.inf /uninstall /force
```

Install the new ones:

```powershell
pnputil /add-driver usbip2_ude.inf /install
pnputil /add-driver usbip2_filter.inf /install
```

Then bring up the virtual host controller:

```powershell
devnode.exe install usbip2_ude.inf root\usbip2_ude
```

(Use the matching `devnode.exe` from `x64\Release\`.)

## 2 — Start the trace before connecting the MBIM device

```powershell
mkdir C:\trace -Force
$guid = '#ed18c9c5-8322-48ae-bf78-d01d898a1562'
# FLAG_WSK = bit 4 = 0x10. Level 5 = TRACE_LEVEL_VERBOSE (the level TraceWSK uses).
tracelog.exe -start tuhPhase1 -guid $guid -level 5 -flag 0x10 -f C:\trace\phase1.etl
```

Verify the session is active:

```powershell
tracelog.exe -l | Select-String tuhPhase1
```

## 3 — Reproduce the failure

1. On the server PC: `usbipd attach --auto` for the MiFi 8000 (or equivalent).
2. On the test PC: `usbip.exe attach -r 127.0.0.1 -b <busid>` (over the SSH
   tunnel as you've been doing).
3. Wait until the device flaps. Should take 5-7s before the first detach,
   then the 30s pause, then the next attach. **Capture at least 3 full
   cycles (~2 minutes total).**

## 4 — Stop + decode the trace

```powershell
tracelog.exe -stop tuhPhase1

# Decode to text. Need the .pdb in the same dir as the .etl OR specify -p
# pointing at the .tmh-generating PDB (usbip2_ude.pdb from the same build).
tracefmt.exe C:\trace\phase1.etl -p C:\path\to\usbip2_ude.pdb -o C:\trace\phase1.txt
```

If `tracefmt` doesn't resolve symbols, generate a TMF file from the PDB and
pass it explicitly:

```powershell
tracepdb.exe -f C:\path\to\usbip2_ude.pdb -p C:\trace\tmf
tracefmt.exe C:\trace\phase1.etl -p C:\trace\tmf -o C:\trace\phase1.txt
```

The `phase1.txt` file is what we analyze. Send the first ~10000 lines of it
back here; that's enough to characterise the timing distribution across a
full attach → flap → reattach cycle.

## 5 — Quick sanity check (before sending the full trace)

```powershell
# Count iterations and inspect the timing distribution
Get-Content C:\trace\phase1.txt | Select-String '\[phase1\.b\]' |
  ForEach-Object {
    if ($_ -match 'total_us=(\d+)') { [int]$Matches[1] }
  } |
  Measure-Object -Min -Max -Average -Sum |
  Format-List Count, Minimum, Maximum, Average
```

If `Average` is near 0 (under a few hundred) and `Maximum` is also under 2000,
the bottleneck is NOT in the recv_loop and we need to look elsewhere. If
`Maximum` blows past 2000 (especially right before each flap), Phase 2 is
correctly aimed.

## What to do with the result

- **Hypothesis confirmed (avg or max total_us large under MBIM load)** →
  proceed to Phase 2 (recv-loop async refactor). I'll write that branch.
- **Hypothesis refuted (timings stay small even during the flap)** →
  the bottleneck is elsewhere. Most likely candidates next:
  - `device_ioctl.cpp` `send_lock` contention (instrument the same way)
  - Application-layer heartbeat / per-recv timeout firing at 30s mark
  - Server-side `usbipd-win` issuing UNLINKs we're misinterpreting

## File references

- Patch: `drivers/ude/wsk_receive.cpp`, `recv_loop()` ~line 670, `Phase1Iter` struct above it
- Build helper: `build.cmd` in repo root
- Trace GUID: `ed18c9c5-8322-48ae-bf78-d01d898a1562` (from `drivers/ude/trace.h`)
- WPP flag bits: `FLAG_GENERAL=0x01 FLAG_USBIP=0x02 FLAG_URB=0x04 FLAG_DBG=0x08 FLAG_WSK=0x10`
