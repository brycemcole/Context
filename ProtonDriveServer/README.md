# Proton Drive server for Sakura

A small server that runs at home and lets a paired copy of Sakura browse, open, upload, rename, move and trash files in Proton Drive. It runs the official [Proton Drive CLI](https://proton.me/download/drive/cli/index.html), so Proton's own code does the encryption. This is a third-party project, not supported by Proton.

## Security

- The computer running this holds a signed-in Proton session. Anyone who controls that computer account can read the whole Drive.
- The server listens only on the computer itself. Tailscale Funnel gives it a public HTTPS address, so the phone doesn't need Tailscale. Encryption ends on this computer; Tailscale's relays can't read the traffic.
- Anyone can find that address, but only `/v1/challenge`, `/v1/pair`, `/v1/session` and `/v1/unpair` answer strangers, and none of them touch Proton Drive.
- Pairing needs both a one-time code from this computer and an Apple App Attest proof that the request comes from the configured app. After that, the server accepts only that phone's key, which stays in its Secure Enclave.
- Only one phone can be paired. While it is, the server won't create a code or accept another phone. The paired phone has to unpair itself first, with its own signature. No API route or command can clear a pairing any other way.
- App Attest keys don't survive deleting the app or moving to a new phone, so unpair before doing either. If the phone is lost, delete `~/.local/state/sakura-drive/phone.json` on this computer by hand, then pair again.
- Each sign-in uses a fresh challenge and gives the phone a token that lasts 15 minutes.
- Delete always means Move to Trash. There is no route for permanent deletion.
- `SAKURA_DRIVE_ROOT` limits Sakura to one folder. The Proton session itself still covers the whole account.
- Downloaded copies are kept unencrypted for 10 minutes after they were last read, then erased. They are also erased at start and stop.
- The GPG key below has no passphrase so the service can start by itself. File permissions protect it, so turn on disk encryption if the computer could be stolen.

## Install on Linux

Needs Go 1.25 or later to build, plus `pass`, `gpg` and Tailscale.

```sh
go build -o ~/.local/bin/sakura-drive .
# Download the CLI for this computer to ~/.local/bin/proton-drive, check its
# SHA-512 against Proton's download page, then: chmod +x ~/.local/bin/proton-drive

mkdir -p -m 700 ~/.local/share/sakura-drive ~/.local/share/sakura-drive/gnupg
./with-env gpg --batch --passphrase '' --quick-generate-key sakura-drive default default never
./with-env pass init sakura-drive
./with-env proton-drive auth login     # open the printed link on any device
./with-env proton-drive filesystem list /my-files

# The app allowed to connect: Apple team ID, a dot, then the bundle ID. Use
# SAKURA_DRIVE_ATTEST=development for builds installed from Xcode.
mkdir -p ~/.config/systemd/user
printf 'SAKURA_DRIVE_APP_ID=TEAMID.bundle.id\nSAKURA_DRIVE_ATTEST=development\n' > ~/.config/sakura-drive.env
cp sakura-drive.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now sakura-drive
loginctl enable-linger                 # keep running after logout and restart

sudo tailscale funnel --bg --https=443 8787   # prints the public HTTPS address
sakura-drive pair                      # prints a code to enter in Sakura
```

`~/.config/sakura-drive.env` can also hold `SAKURA_DRIVE_ROOT=/my-files/Sakura`.

`sakura-drive status` shows whether a phone is paired.

Stop the service before running `proton-drive` by hand with this session. Each CLI process refreshes the login by itself, and two at once can sign the account out. The server runs its own calls one at a time for the same reason, so browsing waits while a large file transfers.

Keep the CLI up to date. Proton plans an encryption change that older versions won't understand.

## API

Errors are `{"error": "message"}`. The first four routes are open; the rest need `Authorization: Bearer TOKEN`. On 401, sign in again with a new challenge. On 403 from `/v1/session`, the phone is no longer paired.

`keyID`, `attestation` and `assertion` are standard base64. The `clientDataHash` given to App Attest is the SHA-256 of this exact UTF-8 text, with `\n` as a line feed:

- Pairing: `sakura-drive pair v1\nCHALLENGE\nCODE`, with the code in capitals and without dashes or spaces
- Sign-in: `sakura-drive session v1\nCHALLENGE`
- Unpairing: `sakura-drive unpair v1\nCHALLENGE`

| Request | Result |
| --- | --- |
| `POST /v1/challenge` | `{challenge}`, valid for 2 minutes |
| `POST /v1/pair` `{challenge, code, name, keyID, attestation}` | 204 when paired, 409 if another phone already is |
| `POST /v1/session` `{challenge, keyID, assertion}` | `{token, expiresIn}` |
| `POST /v1/unpair` `{challenge, keyID, assertion}` | 204 when unpaired |
| `GET /v1/status` | `{version, rootID}` |
| `GET /v1/items?parent=ID` | `{parentID, items}`; leave out `parent` for the top folder |
| `POST /v1/folders` `{parentID, name}` | The new folder |
| `PATCH /v1/items/ID` `{name}` or `{parentID}` | Renames or moves |
| `DELETE /v1/items/ID` | Moves to Trash |
| `PUT /v1/uploads?parent=ID&name=NAME` with the file as the body | A job; an existing file with that name is kept. Add `&confirm=1` before deleting the original: the job is then `done` only once Proton Drive lists the file, and has it as `item` |
| `PUT /v1/items/ID/content?revision=REVISION` with the file as the body | A job that saves a new version of the file and returns it as `item`. 409, or a failed job with `code` `changed`, if the file is no longer at that revision |
| `POST /v1/items/ID/download` | A job that fetches the file from Proton |
| `GET /v1/items/ID/content` | The fetched file, with range support |
| `GET /v1/jobs/ID` | `{state, bytes, total, error, code, revision, item}`; state is `running`, `done` or `failed`. `revision` is the version a download came from |
