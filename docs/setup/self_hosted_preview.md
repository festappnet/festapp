# Self-host Festapp with Docker

Start with a [local backend preview](#local-backend-preview) for API work.
For a complete web test, [prepare the web and ticket images](#prepare-the-web-and-ticket-images)
and choose one of these paths.

| What you want to test | Start here | How the test ends |
|---|---|---|
| An independent web instance on your machine | [Install the standalone instance](#independent-web-instance) | Run `down` to keep the data for another session, or `purge` to remove it. |
| A local test with an HTTPS reverse proxy | [Run the HTTPS rehearsal](#rehearse-the-docker-release-over-https) | The runner checks the application after a restart and removes its temporary resources. |
| A public HTTPS test with synthetic data | [Run a disposable public pilot](#run-a-disposable-public-pilot) | The runner checks the public site, withdraws the temporary address and removes the stack. |
| A pilot on your own server and domain | [Run a pilot on your own host](#run-a-pilot-on-your-own-host) | Withdraw the pilot hostname, purge the stack and verify that the provider resources were deleted. |

Use the [service and provider guide](self_hosted_services.md) to plan email,
file storage, payments and other integrations. The Docker web profile can
exercise free checkout and ticket issuance before those services are connected.

## What you need

- On the machine running Festapp, use a checkout of the intended release,
  Docker Engine with Compose, Python 3, `psql`, and Supabase CLI 2.111.0.
  The runtime downloads pinned container images if they are missing.
- To build the web images, use Docker BuildKit and Node.js. The organizer
  image also needs FVM and the Flutter SDK pinned by the checkout.
- For the public pilot runner, install `cloudflared`. For encrypted
  backup, restore and upgrade, install `age`.

If Colima is your Docker runtime and is not your default context, run the
commands in a shell with `export DOCKER_CONTEXT=colima`.

## Local backend preview

From a Festapp checkout, start a disposable backend with one command.

```sh
python3 automation/self_hosted/preview.py up
```

The first start installs the repository's baseline and forward
migrations, and creates a sample organizer, event and registration form. It
runs smoke checks through the local HTTP gateway before returning success.

The API listens at `http://127.0.0.1:56480` and PostgreSQL listens at
`127.0.0.1:56482`. Use `--http-port`, `--db-port` and a separate
`--state-dir` to create a parallel instance. The default private state directory
is `~/.local/state/festapp/preview`. It holds the generated credentials, sample
organizer identity and Docker project reference. The smoke check signs in with
the sample organizer internally.

```sh
python3 automation/self_hosted/preview.py smoke
python3 automation/self_hosted/preview.py down
python3 automation/self_hosted/preview.py up
```

`smoke` checks the public event catalogue and registration form, password
sign-in and access to the organizer dashboard RPC. `down` stops the services
and preserves the database volume. `up` restarts that instance with the same
data. When changing the checked-out release or recovering from an interrupted
database bootstrap, create a fresh preview or delete the one you own.

```sh
python3 automation/self_hosted/preview.py purge
```

`purge` deletes the selected preview's containers, network, database volume
and instance credentials. When using a custom state directory, pass it to every
lifecycle command.

This profile is for loopback use with synthetic data. Edge Functions, outbound
email, background jobs, payment providers, file storage and the browser UI are
outside its scope. The [self-hosted deployment plan](../plans/self-hosted-deployment.md)
defines the remaining stages. For the existing Festapp production stack, see
[server deployment](server_deployment.md).

## Prepare the web and ticket images

From the same checkout you will use for installation, build the image containing
the public web client and Flutter administration, plus the optional ticket
Functions image. The HTTPS and public pilot runners use both.

```sh
bash automation/self_hosted/build_organizer.sh festapp/standalone-organizer:local
docker build -f automation/self_hosted/Dockerfile.edge -t festapp/standalone-edge:local .
```

For another host, build for that host's Docker architecture. Transport the
images through your registry or with `docker save` and `docker load`. Use the
same source release for the installer and the web image.

## Independent web instance

Initialize the database and start the web services in one command. With a
mode-0600 file holding the first organizer's password, the following starts
the public web client, organizer administration and ticket Functions.

```sh
python3 automation/self_hosted/preview.py up --profile standalone \
  --state-dir "$HOME/.local/state/festapp/standalone" \
  --organization "Park Concerts" --admin-email organizer@example.com \
  --admin-password-file /absolute/private/organizer-password \
  --organizer-app --web-image festapp/standalone-organizer:local \
  --edge-image festapp/standalone-edge:local
```

Open `http://127.0.0.1:56480/`. The standalone profile creates only the named
organization and its initial organizer. Pass `--demo` on first install to
include an example event and registration form. Subsequent invocations use
the same `--state-dir`, with the password file optionally supplied for an
authenticated smoke check. For a synthetic install, use `--demo`; the
installer can generate the demo organizer credentials. The pilot runners
use this mode automatically.

For the public web client with Auth and REST alone, omit the organizer and
Edge image options from the install command. To prebuild just that image:

```sh
docker build -f automation/self_hosted/Dockerfile -t festapp/standalone-web:local .
```

Set `--web-image` on first install to select a prebuilt tag or digest.
The image reads only the public anon token and organization ID at runtime.
The database and application secrets stay in the private instance state
and Docker volume. Use `--site-url` to configure the canonical HTTPS origin
when serving through a separate TLS reverse proxy.

### Include Flutter organizer administration

With the prepared organizer image selected by the install command, sign in
with the account created during installation and open the organizer administration.
The same image takes each instance's API and organization from that site's
runtime configuration.

### Include ticket PDF Functions

Selecting the prepared Edge image on first install starts the document
endpoints for ticket download and layout preview. The Edge container does not
publish its own host port.
It uses the private backend credentials and the existing document authorization.

With a fresh `--demo` install, exercise the free checkout and its issued
admission with the following command. If the Edge image is enabled, the same
test also downloads that synthetic ticket as an organizer and checks the PDF.
The checkout uses a stable command ID so retrying the check does not create
another order.

```sh
python3 automation/self_hosted/preview.py smoke \
  --state-dir "$HOME/.local/state/festapp/standalone" --test-order
```

### Put the instance behind HTTPS

For a separate Caddy proxy running on the same host, point the public site's
DNS at that host and configure the public listener to proxy to the loopback
port. Supply the same URL with `--site-url` on first install.

```caddyfile
tickets.example.com {
    reverse_proxy 127.0.0.1:56480
}
```

See the [installation and dependencies guide](self_hosted_services.md) for
cloud services, scheduling and the additional requirements for a public rollout.

## Rehearse the Docker release over HTTPS

Build or load the organizer and ticket Edge images first. Run the rehearsal
with the canonical release version shown by
`node automation/release/project_version.mjs --full`.

```sh
python3 automation/self_hosted/rehearse.py --version "$(node automation/release/project_version.mjs --full)"
```

The check creates a fresh synthetic instance and a separate Caddy proxy for
`festapp.deployment.test`. It validates the hostname against a temporary CA
used by the rehearsal process. It leaves local DNS and trust stores alone.
It checks the HTTP redirect, installed version, Flutter administration route,
organizer sign-in, public registration form, free checkout and PDF download.
It repeats the HTTPS flow after stopping and restarting the application
containers. It also checks that the Auth admin API and email queue worker
are unavailable through the public proxy. The temporary stack is removed
when the check finishes.

This exercises the actual Docker application behind a TLS proxy. Public
DNS, certificate issuance by a public CA, the Cloudflare network and live
provider delivery require their own checks. See
[the service and provider guide](self_hosted_services.md).

## Run a disposable public pilot

Build or load the organizer and ticket Edge images on a workstation or test
server with Docker and `cloudflared`. Run the following to create a fresh
synthetic instance, serve it through a temporary Cloudflare HTTPS address,
run the checks, and tear it down in one invocation.

```sh
python3 automation/self_hosted/pilot.py \
  --version "$(node automation/release/project_version.mjs --full)" \
  --web-image festapp/standalone-organizer:local \
  --edge-image festapp/standalone-edge:local
```

The runner protects the tunnel origin with a per-run request key. It checks
the installed version and organizer route, password sign-in, a public form,
free checkout, PDF download and closure of administrative endpoints. It then
stops the tunnel, removes its relay, application, database volumes and
networks, and verifies that Cloudflare no longer serves the app. It uses no
registered domain, tenant credentials or outbound application email.
[Cloudflare Quick Tunnel behavior](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/).

## Run a pilot on your own host

1. **Prepare the host and images.** Use a dedicated test server, a new hostname
   in a DNS zone you control, and the prepared organizer and ticket images.
   Record the server ID and any volume, firewall, tunnel or DNS record created
   for the pilot. Restrict SSH to operators. Expose only the TLS reverse proxy
   and keep the application's HTTP and database ports on loopback.
2. **Start a synthetic instance.** Run the following on the test host from the
   matching source checkout. Replace `pilot.example.com` with the selected
   hostname. Configure the [TLS proxy](#put-the-instance-behind-https) for the
   same hostname and point the pilot DNS record at it. If using a hosted access
   policy, give the pilot testers access before sharing the URL.

```sh
state="$HOME/.local/state/festapp/host-pilot"
site="https://pilot.example.com"
python3 automation/self_hosted/preview.py up --profile standalone --demo \
  --state-dir "$state" --site-url "$site" \
  --organizer-app --web-image festapp/standalone-organizer:local \
  --edge-image festapp/standalone-edge:local
```

3. **Verify the rollout.** On the test host, run the synthetic checkout smoke
   check. From outside the host, verify the HTTPS certificate and the version
   returned by `/festapp-version.json`. In a browser, sign in with the generated
   demo organizer, open the organizer view and open
   `/form/park-concert-registration` over the pilot hostname. The private
   instance state records the demo sign-in credentials. If email is in scope,
   verify delivery and failure feedback using test recipients through the
   [service and provider guide](self_hosted_services.md#4-add-aws-email).

```sh
# On the test host
python3 automation/self_hosted/preview.py smoke \
  --state-dir "$HOME/.local/state/festapp/host-pilot" --test-order

# From a workstation with access to the site
curl --fail --show-error https://pilot.example.com/festapp-version.json
```

4. **Tear down the pilot.** Withdraw the DNS record or tunnel route created
   for this test and verify from outside the host that the hostname no longer
   serves the application. On the host, run `purge` to remove the synthetic
   instance and its database volumes. Delete the temporary server and any
   pilot-owned firewall, storage or email resources, then verify that their IDs
   are absent from the provider inventories.

```sh
python3 automation/self_hosted/preview.py purge \
  --state-dir "$HOME/.local/state/festapp/host-pilot"
```

Use `down` instead of `purge` if you intend to resume the same instance and
keep its data. Run `up --state-dir PATH` to restart it.

## Backup, restore and upgrade

The standalone profile supports cold encrypted backups. It includes the
PostgreSQL data volume, provider configuration and private instance state.
Keep the `age` identity separate from the encrypted archive. Preserve the
same provider image and source version for a recovery rehearsal.

```sh
state="$HOME/.local/state/festapp/standalone"
python3 automation/self_hosted/preview.py down --state-dir "$state"
python3 automation/self_hosted/preview.py backup --state-dir "$state" \
  --archive /absolute/private/festapp-backup.tar.gz.age --age-recipient AGE_RECIPIENT
python3 automation/self_hosted/preview.py restore \
  --state-dir "$HOME/.local/state/festapp/restored" --http-port 56580 --db-port 56582 \
  --archive /absolute/private/festapp-backup.tar.gz.age --age-identity /absolute/private/age-identity
python3 automation/self_hosted/preview.py up --state-dir "$HOME/.local/state/festapp/restored"
```

For a schema upgrade, stop the selected instance with `down` and run
`upgrade --archive NEW_ARCHIVE --age-recipient AGE_RECIPIENT` from the target
release checkout using the same state directory. The command creates the cold
backup first, applies the canonical forward migrations and checks schema
parity. Start the updated services with `up`. For recovery, restore the backup
into a new state directory and volume. Provider image changes and backup of
external object stores are separate operations.
