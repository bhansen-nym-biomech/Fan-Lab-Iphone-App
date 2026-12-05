# Favorite-Met standings

## Global camera challenges

The `global` service gives everyone playing the same Met one leaderboard. A left-handed and a right-handed Lindor reference contribute to the same standings. A new scoring model or roster library starts a new set of boards. Only completed camera challenges submit a score. Previously saved rooms and Film Room scores retain their original scope.

The app requests `GET /v2/boards/<boardID>` and sends its best score with `PUT /v2/boards/<boardID>/players/<participantID>`. The body is `{"nickname":"Rookie","score":0.873}`. Both require the individual device credential supplied by capture sync. The server validates it with the capture broker at `POST /v2/device/check`. A device can publish and improve its own participants’ scores. The response contains participant UUIDs, nicknames, percentages as unrounded scores and ranks. Storage also records the owning device UUID to reject another install’s changes. Exact ties share a rank. Pending best scores survive app relaunch and retry when connectivity returns.

Run a separate Cloud Run service with `COMPETITION_MODE=global`, `COMPETITION_BUCKET`, `DEVICE_BROKER_ORIGIN` and `COMPETITION_BOARDS`. Use the broker’s canonical `status.url` for the origin and Google ID token audience. Generate the semicolon-separated board allowlist with `python3 roster_boards.py /path/to/MatchLibrary/library.json`. Restrict Cloud Run invokers to the authenticated preview relay or gateway and grant the leaderboard runtime `roles/run.invoker` on the device broker. Each global board uses one private `competition/v1/global-v2/<boardID>.json` object and supports 5,000 participants. The runtime reuses the private board bucket’s existing prefix-specific grant.

For a simulator preview, run the capture service’s authenticated loopback relay and use its local origin for both capture and leaderboards. The relay routes `/v2/boards/` to this service and adds Google Cloud Run invocation credentials. A direct phone connection to an IAM-private service requires an authorized mobile gateway. Keep Google credentials on the relay or gateway.

## Build 18 room service

Build 18 writes a participant’s best score to an invite-only competition room. Cloud Storage holds one JSON file per board at `gs://$COMPETITION_BUCKET/competition/v1/<boardID>.json`. A row contains a device-generated participant UUID, nickname and unrounded whole-swing cosine. The app gives each target, batting side, model/library version and Live or Practice source its own board key. Repeated or lower scores preserve a player’s personal best. Exact ties share the same rank.

## Run the service

Build the container from this directory. It uses Python 3.12 and listens on port 8080. Set `COMPETITION_BUCKET` to the private bucket name and `COMPETITION_TOKEN_SHA256` to the lowercase hexadecimal SHA-256 digest of the room’s random bearer token. Give each participating device the token through the app’s private pairing flow. Keep the token out of the binary, source, logs and URLs.

The service uses Application Default Credentials. On Cloud Run, assign the runtime account object read, create and delete permissions restricted to the `competition/v1/` prefix. GCS requires delete permission to replace an existing object. Keep public access prevention on the bucket. The service handles phone authentication itself, including reads. A room member with the token can read the room and submit client-reported scores. This setup is intended for trusted demo participants.

```sh
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python -m unittest -v test_board
.venv/bin/gunicorn --bind 127.0.0.1:8080 'main:create_app()'
```

## Requests

For an iPhone build, pass `--competition-origin https://YOUR-SERVICE.run.app` to `generate_project.py`. Generate the room pairing file outside the checkout with `python3 create_room.py https://YOUR-SERVICE.run.app /private/path/room.json`. The command prints the digest for the service environment. Share the file’s `code` privately with each demo participant. On a simulator you can copy the file to the app container’s `tmp/MetsMocap-Competition.json`, launch with `-pair-demo-competition`, and check `tmp/MetsMocap-Competition-result.txt` for `Joined`.

Both endpoints require `Authorization: Bearer <room token>`. The board ID is a 64-character hexadecimal digest. A reader can check an empty board without creating its file.

| Method | Path | Request body |
| --- | --- | --- |
| GET | `/v1/boards/<boardID>` | — |
| PUT | `/v1/boards/<boardID>/players/<participantID>` | `{"nickname":"Rookie","score":0.873}` |

Each successful response returns `{"rows":[{"participantID":"…","nickname":"Rookie","score":0.873,"rank":1}]}`. The service sorts by unrounded score and orders exact ties by participant ID. Each board supports 250 participants. PUT accepts a nickname of 1–40 characters and a score from −1 to 1.

The service reads a specific GCS object generation and merges the new score using that generation as its write precondition. It rereads on conflict. If contention exhausts the retry limit, it returns HTTP 503 with `Retry-After: 1`. Retrying the same personal best is safe. [Cloud Storage request preconditions](https://docs.cloud.google.com/storage/docs/request-preconditions)
