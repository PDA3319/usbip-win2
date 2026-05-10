# Phase 2 design — async-pool recv refactor

## What Phase 1 proved

Captured with the ETW probes from `phase1-instrumentation`, MiFi 8000 over Vultr SSH tunnel, 3-minute window:

| Sub-phase | avg | max | budget at 500 URB/sec |
|---|---|---|---|
| **`recv_usbip_header`** | **464 ms** | **688 ms** | 2 ms — **232× over** |
| recv_payload            | 17 µs    | 73 µs    | — negligible |
| ret_submit              | 0.4 µs   | 3 µs     | — negligible |
| `UdecxUrbComplete`      | 36 µs    | 217 µs   | — negligible |
| total per iteration     | 464 ms   | 688 ms   |               |

99.99% of the latency is the single synchronous `wsk::receive` waiting for the next 48-byte USB-IP header. Local processing is fine. The recv path is structurally a head-of-line block on a half-duplex network round-trip.

## Phase 2 goal

Replace the single-context, sync-receive recv_loop with an N-deep pool of async receives so the kernel never blocks on the network round trip. With N pending receives, out-of-order completions are matched by seqnum (the existing `requests` list already does this).

## Patch order

Each step is independently testable; ship 2.1 + 2.2 stable before tackling 2.3.

### Step 2.1 — Add async helpers to `drivers/libdrv/wsk_cpp.cpp` (~50 lines)

Create `wsk::receive_async(socket, buf, completion_routine, ctx)` that:
- Allocates an IRP, sets the completion routine, calls `WskReceive` with `WSK_FLAG_WAITALL`, returns immediately (`STATUS_PENDING`).
- The completion routine fires at IRQL ≤ DISPATCH on whichever CPU finishes first.

Don't change `recv_loop` yet. Just adds the infrastructure alongside the existing `wsk::receive`. Build + load + verify nothing regressed.

### Step 2.2 — Two-deep pipeline in `drivers/ude/wsk_receive.cpp`

Refactor `recv_thread_function` to allocate TWO `wsk_context`s. Post async receive on A → on completion, immediately post async receive on B and process A's data → on B's completion, repeat. Effective parallelism = 2. Halves the worst-case stalls. This should be enough to eliminate most flap cycles for control-plane work.

### Step 2.3 — N-deep recv pool

Generalize 2.2 to a configurable `N` pre-allocated contexts (registry knob `HKR\Parameters\AsyncRecvDepth`, default 16). All contexts have pending receives simultaneously; out-of-order completions are matched by seqnum.

Sustained throughput on 500 ms-RTT WAN ≈ N ÷ 0.5 s. With N=16 → 32 URBs/sec. Enough for stable carrier-unlock work; not yet enough for full 500-URB/sec MBIM streaming.

### Step 2.4 — Buffered bulk receiving (LATER)

Mirrors SPICE `usbredir`'s `start_bulk_receiving`. Server-side daemon keeps N URBs standing on streaming bulk-IN endpoints. Wire-protocol extension. Defer until 2.3's stability is proven.

## Files this touches

| File | Change |
|---|---|
| `drivers/libdrv/wsk_cpp.h` | declare `wsk::receive_async` + `wsk::send_async` |
| `drivers/libdrv/wsk_cpp.cpp` | implement them via `IoSetCompletionRoutine(wsk_irp, ...)` — pattern already used at `device_ioctl.cpp:119` |
| `drivers/ude/wsk_context.h` | per-context state: `IRP*`, completion-routine pointer, in-flight flag |
| `drivers/ude/wsk_receive.cpp` | refactor `recv_thread_function` + the inner loop |
| `drivers/ude/usbip2_ude.inf` | new `AsyncRecvDepth` registry value (under `[ude_Device_Service_AddReg]`) |

The existing `ret_command` / `ret_submit` / `complete_and_set_null` logic stays — those are correct. The change is purely about *when* and *how* receives are posted, not about packet processing.

## IRQL discipline

Async completion routines run at IRQL ≤ DISPATCH_LEVEL. The current `recv_loop` body runs at PASSIVE_LEVEL. Most touched functions have `_IRQL_requires_(PASSIVE_LEVEL)` annotations and `PAGED_CODE()` asserts. Strategy:

1. The IoCompletion routine itself does the bare minimum — peek at the seqnum, look up the context, queue a DPC or work-item to do the full processing.
2. Heavy work (`ret_submit`, `recv_payload`, `complete_and_set_null`) runs at PASSIVE_LEVEL on a `WDFWORKITEM` or system worker thread.
3. This keeps the existing PAGED-code annotations correct.

## Test plan

The Phase 1 ETW probes stay in place after Phase 2 ships. Re-run the same 3-minute MiFi capture and compare:

| Step | Expected `total_us` avg | Expected detach count over 1 hour MiFi attach |
|---|---|---|
| Pre-Phase 2 (current) | 464 ms | many (5-7s up, 30s flap) |
| 2.1 (helpers added, no behavior change) | 464 ms | unchanged — just proves infra didn't break anything |
| 2.2 (depth-2) | ~230 ms | most cycles eliminated for control-plane work |
| 2.3 (depth-16) | ~30-50 ms | zero detaches over 1 hour |

## Risk / safety

- **BSOD potential is real.** Async IoCompletion + DPC + WDFWORKITEM coordination is the most BSOD-prone area of the driver. We use the existing instrumentation channel to validate at each step.
- **Test machine should snapshot before each .sys swap.** Driver verifier on usbip2_ude during dev is recommended (`verifier /flags 0xFFFF /driver usbip2_ude.sys`).
- **All commits go to a new branch `phase2-async-recv-pool`** off of `phase1-instrumentation`.

## Analysis subtleties uncovered while planning Phase 2

The Phase 1 numbers told a more nuanced story than the original design assumed:

- `hdr_us` **min = 4 µs**, **avg = 464 ms**, **max = 688 ms**. The 4 µs floor proves recv-machinery overhead is negligible — the kernel returns instantly when data is buffered. The 464 ms avg means **the TCP receive buffer is empty most of the time** — bytes simply aren't arriving from the customer.
- The async-pool's value isn't "drain TCP faster." TCP delivers in order; multiple async receives on one socket are serialized by WSK. Bytes arrive when they arrive.
- The async-pool's **real** value is:
  1. We don't add our ~50 µs of per-iteration processing to the round-trip critical path. Saves ~25 ms/sec at 500 URB/sec.
  2. The completion path stops blocking new SUBMITs from MBIM upstairs. If MBIM was throttling itself because our `UdecxUrbComplete` was serialized behind sync recv, lifting that constraint lets the upper stack pipeline.
- The customer-side `dorssel/usbipd-win` likely has the SAME synchronous-recv anti-pattern in mirror image. Full MBIM-class throughput probably needs the same patch shape on the server side too. **That's a separate effort** — record it as a follow-up. Tackle the client-side fix first because it's where the symptom manifests (the flap-detach happens because our client falls behind).

## Open question — record + revisit

Why is `hdr_us` so high (~464 ms) when MiFi 8000 is actively attached? Customer-side processing latency? Customer-side serialization? Network RTT alone (~300 ms RTT measured) doesn't quite account for 464 ms. Worth instrumenting the server side similarly before going deep on Phase 2 implementation — we may discover the bottleneck is symmetric and the fix needs to land on both sides simultaneously.
