# quickfixz

A Zig implementation of FIX protocol components, intended as a foundation for a
QuickFIX/J-compatible engine.

## Current functionality

The initial implementation provides a FIX message codec. It preserves ordered
fields (including repeated tags), writes `BeginString`, `BodyLength`, and
`CheckSum` framing, and validates framing and fields when parsing messages.

`src/session.zig` is a transport-agnostic session layer: Logon/Logout,
Heartbeat/TestRequest handling and timers, inbound sequence validation (gap
detection with ResendRequest, too-low disconnect, SequenceReset), comp-id
checks, and logon/logout/application callbacks. Sent messages are kept in an
in-memory store, so a ResendRequest replays application messages (PossDupFlag
and OrigSendingTime set) and gap-fills administrative ones.

`src/framer.zig` splits a TCP byte stream into complete frames, handling
partial reads, garbage and oversized frames.

## Using it as a library

You write the socket/listener code; the library does the protocol:

1. Read bytes from the socket into `Framer.push`, then loop on `Framer.next`.
2. Pass each frame to `Session.onBytes(now_ms, frame)`. An error means a
   protocol violation; close the connection.
3. Write every frame from `Session.takeOutbound()` to the socket (caller frees).
4. Call `Session.onTimer(now_ms)` about once a second.
5. Initiators call `Session.initiate`; acceptors just feed incoming bytes.
   Send application messages with `Session.sendApp`.

A runnable end-to-end example is in `examples/loopback.zig`
(`zig build example`). To depend on the library from another project, use the
`quickfixz` module exported by `build.zig` (`b.dependency("quickfixz", .{}).module("quickfixz")`).

## Not yet implemented (compared with QuickFIX/J)

Persistent (file/database) stores and state recovery across restarts, data
dictionaries and message validation, generated per-version message classes,
repeating groups, FIXT/FIX 5.0 session handling, configuration files,
logging, session schedules, and the acceptance test suite. The in-memory
store grows without bound for the life of a session.

## Build and test

Requires Zig 0.13.0:

```sh
zig build
zig build test
zig build example
```
