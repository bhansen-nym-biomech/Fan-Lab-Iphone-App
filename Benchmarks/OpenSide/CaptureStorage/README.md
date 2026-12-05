# Camera backup access

The simulator redesign uses [automatic capture sync](Sync/README.md). The pairing-file workflow below belongs to the earlier TestFlight builds.

The iPhone stores the processed take and its replay locally. A paired tester can also back up newly recorded camera movies to the release's private Cloud Storage bucket. Film Room and the local replay files stay on the device.

## Pair a phone

Use Python 3.10 or later and a signed-in Google Cloud CLI with staff-issued permissions. Run these commands from this directory. Set `BUCKET` to the release's capture bucket, `REGISTRY` to its private enrollment registry, and `SIGNER` to its create-only service-account email. Choose an output path outside the checkout and protect it as a credential.

For a release configured with the device enrollment service, issue one access file per tester phone.

```sh
python3 device_access.py enroll --bucket "$BUCKET" --registry "$REGISTRY" --output "$PAIRING_FILE"
```

Deliver the file to that tester privately. Import it through the app's backup controls. The app exchanges the secret for a 15-minute form from the release's HTTPS endpoint. The registry contains its SHA-256 digest and a random device ID. Each enrollment has its own folder. The service can look up registry records and sign upload forms. It cannot read or delete clips.

For a staff-tethered MetsMocap Demo iPhone, the paired Mac can copy the enrollment
directly into the Demo's private container. The same app imports it into the
device-only Keychain. TestFlight users pair through Library.

```sh
DEMO_ID=com.nymets.metsmocap.performanceqa
xcrun devicectl device copy to --device "$IPHONE" --domain-type appDataContainer --domain-identifier "$DEMO_ID" --source "$PAIRING_FILE" --destination tmp/MetsMocap-Pair.json
xcrun devicectl device process launch --device "$IPHONE" --terminate-existing "$DEMO_ID" -pair-demo-backup
xcrun devicectl device copy from --device "$IPHONE" --domain-type appDataContainer --domain-identifier "$DEMO_ID" --source tmp/MetsMocap-Pair-result.txt --destination "$RECEIPT_FILE"
```

Launch while Capture is idle. The result reads `Paired and upload access verified`
after the phone rereads its Keychain entry and the broker grants access. The app
removes its import file and keeps the pairing across ordinary launches.

To stop new form issuance for an enrollment, run the following. A form issued before revocation works until its 15-minute expiration. Revocation preserves existing footage.

```sh
python3 device_access.py revoke --registry "$REGISTRY" --enrollment "$PAIRING_FILE"
```

For a build without an enrollment endpoint, issue a time-limited upload form directly. The maximum is 720 minutes. Renew it using the same device ID, printed by the tool, to keep outstanding retries under the original prefix. Each run creates a new private file and refuses to overwrite an existing one. Set `GCLOUD` to the CLI's absolute path if it is outside your shell's PATH.

```sh
python3 device_access.py issue --bucket "$BUCKET" --signer "$SIGNER" --minutes 720 --output "$PAIRING_FILE"
# Renewal
python3 device_access.py issue --bucket "$BUCKET" --signer "$SIGNER" --device-id "$DEVICE_ID" --minutes 720 --output "$RENEWAL_FILE"
```

## Storage and delivery

Build the app with `--capture-bucket "$BUCKET"`. For enrollment support, also pass `--capture-broker "$BROKER_ORIGIN"`. The app always derives the Cloud Storage destination from the pinned bucket.

A version 1 form allows multipart POSTs with MIME type `video/quicktime`, size 1–67,108,864 bytes, and key prefix `captures/<device UUID>/`. The app uses the stable swing UUID as the filename. HTTP 201 confirms that Cloud Storage created the object. Keep the original locally when the response is interrupted. The upload identity cannot overwrite an existing key, so retries after a lost successful response can return 403. Staff can verify the object size and MD5 through `gcloud storage objects describe "gs://$BUCKET/captures/$DEVICE_ID/$SWING_ID.mov"`.

Both buckets use uniform bucket-level access and enforce public access prevention. Bind `roles/storage.objectCreator` on the footage bucket to the signing account with a `resource.name.startsWith` condition limited to its `objects/captures/` prefix. Each operator who issues direct forms needs only `iam.serviceAccounts.signBlob` on that account. The separate runtime account needs that same permission on the signer and read access restricted to the registry's `objects/devices/` prefix. Grant staff access to footage through the organization's normal access process.

The broker deploys from this directory with `CAPTURE_BUCKET`, `ENROLLMENT_BUCKET` and `SIGNING_ACCOUNT`. It serves `POST /v1/upload-grant`, checks the device bearer token against a registry record on every exchange, and returns 401 for invalid or revoked enrollments. Set Cloud Run to zero minimum instances and bound maximum instances. Confirm that the deployed endpoint is reachable from a tester phone before enabling enrollment in a release. The operator CLI and broker use Google's remote signer. [Cloud Storage signed forms](https://docs.cloud.google.com/storage/docs/xml-api/post-object-forms)
