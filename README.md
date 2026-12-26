# WiiM Universal Remote — Proxmox VE LXC

An independent, native LXC installer for [WiiM Universal Remote](https://github.com/gthibo/wiim-universal-remote), using the [Community Scripts](https://community-scripts.org/) framework. Docker is not required.

This repository contains deployment and update scripts, not a fork of the application. For application features, compatible devices, configuration, authentication, security guidance, bug reports and support, please refer to the [original project](https://github.com/gthibo/wiim-universal-remote#readme).

## Credits

- **Application author:** [Greg Thibodeaux (@gthibo)](https://github.com/gthibo), with portions derived from the WiiM Dashboard project by illiano. See the [upstream license](https://github.com/gthibo/wiim-universal-remote/blob/main/LICENSE).
- **LXC integration and maintenance:** Edwin Gallego ([alfaxhoz-rgb](https://github.com/alfaxhoz-rgb)).
- **Framework:** [tteck and the Community Scripts organization](https://github.com/community-scripts), using [community-scripts/core](https://github.com/community-scripts/core).

This is a personal integration, not an official Community Scripts offering or an official distribution maintained by the application author.

## Default configuration

| Setting | Default |
| --- | --- |
| Container | Unprivileged LXC |
| Operating system | Debian 13 |
| Architecture | AMD64 |
| CPU | 1 vCPU |
| Memory | 1,024 MiB |
| Disk | 7 GB |
| Node.js | 22.x |
| HTTP port | 3000 |
| Runtime user / group | `nextjs:nodejs` |
| Application source | Stable `vMAJOR.MINOR.PATCH` tags from the original repository |

The resource values are initial defaults, not guaranteed minimums. Building a new release while the existing service is running requires additional disk space and memory. Increase the container resources if needed, particularly for future releases.

## Installation

Use a Proxmox VE host shell as root. Review the [installer](ct/wiimuniversalremote.sh) and [installation script](install/wiimuniversalremote-install.sh) before executing them.

```bash
script=$(curl -fsSL https://raw.githubusercontent.com/alfaxhoz-rgb/wiim-universal-remote-lxc/main/ct/wiimuniversalremote.sh) && bash -c "$script"
```

The Community Scripts framework creates and configures the container. Once installation is complete, open:

```text
http://<LXC-IP>:3000
```

This script is intended for a **new container**. It does not automatically migrate an existing installation from a previous installer or change an existing service from root to a non-root account.

## Application configuration

| Path | Purpose |
| --- | --- |
| `/opt/wiimuniversalremote` | Application and standalone build |
| `/opt/wiimuniversalremote.env` | Optional environment settings |
| `/etc/wiimuniversalremote` | Optional external client certificates |
| `/etc/systemd/system/wiimuniversalremote.service` | Service configuration |
| `/root/.wiimuniversalremote` | Validated installed release tag |
| `/opt/wiimuniversalremote/.installed-version` | Internal release identity |

The installer leaves the application's original authentication behavior unchanged. No remote token is configured by default. Use a trusted local network; review the [upstream security guidance](https://github.com/gthibo/wiim-universal-remote/blob/main/SECURITY.md) before changing access or authentication.

Edit the environment file as root inside the LXC:

```bash
nano /opt/wiimuniversalremote.env
systemctl restart wiimuniversalremote
```

For the meaning of `REMOTE_TOKEN`, `LOG_REQUESTS` and the optional client certificate settings, consult the [upstream documentation](https://github.com/gthibo/wiim-universal-remote#readme). Keep the application port and bind address consistent with the service and health check. Do not place secrets inside the application directory.

If client certificates are required, store them outside the application tree. The installer creates the certificate directory with owner `root:nodejs` and mode `0750`. The service account must be able to read the certificate and private key but must not be able to modify them. For example, after placing the files in that directory:

```bash
chown root:nodejs /etc/wiimuniversalremote/client.{crt,key}
chmod 0640 /etc/wiimuniversalremote/client.{crt,key}
```

Configure the appropriate upstream variables in the environment file. The integration does not generate certificates or modify the upstream authentication mechanism.

## Security model

- The LXC is unprivileged by default.
- Installation, package management, source downloads and compilation use root inside the LXC. Review and trust the upstream code and its dependencies before running the installer or updater.
- At runtime, the systemd service uses the dedicated `nextjs` system account and `nodejs` system group, with automatically assigned non-root identifiers, a locked password, no home directory, no login shell and no additional groups.
- Application files are owned by root and are not writable by the application account. The environment file and release markers are root-only.
- The service has no Linux capabilities and uses `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem=strict`, `ProtectHome`, `RestrictSUIDSGID` and `UMask=0027`.
- No persistent writable data or cache directory is provisioned by default. Runtime behavior with the read-only filesystem must be verified against each supported release.
- The scripts consume the live Community Scripts framework and fetch the application from the original author's stable tags. They do not verify a maintainer signature or provide a reproducible/pinned framework build.

The integration does not modify the original application or its security logic. Consult its [security documentation](https://github.com/gthibo/wiim-universal-remote/blob/main/SECURITY.md) for application-specific findings and recommendations.

## Updating

Inside the LXC, as root:

```bash
update
```

This uses the Community Scripts update entry point associated with the installation. The integration queries the original upstream repository, selects an official tag matching the stable version format, rejects downgrades and does not track the development branch or pre-release tags. The integration selects the upstream version itself rather than honoring an arbitrary application version override.

The update procedure:

1. Takes an exclusive update lock and checks for incomplete transactions.
2. Validates the currently installed release and service.
3. Downloads the selected official tag and builds it in a separate staging directory, leaving the production directory and service in place.
4. Verifies the staged application and release identity.
5. Stops the service, preserves the old tree, and promotes the staged tree.
6. Starts the new service and requires an HTTP 200 response from its local `/api/health` endpoint and an active systemd service.
7. Records the new installed version and removes the rollback tree only after successful validation.

The environment file, systemd unit and external certificates remain outside the replaced application directory. The updater intentionally does not upgrade the Node.js runtime or operating system packages during the application transaction; maintain Debian and Node.js separately. Take a Proxmox backup or snapshot before any maintenance.

If the application build fails before the switch, the production tree is not replaced. If the switch or its initial health check fails before commit, the updater attempts to restore the previous release. Interrupted transactions are inspected and recovered on the next invocation of `update`, before looking for newer tags. A successful recovery stops the current invocation; run `update` again when ready to check for updates.

A committed release must pass validation again before cleanup. If it becomes unhealthy after commit, or the transaction/filesystem layout is inconsistent, the updater stops and retains the remaining evidence instead of guessing or deleting an unverified copy. Recovery is not a substitute for a Proxmox backup. Once cleanup finishes, the previous release is no longer retained locally. An interrupted build may leave staging files until the next successful cleanup.

Recovery is performed when the updater is invoked, not automatically at container boot. The framework and updater may still require network access to load their scripts. The service may temporarily be unavailable following a host failure or interruption during the switching phase.

### Diagnostics

Run inside the LXC:

```bash
systemctl status wiimuniversalremote --no-pager
systemctl show wiimuniversalremote -p User -p Group -p MainPID
journalctl -u wiimuniversalremote -n 100 --no-pager
curl --noproxy '*' -fsS http://127.0.0.1:3000/api/health
cat /root/.wiimuniversalremote
stat -c '%U:%G %a %n' /opt/wiimuniversalremote /opt/wiimuniversalremote.env
```

If an update cannot recover, do not manually delete the transaction, staging or rollback directories without understanding their contents. Inspect the service logs and release markers, and restore a known-good backup if necessary. Do not expose the environment file or private keys in issue reports.

## Validation before first publication

The non-root installation and transactional updater need end-to-end validation on a disposable Proxmox LXC. The earlier basic integration was tested by its maintainer; this hardened revision has had static checks and mocked transaction simulations, not a live deployment.

On a Linux system with Bash 4+ and GNU utilities, run the offline tests:

```bash
bash -n ct/wiimuniversalremote.sh
bash -n install/wiimuniversalremote-install.sh
python3 -m json.tool json/wiimuniversalremote.json >/dev/null
bash tests/test-update.sh
```

The transaction tests simulate service operations, ownership, application builds and HTTP responses; they do not contact upstream or run a real build or Proxmox service.

Recommended live validation checklist:

- [ ] Fresh installation on a disposable unprivileged AMD64 Debian 13 LXC with the default resources.
- [ ] Web interface, WiiM device discovery and controls work on port 3000.
- [ ] Service main process runs as `nextjs:nodejs` with the configured systemd restrictions.
- [ ] The runtime account cannot write to the application directory or read the root-only environment file directly.
- [ ] Optional authentication and client certificates work, if configured.
- [ ] Service restarts and container reboots successfully; application remains accessible.
- [ ] `update` reports no update if the installed tag is current.
- [ ] Update to a newer real upstream stable tag; verify version markers, unchanged configuration, resource usage and application health.
- [ ] Exercise rollback on an isolated test container or snapshot; do not manufacture upstream releases or test by corrupting a production container.

The integration intentionally follows the live Community Scripts core, so its compatibility must be maintained as that framework evolves.

## License

The deployment integration is distributed under the [MIT License](LICENSE). The upstream application is licensed separately by its [original authors](https://github.com/gthibo/wiim-universal-remote/blob/main/LICENSE).
