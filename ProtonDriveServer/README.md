# Proton Drive server for Sakura

A small server that runs at home and lets a paired copy of Sakura browse, open, upload, rename, move and trash files in Proton Drive. It runs the official [Proton Drive CLI](https://proton.me/download/drive/cli/index.html), so Proton's own code does the encryption. This is a third-party project, not supported by Proton.

## Security

- The computer running this holds a signed-in Proton session. Anyone who controls that computer account can read the whole Drive.
- The server listens only on the computer itself. Tailscale Serve gives the phone a private HTTPS address. Never use Tailscale Funnel or open a router port for it.
- Every request needs a key issued by pairing. Keys are stored hashed and can be revoked.
- Delete always means Move to Trash. There is no route for permanent deletion.
- `SAKURA_DRIVE_ROOT` limits Sakura to one folder. The Proton session itself still covers the whole account.
- Downloaded copies are kept unencrypted for 10 minutes after they were last read, then erased. They are also erased at start and stop.
- The GPG key below has no passphrase so the service can start by itself. File permissions protect it, so turn on disk encryption if the computer could be stolen.

## Install on Linux

Needs Go 1.24 or later to build, plus `pass`, `gpg` and Tailscale.

```sh
go build -o ~/.local/bin/sakura-drive .
# Download the CLI for this computer to ~/.local/bin/proton-drive, check its
# SHA-512 against Proton's download page, then: chmod +x ~/.local/bin/proton-drive

mkdir -p -m 700 ~/.local/share/sakura-drive ~/.local/share/sakura-drive/gnupg
./with-env gpg --batch --passphrase '' --quick-generate-key sakura-drive default default never
./with-env pass init sakura-drive
./with-env proton-drive auth login     # open the printed link on any device
./with-env proton-drive filesystem list /my-files

mkdir -p ~/.config/systemd/user
cp sakura-drive.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now sakura-drive
loginctl enable-linger                 # keep running after logout and restart

tailscale serve --bg 8787              # prints the private HTTPS address
sakura-drive pair                      # prints a code to enter in Sakura
```

Optional settings go in `~/.config/sakura-drive.env`, such as `SAKURA_DRIVE_ROOT=/my-files/Sakura`.

`sakura-drive devices` lists paired devices and `sakura-drive revoke DEVICE_ID` removes one.

Stop the service before running `proton-drive` by hand with this session. Each CLI process refreshes the login by itself, and two at once can sign the account out. The server runs its own calls one at a time for the same reason, so browsing waits while a large file transfers.

Keep the CLI up to date. Proton plans an encryption change that older versions won't understand.

## API

All routes except `/v1/pair` need `Authorization: Bearer KEY`. Errors are `{"error": "message"}`.

| Request | Result |
| --- | --- |
| `POST /v1/pair` `{code, name}` | `{key}` |
| `GET /v1/status` | `{version, rootID}` |
| `GET /v1/items?parent=ID` | `{parentID, items}`; leave out `parent` for the top folder |
| `POST /v1/folders` `{parentID, name}` | The new folder |
| `PATCH /v1/items/ID` `{name}` or `{parentID}` | Renames or moves |
| `DELETE /v1/items/ID` | Moves to Trash |
| `PUT /v1/uploads?parent=ID&name=NAME` with the file as the body | A job; an existing file with that name is kept |
| `POST /v1/items/ID/download` | A job that fetches the file from Proton |
| `GET /v1/items/ID/content` | The fetched file, with range support |
| `GET /v1/jobs/ID` | `{state, bytes, total, error}`; state is `running`, `done` or `failed` |
