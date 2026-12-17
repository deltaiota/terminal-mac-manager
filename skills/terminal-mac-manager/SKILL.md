---
name: terminal-mac-manager
description: Coordinate use of a shared terminal-mac virtual Mac. Use before any guest screenshot, input, macOS UI test, or request to keep a VM running. Acquire, renew, and return leases without interrupting other agents.
compatibility: macOS with tmm and a configured terminal-mac guest. Use the managed MCP bridge or the tmm CLI.
---

Use a separate MCP connection per agent. The managed server advertises `lease_request`, `lease_status`, `lease_renew`, and `lease_release` alongside the native terminal-mac tools. A raw `terminal-mac mcp` connection is **not** managed. Never bypass the queue via a raw tool, the host desktop, or the mailbox.

## Borrow a VM

1. Request `kind: "desktop"` for screenshots or input. This also keeps the VM running. Request `kind: "runtime"` for a background job only if it can tolerate another user changing the foreground app. Hold both if the background job must survive your desktop handoff.
2. Call `lease_request` with `kind`, a short `reason` identifying your project, task and return contact, and optionally `ttl` in seconds and `priority` (`background`, `normal`, `urgent`). Use urgent only for an explicitly time-critical request. Never include passwords or private content. Repeating a request on the same connection returns the same ticket; it does not renew it.
3. If `state` is `queued`, continue other work. `tmm --vm NAME wait ID --timeout 60` sleeps until grant, expiry, release or timeout. Check `lease_status` on the original connection before acting. For urgent conflicts, send your public request ID and safe handoff needs to the operator. Do not take control from another agent.
4. Once granted, use the native `status` tool. A grant is not proof that the guest is ready. The power service starts or resumes the VM if needed. Wait for startup; if it needs login or privacy approval, ask the user to handle it inside the guest. Never enter passwords or approve permissions for them.
5. Call `screenshot` first. Coordinates are pixels of the latest guest screenshot, top left origin. Check the screen again after each meaningful action. Stop if the guest shows a login, permission prompt or unexpected user activity.
6. Before `expiresAt`, call `lease_renew` with the same `kind` if still working. If `handoffRequested` is true, save and yield at the next safe point. If a grant expires, request again and re-check the screen; do not replay a previous action blindly.
7. Save guest work. Call `lease_release` for each kind when finished, including cancellation or failure. Do not shut the VM down yourself. Never remove `agent.lock`.

## Without MCP

Use `tmm --vm NAME request desktop --owner LABEL --reason TEXT`. Keep the returned token local. After `inspect TOKEN` shows `granted`, check `action TOKEN status` and the guest permissions before `action TOKEN screenshot --output PATH` or input. Use `renew TOKEN` and `release TOKEN` with the same VM. CLI tickets and MCP tickets are separate. Do not request the same desktop through both interfaces. If the manager or helper cannot be reached, report that condition rather than switching to the physical Mac.
