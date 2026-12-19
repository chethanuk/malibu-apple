# Muse-Glimmer 1.5 candidate intake

Unsigned, additive release inputs for `Duckets/Muse-Glimmer-1.5-30B-MLX-4bit`
at revision `abc57252e3b888a9ee9cf89c2658cc9d66e3e551`. These files do not
replace the signed catalog; a later catalog release merges the rows and runs
the normal generator, signing, and activation path.

The artifact manifest pins all 13 snapshot files. Its snapshot hash is SHA-256
over sorted `path + "\n" + size_bytes + "\n" + sha256 + "\n"` entries.

Status is `candidate`. No local benchmark or hardware-fit measurement has been
run for this row: the bench gate is the catalog advisory default with
`provenance.source = "never_benched"`, and `min_ram_gb` is a provisional
size-based estimate. The `class-32b` rates mirror the existing dense 32B class
pricing and are staging inputs only.

Serving is text-only first. Muse-Glimmer's default chat template accepts
`low`, `medium`, `high`, and `xhigh` reasoning effort; Malibu maps `max` to
`xhigh` and `none`/`minimal` to `low`. Tools use the ATEM function-calls
protocol on recipient-routed channels. Reasoning is split from `to=self`
segments; image and video requests are rejected with
`unsupported_content_shape`. Paged KV/CB stay disabled until a measured parity
proof. The model is Apache-2.0; confirm redistribution notices before listing.

No `intake-decision.json` is owed for candidate staging. A later listed
admission must supply real demand/supply and fit evidence.
