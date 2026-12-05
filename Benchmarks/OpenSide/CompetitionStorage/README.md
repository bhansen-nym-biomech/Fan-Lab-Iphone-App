# Shared favorite-Met standings

The iOS challenge writes a participant’s best score to an invite-only competition room. Cloud Storage holds one JSON file per board at `gs://$COMPETITION_BUCKET/competition/v1/<boardID>.json`. A row contains a device-generated participant UUID, nickname and unrounded whole-swing cosine. The app gives each target, batting side, model/library version and Live or Practice source its own board key. Repeated or lower scores preserve a player’s personal best. Exact ties share the same rank.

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
