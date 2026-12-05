# Automatic capture sync

The Capture screen records first and starts syncing the finalized movie, even when 2D tracking or reconstruction subsequently fails. The app retries while running after reconnection, checks unsent files at launch, and migrates surviving older camera entries. A file is acknowledged once GCS accepts it or the broker confirms the same byte count and MD5. An existing different object is left intact.

## Captures and analytics

Objects live under `captures-v2/<installation UUID>/<capture UUID>/` in the private camera bucket. The archive of a successful camera take contains these files.

| File | Contents |
| --- | --- |
| `original.mov` | Finalized camera movie for reprocessing |
| `capture.json` | Capture ID, time, batting side, app build and simulator/device source |
| `tracking.json` | Upright normalized body joints, bat tip and knob, native frame timestamps and aspect ratio |
| `motion.json` | 3D segment positions, bases, bat endpoints and 2,048-value embedding on the reconstruction time grid |
| `entry.json` | Local library metadata and batting side |
| `analysis.json` | Source and output frame counts, model releases and hashes, stage timings, tracking quality, target reference when selected, winner, reference library version and per-reference cosine scores |

A recorded take whose solve failed has `failure.json`, the recording and its capture receipt. A successful solve can still be ineligible for a challenge score. Its analysis includes the quality check. Older entries may lack the camera original or full tracking. Their recovered analyses identify any recalculated match and retain the recorded release.

Download a single authorized capture with `gcloud storage cp --recursive "gs://$CAPTURE_BUCKET/captures-v2/$DEVICE/$CAPTURE" "$LOCAL_DIRECTORY/"`. Use the original with the tracer/decoder version in the analysis to rerun the take. Use the unrounded cosine values for analytics. Keep downloads outside git.

## Preview identity

The simulator calls an IPv4 loopback relay at port 18743. The relay sends the developer's Google identity only to its two fixed IAM-private Cloud Run services. Each installation also has a separate revocable device token stored in its Keychain. No bucket key or room code ships in the app. A simulator build alone has no storage access. Real devices use an Apple App Attest enrollment bound to their generated token. The current cloud preview accepts only Google-authenticated traffic and production Apple attestation, so physical deployment requires a separately verified device ingress and entitlement.

Register each simulator once from a developer Mac with appropriate Google Cloud access (Cloud SDK installed). Save the private output outside the repository. Install the app first; use a bundle ID that appears on that simulator. The player never needs to handle the file.

```sh
python3 register_simulator.py --registry "$ENROLLMENT_BUCKET" --output "$PRIVATE_SEED"
SIM_DATA=$(xcrun simctl get_app_container "$SIMULATOR_UDID" "$SIMULATOR_BUNDLE_ID" data)
install -m 600 "$PRIVATE_SEED" "$SIM_DATA/tmp/MetsMocap-Simulator.json"
python3 simulator_relay.py --capture-origin "$SYNC_RUN_URL" --board-origin "$BOARD_RUN_URL"
```

The app verifies the seed against the broker and places its token in Keychain. The simulator removes its temporary seed afterward. For a wiped simulator, use a new individually enrolled identity. Staff can revoke an installation by setting `active` to false in its private token record. The service reads that record on every grant.

The preview broker takes `CAPTURE_BUCKET`, `ENROLLMENT_BUCKET`, `APP_TEAM_ID` and `APP_BUNDLE_ID`. The runtime identity has object-create and object-read access limited to `captures-v2/`, and to the new private registration prefixes. The 32-byte challenge signing key lives in `sync-v2/challenge-key` in the registry. The deployment grants runtime access by IAM, with `--no-allow-unauthenticated` and `APP_ATTEST_DEVELOPMENT=false`. In the mobile App Attest exchange, the attestation authenticates both the server's short-lived challenge and the digest of the new token. Reusing a proof returns the existing enrollment. The resumable Google upload session is limited to a single new filename, content type, size and MD5. Keep session URLs and device tokens out of logs.
