<!-- SPDX-License-Identifier: Apache-2.0 -->
# Telling a device it was removed

When the person at a computer removes a paired device, that device should forget the computer instead of
showing it forever and timing out. Over Tailcat this is hard: removal takes the device's key off the
listener's allowlist, so the device can't even reach the listener to be told, and a timeout looks the same
as a computer that's asleep.

## Design (wire protocol v1, nothing new on the wire)

`refused {reason, code: "removed"}` already exists (0.6.1); `code` is optional, so older clients just show
the reason.

**Host.** On removal (by the person or by auto-revoke) the host keeps a `RemovedDevice` record for 30 days:
the device ID (Tailcat) or install ID + login (Tailscale), and, for Tailcat, its public key, which stays on
the allowlist while the record is current. Every hello from that device, probe or not, gets
`refused {code: removed}`. The first answer starts a 10-minute grace period (`toldAt`), after which the
record stops being current: the device is a stranger again, and its key leaves the allowlist at the next
listener restart that drops no session (the hourly sweep checks).

Why 10 minutes instead of "once" (what 0.6.1 did): a device has several connections to the same computer.
On iPhone the approvals listener reconnects within seconds of the removal ending its session, so it was the
one to hear "removed", and it didn't forget the computer. 3 s later the key left the allowlist, and every
later check timed out: exactly what testers saw. The grace period also covers an answer lost in transit.
And 0.6.1 restarted the Tailcat listener 3 s after telling, which dropped every other device's session;
now nothing restarts just to take a told key off.

**Client.** `Connector.connect` is the one place every connection passes through (status checks, the
approvals listener, screen and terminal sessions). When it decodes
`refused {code: removed}` it posts `Connector.removedNotification` with the host ID before throwing, and
`HostsModel` forgets that host (and, with iCloud sync on, marks it forgotten so the person's other devices
drop it unless the computer allows them on their own). The per-path handlers (`MacStatus`, `SessionModel`)
still run; forgetting twice is a no-op.

**Not done: guessing from timeouts.** A client can't tell "removed" from "asleep for a month" over Tailcat,
so it never forgets a computer on its own from failures alone. Hosts that never send `removed` (Macs before
0.6.1, the Windows helper until the change below) keep timing out; the person removes the entry by hand.

## Windows helper follow-up (native/, branch `claude/windows-video`)

The engine has none of this yet: `Engine::remove_device` and `Inner::sweep_expired` drop the device and
restart the trusted server without its key, so the iPhone keeps the PC and times out. To match the Mac:

1. `native/proto/src/messages.rs`: add to `Refused`
   `#[serde(default, skip_serializing_if = "Option::is_none")] pub code: Option<RefusedCode>`, with
   `enum RefusedCode { Removed, NeedsApproval, NotAllowed, NotAsked }` serialized camelCase, plus a
   round-trip test that `{"reason":"No"}` still decodes and `code: "removed"` matches the Swift `Refused.Code`.
2. `native/host/src/store.rs`: `State.removed_devices: Vec<RemovedDevice>` with `#[serde(default)]`
   (`device_id`, `tailcat_public_key`, `removed_at`, `told_at: Option<u64>`), and `RemovedDevice::current(now)`
   = removed within 30 days and (`told_at` is none or within 600 s). Old `host.json` files must still load.
3. `native/host/src/engine.rs`:
   - `remove_device` and `sweep_expired` push a `RemovedDevice` (pruning non-current ones) before restarting.
   - `start_trusted` adds current removed keys to `allowed`; `restart_trusted` keeps listening while any
     device *or* current removed record exists (today it stops when no device is left, which would hide
     the PC from the one device that most needs telling).
   - In the hello handler, before `not_paired`: if `hello.device_id` matches a current removed record, set
     its `told_at` (first time only), save, and send
     `Refused { reason: format!("This {} removed this device. Add it again with a new link.", self.noun), code: Some(Removed), .. }`.
     Only on the trusted listener; a Get Help server's device isn't "removed", its help just ended.
   - In the sweep, prune non-current records, and when the running allowlist still holds a key no current
     record has, restart the trusted server if no session is open.
4. Tests (`cargo test -p open0-host`): a removed device gets `code: removed` on hello and on probe, again
   within the grace period, not after it; a fresh server's allowlist holds a current removed key; an old
   state file loads.

No client change is needed for Windows: the iPhone/iPad/Mac apps already treat `removed` the same from any
computer.
