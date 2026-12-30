# Your own encrypted home NAS, set up with one command

Turns a PC with Debian 13 into a ZFS-based NAS with OpenMediaVault and [Photostructure](https://photostructure.com/): encrypted disks,
shared folders for every user, snapshots, a firewall and messages on your phone.
You answer some questions, the setup does the rest.

![The setup at work: the name of the NAS in big letters, a progress bar and the ten steps](pictures/setup-at-work.png)

> [!CAUTION]
> - **The disks that you choose for the NAS are erased.** The setup names them and
>   goes on only after you have typed `DESTROY`.
> - **Without its key nobody can open your data, not even you.** When the setup shows
>   you that page, copy the key's backup off the NAS. The backup has a passphrase of
>   its own: keep that one safe as well.
> - **Tested on one real NAS so far:** a complete installation. Updates and recoveries
>   were tested in virtual machines. There is no warranty, and a NAS does not replace a
>   backup.

## Jump start

1. **Install Debian 13** on a small system disk, with the data disks unplugged
   ([step by step](nas-setup/README.md#installing-debian-13)):
   - Set a password for `root`, and name the normal user `setup`.
   - For the disk, choose the way with **encrypted LVM**. The key of your data lies on
     this disk: without encryption, whoever takes the whole NAS has the key as well. In
     return the NAS asks for a passphrase at every start.
   - In the list of software, leave only **SSH server** and **standard system
     utilities** ticked.

   Then switch the PC off, connect the data disks and start it again.
2. **Log in from your computer** (PowerShell on Windows, the terminal on a Mac or on
   Linux) with the address of your NAS. The first time, answer `yes`, then type the
   password of `setup`:

   ```sh
   ssh setup@192.168.1.20
   ```

   (You don't know the address? Log in as `setup` at the screen of the NAS and type
   `hostname -I`.) Now become `root`, with the password of `root`:

   ```sh
   su -
   ```
3. **Paste this line.** It downloads the newest version and starts the setup:

   ```sh
   wget -qO- https://github.com/swiss-hoppy/Debian-ZFS-NAS_OMV-Photostructure/releases/latest/download/nas-setup.tar.gz | tar -xz -C /root && bash /root/nas-setup/00-install-all.sh
   ```

Enter takes the answer that the setup proposes. Leave this window open until the first
restart: closing it stops the setup. After each restart, log in as `root`
(`ssh root@192.168.1.20`) and press Enter: it goes on where it was. Allow about an hour.

- **`wget: command not found`?** Type `apt-get install wget ca-certificates`, then
  paste the line again.
- **You would rather look first?** Download `nas-setup.zip` from the
  [newest release](https://github.com/swiss-hoppy/Debian-ZFS-NAS_OMV-Photostructure/releases/latest),
  read the scripts, and copy them to the NAS as the [manual](nas-setup/README.md#tldr) says.

**Later, the same line** also

- **updates the setup** on your NAS: type `nas internet on` first, because the
  firewall blocks the download otherwise. Your settings stay.
- **brings the NAS back** when its system disk has died: **unplug the data disks**,
  install Debian on a new disk, connect them again, paste the line and answer
  `IMPORT`, never `WIPE`. You need the backup of the key and its passphrase
  ([Recovery](nas-setup/README.md#recovery-when-the-os-disk-dies)).

## What you get

| Area | What the setup makes of it |
|---|---|
| **Storage** | An encrypted ZFS pool, on mirrored disks or raidz, that unlocks by itself at the start |
| **Shared folders** | For Windows, Mac, Linux and phones; each open to all users, to some of them or to one |
| **Snapshots** | Older versions of your files, on Windows under "Previous Versions" |
| **Firewall** | Only your home network reaches the NAS, and the NAS reaches the Internet only when you allow it |
| **Watching** | Checks of the disks, and messages on your phone when something is wrong |
| **Apps** | If you like: Docker, and PhotoStructure for your photos |
| **Every day** | One command, `nas`, for the state of the NAS, a check, updates and restoring files; or OpenMediaVault's web page |

![The last page of the setup: the addresses of the NAS and its state, in green](pictures/nas-is-ready.png)

## What you need

- A PC with a 64-bit Intel or AMD processor and 4 GB of memory or more
- A small disk for the system (16 GB or more), and the disks for your data: two or
  more for a mirror, one if you can do without
- A wired network, and a screen and keyboard for the installation
- Secure Boot switched off in the PC's settings

**[The manual](nas-setup/README.md)** has every step, daily use, a failed disk, the
recovery, and what was tested and what was not.

## It goes well with

- **[nas-apps](https://github.com/swiss-hoppy/docker-app-fix-and-restore)** installs
  Docker apps on the NAS and brings them back after a new installation.

## Questions and problems

This is a hobby project. Questions and reports are welcome under **Issues**, but
nobody can promise an answer. Never post passwords, keys or your `nas.conf` there.

The scripts and the manual were written with the help of Claude, the AI assistant of Anthropic.
The project does not belong to Debian, OpenMediaVault, Proxmox or PhotoStructure.

What happens to your data: [privacy notice](PRIVACY.md).

## Licence

Copyright (C) 2026 The Swiss_Hoppy contributors. Free software under the GNU General
Public License, version 3 or (at your option) any later version
(`GPL-3.0-or-later`), without any warranty: see [`LICENSE`](LICENSE).
