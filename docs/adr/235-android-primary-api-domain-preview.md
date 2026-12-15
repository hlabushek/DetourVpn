# Primary API domain routing candidate (local-only beta.48)

Port the observed Android Libbox setup from the isolated laboratory onto
Android reliability source 62f006f (the beta.47 behavior base). This is
not the old lab APK pointed at a live server. It is an opt-in, non-debuggable
release build with independent package com.detourvpn.client.domainpreview,
using the same ordinary TLS API origin, login protocol and lease flow as beta.47.

The preview neither provisions nor modifies the API, servers, user accounts,
or device limits. A normal interactive sign-in binds a separate device
identity and can count toward the user's existing device limit; never copy
the beta.47 token or delete a device to make room. No installer, boot restore,
widgets or quick tile. No appwide Always-on support or native GoBackend
recovery in this experimental libbox variant. No standalone lab profile,
private fixture CA, loopback probes, or USB relay is compiled into the preview.

Android routes captured traffic through the selected exact/suffix and app
rules, uses the configured default for unrecognized names, and never
substitutes GoBackend if the domain engine fails. The API remains protected
as it is in the existing client. The package is for the owner's manual test,
not distribution. Browser acceptance requires explicit real-device use:
check direct vs VPN egress for exact, suffix and unmatched hosts in both modes,
without assuming a successful page load proves the chosen route. Chrome
HTTPS name visibility may differ from the controlled tests.

The first primary-API Pixel test confirmed normal sign-in, a Germany VPN
handshake and a changed exit address on three public HTTPS endpoints.
A later domain-only include attempt stopped with an argument error before the
native tunnel opened. The release base's preset validator required an app even
when a capable engine had a nonempty domain list. The local preview update
keeps rejecting an empty include policy and any domain rules when the engine
cannot enforce them, but accepts domain-only rules for the capable provider.

## Physical HTTPS result and release criteria

After the domain-only include validation fix, the two modes selected the
expected exit on a Pixel with the ordinary API account and Germany VPN node.
This was observed through fresh HTTPS requests and repeated with Chrome for
an exact host, suffix match and nonmatching control. One earlier browser
run lost the tunnel; no claim about continuous background protection was
made. Ordinary beta.47 and its Always-on setting were restored.

## Recovery release candidate (not approved for distribution)

- Scope the candidate to an independent package and signer with the engine
  AAR SHA-256 verified. Only Libbox registers the Android VPN service in this
  variant. GoBackend remains the shipping default elsewhere.
- Both the system Always-on action and the existing app recovery/quick action
  must enter the existing recovery and lease owner. A null start or unknown
  action must not manufacture user intent. No fallback to a different engine
  or a broader route after a native failure.
- Native close is a single operation per instance. A timeout is not DOWN,
  does not exit the whole client, and cannot authorize a replacement. A
  terminal error is preserved; a later successful completion is recognized
  only from that instance. Stock recovery otherwise remains unchanged.
- Choose IPv4-only for this candidate: no IPv6 route, address, DNS or
  allowFamily call on the Libbox ingress. Verify with two Android API levels;
  do not infer absence of leaks from a route declaration.
- Reject a split/direct policy on startup when Android reports Lockdown after
  TUN establishment, before handing the descriptor to the engine. Verify
  also enabling Lockdown mid-session; do not claim kill-switch parity yet.
- Required device checks: paired control HTTPS exit; both rule modes; mixed
  apps/domains; DNS and hidden hostname defaults; HTTP/2 and HTTP/3; several
  renewals, foreground/background, screen off, Wi-Fi to cellular and back,
  brief complete network loss, tile/widget, Always-on after reboot/update,
  revoke in Settings, and a return to the ordinary beta without token
  migration. Check job/service owner and fresh data, not just the VPN icon.
- Ship only after reviewing the exact APK, native AAR, tests, device evidence,
  corresponding source bundle and dependency notices. This branch is not
  merged or a publication approval.

## ARM64 native crash gate

The first recovery candidate established real HTTPS through its Android TUN but
terminated natively during the background network test. A follow-up build
reproduced the same failure on stationary Wi-Fi, so a change of network is not
a prerequisite. A private, temporary native crash file reported
runtime.throw, bulkBarrierPreWrite, wbMove and cgocallbackg1. This is consistent
with the upstream [cgo argument alignment defect](https://github.com/golang/go/issues/46893).
Keep the standard beta and its normal engine unchanged.

The Android Libbox build now requires Go 1.26.10 and checks for the aligned
export wrapper generator. A local ARM64 cgo code-generation canary emits an
8-byte alignment attribute with the new toolchain, but not with Go 1.25.5.
This is evidence for the compiler change, not a physical-device pass. Repeat
the stationary, background handover, renewal and explicit stop tests with the
new AAR. Do not copy raw stderr into a report or keep this instrumentation in
a distributed build.

### Physical follow-up: recovery RC.3

The exact ARM64 RC.3 artifact (version code 52, Go 1.26.10, isolated signer)
passed 383 release JVM tests and release lint. Both finite native close tests
passed 100 runs on the pinned Go toolchain. On a Pixel with Android 17 and
the real API, fresh HTTPS matched the VPN exit in all 16 background probes
over about 170 seconds, including Wi-Fi to cellular and back. The process
stayed alive. The VPN interface changed on Wi-Fi return; this was a recovery
test with discrete probes, not a proof of uninterrupted service. Explicit
disconnect ended the TUN. The two domain-policy modes then gave opposite,
correct results for an exact name, suffix match and nonmatching control on
fresh HTTPS connections. This does not certify Always-on after reboot,
Lockdown, older Android versions, or HTTP host visibility under ECH.
