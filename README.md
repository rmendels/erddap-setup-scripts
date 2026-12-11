# ERDDAP™ Cloud Setup

Scripts to get an ERDDAP™ server running on a fresh Linux VM (GCP, other
clouds) or an on-premises machine with as little hand work as possible.
Both scripts always install the **latest** ERDDAP™ release, ask questions to
fill in the required settings, and can be re-run to upgrade.

| Script | What you get |
| --- | --- |
| `erddap_setup.sh` | A traditional install: Temurin Java 25, Apache Tomcat 11, ERDDAP™ WAR, a `tomcat` user and an `erddap` systemd service. |
| `erddap_docker_setup.sh` | The official `erddap/erddap` Docker image, run with Docker Compose, with optional automatic HTTPS (Caddy + Let's Encrypt). Installs Docker if needed. |

Use one or the other on a machine, not both: both use port 8080 by default.
To switch from the native install to Docker, first run
`sudo systemctl disable --now erddap`.

### Upgrading

Re-running a script upgrades in place and keeps your settings and datasets.

For the native install, a re-run installs the newest Java 25, Tomcat 11 and
ERDDAP™ releases, which also moves an older Tomcat 10.1 install to Tomcat 11.
The new Tomcat goes in its own directory (`/usr/local/apache-tomcat-11.x.y`).
`/usr/local/tomcat_erddap` then points at it, and your `content/` folder
(`setup.xml`, `datasets.xml`) is copied over. The old Tomcat directory is left
in place; delete it once the new one works. To stay on Tomcat 10.1, run with
`TOMCAT_MAJOR=10`.

For Docker, the Tomcat version is whatever the official `erddap/erddap` image
ships with.

## Quick start

```bash
git clone https://github.com/rmendels/erddap-setup-scripts.git
cd erddap-setup-scripts
sudo ./erddap_setup.sh            # or: sudo ./erddap_docker_setup.sh
```

### Options

| Option | Script | Meaning |
| --- | --- | --- |
| `-y`, `--yes` | both | Ask nothing. Every question gets its default, or the value from an environment variable (see below). |
| `--erddap-version vX.Y.Z` | both | Install that release instead of the latest. |
| `--skip-setup-xml` | native | Leave `setup.xml` as the sample file for you to edit by hand. Same as answering **n** to "Fill in setup.xml from your answers?". |
| `--no-service` | native | Don't create or start the `erddap` systemd service. |
| `--dir DIR` | Docker | Project directory. Default `/opt/erddap` (`/var/lib/erddap` on Container-Optimized OS). |
| `--no-start` | Docker | Write the files but don't start the containers. |
| `-h`, `--help` | both | Show the built-in help. |

### Answering ahead of time

Every question can be answered with an environment variable, so the
scripts can run unattended, for example from a GCP VM startup script:

```bash
sudo ERDDAP_HOST=erddap.example.org DEPLOY_MODE=3 \
     ERDDAP_adminEmail=me@example.org ERDDAP_adminIndividualName="Jane Doe" \
     ./erddap_setup.sh -y
```

The variable for each question is listed in the tables below. Any
`ERDDAP_<tag>` variable is used for the setup.xml setting `<tag>`.

## The questions

Press **Enter** to accept the `[default]` shown. Questions marked
**required** have no usable default. ERDDAP™ refuses to start while
these still hold the sample values, so the script keeps asking until you
type something real. With `-y`, required questions get the sample value
and the script warns you at the end.

ERDDAP™ is strict about these settings. A value that is "almost right"
(a typo in an email, a URL without `https://`) will stop it from starting.

### Native install (`erddap_setup.sh`)

**Machine and network**

| Question | Variable | Default | Notes |
| --- | --- | --- | --- |
| Java heap for ERDDAP in MB | `ERDDAP_MEMORY_MB` | half of the machine's RAM (at least 1024) | Memory ERDDAP™ can use. The ERDDAP™ docs say no more than half the RAM. Written to Tomcat's `setenv.sh`. |
| How will users reach this ERDDAP? (1, 2 or 3) | `DEPLOY_MODE` | `1` | See [Deployment choices](#deployment-choices). |
| Public host name users will type | `ERDDAP_HOST` | the machine's host name; on GCP, the VM's external IP | Use the DNS name if there is one; an IP works for testing. Only used to build the URL defaults. |
| bigParentDirectory | `BIG_PARENT_DIR` | `/erddapData/` | Where ERDDAP™ keeps its cache, logs and flag files. Needs lots of disk and must be outside Tomcat. The script creates it, owned by `tomcat`. |
| Fill in setup.xml from your answers? | `FILL_SETUP_XML` (`yes` / `no`) | `y` | **y**: ask the questions below and write them into `setup.xml`. **n**: leave the sample `setup.xml`; the service is created but not started, and the script lists what you must edit. |

**setup.xml: server URLs** (only asked if you answered **y** above)

| Question | Variable | Default | Notes |
| --- | --- | --- | --- |
| baseUrl | `ERDDAP_baseUrl` | Option 1: `http://HOST:8080`. Options 2, 3: `https://HOST` | The start of every URL ERDDAP™ writes into its pages and metadata. Must match what users type, with no trailing `/` and no `/erddap`. |
| baseHttpsUrl | `ERDDAP_baseHttpsUrl` | Option 1: blank. Options 2, 3: `https://HOST` | The HTTPS version of baseUrl. Leave blank if there is no HTTPS. Needed for logins. |

**setup.xml: administrator contact.** This contact is shown publicly in
dataset metadata and on the server's pages.

| Question | Variable | Default |
| --- | --- | --- |
| Your name | `ERDDAP_adminIndividualName` | **required** |
| Your position | `ERDDAP_adminPosition` | `ERDDAP administrator` |
| Your email | `ERDDAP_adminEmail` | **required** |
| Phone | `ERDDAP_adminPhone` | **required** (e.g. `+1 831-555-1234`) |
| Institution | `ERDDAP_adminInstitution` | **required** |
| Institution URL | `ERDDAP_adminInstitutionUrl` | **required** (a full `https://...` URL) |
| Street address | `ERDDAP_adminAddress` | **required** |
| City | `ERDDAP_adminCity` | **required** |
| State / province | `ERDDAP_adminStateOrProvince` | **required** |
| Postal code | `ERDDAP_adminPostalCode` | **required** |
| Country | `ERDDAP_adminCountry` | `USA` |

**setup.xml: email.** ERDDAP™ emails status reports, errors and users'
subscription notices.

| Question | Variable | Default | Notes |
| --- | --- | --- | --- |
| Send ALL reports and errors to | `ERDDAP_emailEverythingTo` | your email | Can be a comma-separated list. |
| Send daily reports to | `ERDDAP_emailDailyReportsTo` | your email | Blank = no daily report. |
| SMTP host | `ERDDAP_emailSmtpHost` | blank | **Blank turns email off**, which is fine to start with. The remaining email questions are only asked if you give a host. |
| SMTP port | `ERDDAP_emailSmtpPort` | `587` | GCP blocks outbound port 25; use 587 or a relay service. |
| From address | `ERDDAP_emailFromAddress` | your email | |
| SMTP user name | `ERDDAP_emailUserName` | the From address | |
| SMTP password | `ERDDAP_emailPassword` | blank (typing is hidden) | Stored in `setup.xml`, which only the `tomcat` user can read. |
| Extra mail properties | `ERDDAP_emailProperties` | `mail.smtp.starttls.enable\|true` for port 587, otherwise blank | Java mail settings as `name\|value\|name\|value`. The default is right for most providers on port 587. |

**Set without asking.** The script also sets these in `setup.xml`:
`bigParentDirectory` (your answer above), `fontFamily` = `DejaVu Sans`
(the script installs that font), and `flagKeyKey` = a random value.

**Only asked on a re-run:** "setup.xml looks already customized. Overwrite
those settings with your answers?" Default **n**. If you answer **y**, a
dated backup of the old file is kept next to it.

### Docker install (`erddap_docker_setup.sh`)

The Docker image takes its settings from `ERDDAP_*` environment variables
instead of `setup.xml`. The script writes your answers to `erddap.env`.

**Asked first, only when it applies**

| Question | Default | When |
| --- | --- | --- |
| Install Docker Engine + compose plugin with Docker's official script? | `y` | Docker isn't installed. If your IT group manages Docker, answer **n** and have them install it. |
| Keep the existing settings (just upgrade/restart)? | `y` | A previous run left `erddap.env` in the project directory. **y** skips every other question. **n** asks them all again. |

**Machine and network**

| Question | Variable | Default | Notes |
| --- | --- | --- | --- |
| Java heap for ERDDAP in MB | `ERDDAP_MEMORY_MB` | half of the machine's RAM (at least 1024) | The container's memory limit is set a bit above this. |
| How will users reach this ERDDAP? (1, 2 or 3) | `DEPLOY_MODE` | `1` | See [Deployment choices](#deployment-choices). |
| Public host name users will type | `ERDDAP_HOST` | the machine's host name; on GCP, the VM's external IP | For option 2 this **must** be a DNS name that already points at this machine, or Let's Encrypt can't issue a certificate. |
| Port on this machine for ERDDAP's HTTP | `HTTP_PORT` | `8080` | The host port mapped to the container's port 8080. If the port is already in use, the script says by what and asks for another. |

**ERDDAP settings.** These are the same questions, defaults and notes as the
native install's [URL](#native-install-erddap_setupsh), administrator contact
and email tables above. Two differences:
- In option 1, baseUrl defaults to `http://HOST:PORT`, or `http://HOST` if the port is 80.
- The SMTP password is stored in `erddap.env`, which only root can read.

**Set without asking:** `ERDDAP_bigParentDirectory=/erddapData/` (inside
the container; it is the project's `erddapData/` folder) and
`ERDDAP_MEMORY`. The image generates its own `flagKeyKey`.

### Deployment choices

| Option | Native install | Docker install | Use it for |
| --- | --- | --- | --- |
| **1** | Tomcat on port 8080, plain HTTP | Container on `HTTP_PORT`, plain HTTP | Testing, or internal servers. |
| **2** | Tomcat listens only on `127.0.0.1:8080`. You put nginx, Apache or Caddy in front for HTTPS; the script prints example settings. | A Caddy container gets a Let's Encrypt certificate automatically. ERDDAP is reachable only through Caddy on ports 80/443. | A single public server with its own DNS name. |
| **3** | Tomcat on 8080, trusting the `X-Forwarded-*` headers from GCP's load balancers | Container on `HTTP_PORT`; HTTPS handled outside | A GCP (or other cloud) HTTPS load balancer, or a proxy you already run. |

## After running

The settings written are a **first pass**. Review them by hand:

* native install: `/usr/local/tomcat_erddap/content/erddap/setup.xml`, then
  `sudo systemctl restart erddap`. If you chose not to have the script fill it
  in, at least set `bigParentDirectory`, `baseUrl`, `baseHttpsUrl`, every
  `admin*` field, the email fields, `flagKeyKey` and
  `fontFamily` (`DejaVu Sans`), then `sudo systemctl start erddap`.
* Docker: `/opt/erddap/erddap.env` (each `ERDDAP_<name>` overrides `<name>`
  in setup.xml), then `cd /opt/erddap && sudo docker compose up -d`. A plain
  `restart` does not pick up a changed `erddap.env`.

Then add your own datasets to `datasets.xml` (start with `GenerateDatasetsXml.sh`).

## Everyday commands

| | Native install | Docker install (run in `/opt/erddap`) |
| --- | --- | --- |
| Start | `sudo systemctl start erddap` | `sudo docker compose up -d` |
| Stop | `sudo systemctl stop erddap` | `sudo docker compose down` |
| Restart | `sudo systemctl restart erddap` | `sudo docker compose restart` |
| Status | `systemctl status erddap` | `sudo docker compose ps` |
| Tomcat log | `/usr/local/tomcat_erddap/logs/` | `sudo docker compose logs erddap` |
| ERDDAP™ log | `/erddapData/logs/log.txt` | `/opt/erddap/erddapData/logs/log.txt` |
| Quick check | `curl http://localhost:8080/erddap/status.html` | same, with your `HTTP_PORT` |

## If ERDDAP™ doesn't start

A 404 for `/erddap/...` while Tomcat is running means the ERDDAP™ app
failed to start. `catalina.*.log` only says "One or more listeners failed
to start". The real error is in:

* `/usr/local/tomcat_erddap/logs/localhost.<date>.log` (native), or
  `sudo docker compose exec erddap sh -c 'grep -A 30 SEVERE /usr/local/tomcat/logs/localhost.*.log'` (Docker)
* ERDDAP™'s own log, `log.txt` in bigParentDirectory's `logs/` folder

The usual cause is a sample or malformed value in setup.xml (or
`erddap.env`): the `admin*` fields, `baseUrl` or `baseHttpsUrl`.

## On-prem vs. GCP

The ERDDAP™ install (native or container) is the same in both places. What
differs is around it: firewall rules (GCP VPC firewall), a static external IP
and DNS name, who handles HTTPS (Caddy on the VM, or a GCP HTTPS load
balancer), and disk for data. The scripts detect a GCE VM and print the
matching `gcloud` firewall commands.

## License

These scripts are dedicated to the public domain under
[CC0 1.0 Universal](LICENSE): you may copy, change and use them for any
purpose, without asking. They come with no warranty. ERDDAP™ itself, Tomcat,
Java and Docker have their own licenses.
