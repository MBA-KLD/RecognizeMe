# AntiSpoofLiveness — macOS 13 rebuild

`AntiSpoofLiveness.mlpackage` here is the pinned `Models/AntiSpoofLiveness` v1.0.0 model
(spec 9, `ios18` opset, macOS 15+) rebuilt for the `ios16` opset (spec 7) so Core ML can load
it on macOS 13 Ventura. The app bundles this package; the original submodule stays the
verified source.

- Tool: `Tools/ModelDowngrade/mil_to_macos13.py` (op-by-op rebuild of the compiled MIL graph).
- Weights: bit-identical to the source (`weight.bin` SHA-256 `36c4d9c8…a0` in both).
- Equivalence: `Tools/ModelDowngrade/validate_equivalence.py` on 32 inputs — every output
  (`embedding`, `liveness_score`, `log_cosine`) identical to the original (max |diff| = 0).
- Integrity: `checksums.sha256` is verified at build time by `Packaging/verify_antispoof_model.sh`.

`Resources/Models/FacePrintArcFace.mlmodelc` was rebuilt the same way (its graph needed the
fp32 PReLU `alpha` constants stored as fp16, the precision they are computed in); its outputs
(`faceprint`, `confidence`) were also identical to the macOS 15 original.
