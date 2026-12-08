# Fuzzing

`WireFuzz.swift` is a libFuzzer target for everything a Mac reads from a peer before it knows
who the peer is: frame decoding (with the small limit for unknown peers and the large one),
the handshake JSON (`Hello`, `Auth`, `PairRequest`), the binary video, clipboard and call payloads, and
`fragment` pieces put back together (`FragmentAssembler`, with both limits).
It also checks that every decoded frame encodes back to the same bytes.

CI runs it for 2 minutes on each pull request and push to `main`, and for 15 minutes every
week (`.github/workflows/fuzz.yml`). To run it on a Mac:

```sh
docker run --rm -v "$PWD:/src" -w /src swift:6.1 scripts/fuzz.sh 300
```

A crash leaves its input in `Fuzz/crash-*`. Run `.build/wirefuzz Fuzz/crash-<id>` in the same
container to reproduce it, and add a test to `Tests/PortholeCoreTests` with the fix.
