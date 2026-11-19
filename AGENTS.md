# Repository scope

This is the canonical Fan Lab native iPhone app repository. Use this checkout for app source, UI, capture, replay, Xcode, and on-device model integration. The old `fan engagement` folder is historical source material.

YOLO training/evaluation and standalone 2D processing live in https://github.com/jramsdell-nym/video-to-2d-skele (local sibling `../video-to-2d-skele`). A newer model in that repository is not automatically approved for this app.

Keep model and geometry binaries in Git LFS. Preserve vendor checksums and update `ASSET_SHA256SUMS.txt` intentionally when assets change. Do not commit private footage, labels, device IDs, signing credentials, profiles, or personal signing configuration.

Use `python3 scripts/verify_assets.py` for packaging checks. Use `scripts/generate_project.py` when changing the source/resource inventory. Build the iPhone simulator and device targets for app changes and run relevant tests. Tests requiring private fixtures should remain explicit skips when fixtures are unavailable, not pass silently.
