# ZIPFoundation 0.9.20

This is a source-only subset of upstream ZIPFoundation, pinned to commit
`22787ffb59de99e5dc1fbfe80b19c97a904ad48d` (tag `0.9.20`, annotated tag
`86fc841708997c5bce8545e23845125f4eb28493`). The complete original MIT notice is
in `LICENSE`; original source copyright notices are retained.

Upstream: https://github.com/weichsel/ZIPFoundation

The exact GitHub source archive SHA-256 is
`ba757a26a7a7cdad2729e0f19b24aace24f7a06264fed0ba69afb6bb1e1091c3`.
`upstream-files.sha256` records every selected original file before patching.
The selected files are `Sources/**`, `LICENSE`, `Package.swift`, and
`Package@swift-5.9.swift`, including the original privacy resource and CZLib
shim. Upstream tests, binary fixtures, Xcode project, and obsolete Swift 4
manifests are not copied. The two selected manifests remove references to
the absent upstream test target and require iOS 18 / corresponding Apple
releases for scalar-preserving Swift 6 UTF-8 validation. These private-package
minima match Basstok's existing iOS minimum; no older-OS fallback decoder is
introduced. Basstok's synthetic integration tests are in
`BasstokTests/WhatsAppZIPSourceTests.swift`.

## Local patch

`patches/basstok-strict-reading.patch` is the complete reviewable change against
those pinned upstream files. `vendored-files.sha256` covers the resulting source,
manifests, license, and patch. No network or compilation is required to check it:

```sh
cd apple/Packages/ZIPFoundation
sha256sum -c vendored-files.sha256
```

Upstream `Sequence.makeIterator()` can return `nil` both at declared end and on
malformed or encrypted records. It is unchanged, but cannot certify a complete
source archive. Basstok instead calls `forEachStrictEntry`: bounded throwing
enumeration over the existing upstream record parsers and Entry types. It
requires exact consumed central-directory count **and** extent, exact trailer
placement, checked file/offset/size bounds, and consistent local/central names,
versions, flags, methods, sizes, and CRC declarations. Callbacks can occur before
a later error; their output must remain disposable until enumeration succeeds.

The patch additionally provides a duplicated-descriptor read initializer (no
path reopening), bounds the existing end-record search to ZIP's maximum comment
extent, fixes zero-valued ZIP64 sentinel resolution, preserves a literal UTF-8
BOM in filenames, and checks exact compressed size, stream end, progress and
unused input through the package's existing zlib dependency. Apple's Compression
decoder can consume an appended zero byte without exposing it; encoding continues
to use Apple Compression. Basstok still compares extraction's returned CRC and
actual output size, checks cancellation per metadata entry and output chunk, and
checks immutable staged/original bytes before returning a prepared source.

## Supported subset

The adapter accepts a flat collection of regular files, stored or deflated,
UTF-8 or upstream CP437 names, ordinary single-disk archives, and fixed-size
ZIP64 end records/extended fields. Signed 32-bit and supported signed ZIP64 data
descriptors are accepted. Empty and unreferenced originals are retained.

Encrypted entries, unknown methods/flags, split disks, reordered local entries,
local gaps/preambles, trailing records or bytes, unsigned descriptors, ZIP64
extensible sectors, ambiguous/redundant ZIP64 fields, nested directories,
symlinks, unsafe names, and portable duplicate names fail the **entire** attempt.
There is no best-effort prefix, extraction into supplied paths, or alternate ZIP
reader. Limits apply to metadata buffers, one entry/Asset, and concurrent work,
not the cumulative number of files or history records. Input and normalized
spools live only in disposable private workspaces; this package grants no
session, upload, import, or publication authority.

## Replacement/removal condition

Replace this vendored copy with a pinned upstream release, and remove the local
patch, once upstream provides complete throwing enumeration with equivalent
count/extent/local-record/EOF guarantees (including malformed/encrypted final
entries), safe descriptor-backed reading, and the zero-size/offset ZIP64 and
literal UTF-8 and exact deflate-stream behavior covered by Basstok's tests. Run those same focused tests
on the replacement. Do not silently switch back to optional Sequence iteration.

This is parser reuse plus validation and narrowly scoped reader fixes, not a
second ZIP implementation. Native compilation/runtime acceptance and direct
Share integration remain separate gates owned by Main.
