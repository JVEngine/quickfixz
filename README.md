# quickfixz

A Zig implementation of FIX protocol components, intended as a foundation for a
QuickFIX/J-compatible engine.

## Current functionality

The initial implementation provides a FIX message codec. It preserves ordered
fields (including repeated tags), writes `BeginString`, `BodyLength`, and
`CheckSum` framing, and validates framing and fields when parsing messages.
It does not yet implement the broader QuickFIX/J feature set, including
sessions, transports, persistence, dictionaries, or application callbacks.

## Build and test

Requires Zig 0.13.0:

```sh
zig build
zig build test
```
