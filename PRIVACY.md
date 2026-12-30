# Privacy notice of the NAS setup

Last changed: 30 December 2026. This notice is about the scripts in this repository, by
Swiss_Hoppy.

**In short: the scripts collect nothing for the developer.** They need no account with the
developer and contain no advertising, statistics or tracking.

## What stays on your NAS

Your answers (such as the names of users and folders), the logs, the summary and the key
of your data stay on your NAS, unless you copy them elsewhere. Passwords and passphrases
are not written to `nas.conf` or the logs.

## What goes over the Internet

- **Downloads:** the setup and `nas update` get software from others, among them Debian,
  OpenMediaVault, Proxmox, Docker and GitHub. As with every download, their servers see
  your Internet address and what is requested.
- **Time:** if you allow it, the NAS asks time servers on the Internet.
- **Phone messages:** they go from the NAS to your phone inside your home network. Only if
  you choose iPhone, each message also sends ntfy.sh a wake-up call with a hash of the
  topic, never the message. It is passed on through Apple's push service. See the
  [privacy policy of ntfy](https://docs.ntfy.sh/privacy/).

Once the firewall is active, it blocks other Internet access of the NAS until you open it
with `nas internet on`.

## Other software

The programs that the setup installs, such as OpenMediaVault and
[PhotoStructure](https://photostructure.com/privacy/), are made by others, whose own
privacy terms apply. The same goes for GitHub, which shows the developer general numbers,
such as how often a file was downloaded.

## Changes and questions

Changes appear on this page with a new date. Please ask questions under
[Issues](https://github.com/swiss-hoppy/Debian-ZFS-NAS_OMV-Photostructure/issues).
Everyone can read them, so never post passwords, keys or your `nas.conf` there.
