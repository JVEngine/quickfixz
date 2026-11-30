# quickfixz

A Zig implementation of FIX protocol components, intended as a foundation for a
QuickFIX/J-compatible engine.

## Current functionality

The initial implementation provides a FIX message codec. It preserves ordered
fields (including repeated tags), writes `BeginString`, `BodyLength`, and
`CheckSum` framing, and validates framing and fields when parsing messages.

`src/session.zig` adds a transport-agnostic session layer: Logon/Logout,
Heartbeat/TestRequest handling and timers, inbound sequence-number validation
(gap detection with ResendRequest, too-low disconnect, SequenceReset), comp-id
checks, and application/logon/logout callbacks. Feed received frames to
`Session.onBytes`, call `Session.onTimer`, and drain `Session.takeOutbound`.

## Not yet implemented (compared with QuickFIX/J)

Network acceptor/initiator transports, persistent message stores and replay of
original messages on ResendRequest (a gap fill is sent instead), data
dictionaries and message validation, generated per-version message classes,
repeating groups, FIXT/FIX 5.0 session handling, configuration files, logging,
and the acceptance test suite. This project is therefore not yet a complete or
production-ready replacement for QuickFIX/J.

## Build and test

Requires Zig 0.13.0:

```sh
zig build
zig build test
```
