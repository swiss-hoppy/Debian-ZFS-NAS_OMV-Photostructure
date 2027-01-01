# NAS setup for OpenMediaVault 8 / Debian 13 — Version 2027-01_01

A guided, repeatable installation of a home NAS on Debian 13 with
OpenMediaVault 8: an encrypted ZFS pool, SMB shares with per-user access,
snapshots with Windows "Previous Versions", a LAN-only firewall, S.M.A.R.T.
monitoring, Docker apps and messages on your phone. What OMV can manage is set
through its own interfaces, so it shows up in the web UI and can be changed there.

You install Debian yourself; then one script takes over. It asks what it needs
as it goes - who uses the NAS, which shared folders to create, who may open
them, which snapshots to keep - and proposes an answer each time. The answers
are saved, so running a step again, or rebuilding after an OS reinstall, does
not ask twice. Afterwards one command, `nas`, covers the everyday jobs.

**Before you start:**

- **The disks that you choose for the pool are erased,** after you have typed
  `DESTROY`.
- **Without its key nobody can open your data, not even you.** Copy the key's backup
  off the NAS when the setup says so, and keep its passphrase.
- **There is no warranty** ([Licence](#licence)), and a NAS does not replace a backup.
  [What was tested, and what was not](#what-was-tested-and-what-was-not) says on which
  hardware it ran.

## TL;DR

1. **Install Debian 13** on the small OS disk, the data disks not connected
   yet: a root password, a normal user (e.g. `setup`), only "SSH server" and
   "standard system utilities" ([Installing Debian 13](#installing-debian-13)).
2. **Log in to the NAS** from your PC (Windows: PowerShell) and become root:
   `ssh setup@<NAS address>`, then `su -` with root's password. The address: log in
   as `setup` at the screen of the NAS and type `hostname -I`. The first connection
   asks whether to go on: type `yes`.
3. **Download the newest version and start it** with this line:

   ```bash
   wget -qO- https://github.com/swiss-hoppy/Debian-ZFS-NAS_OMV-Photostructure/releases/latest/download/nas-setup.tar.gz | tar -xz -C /root && bash /root/nas-setup/00-install-all.sh
   ```

   Better inside tmux, so a dropped connection does not stop it: type
   `apt-get install tmux` and `tmux -2 new -s nas-setup` before the line. Or copy the
   folder from your PC: unpack `nas-setup.zip` from the
   [newest release](https://github.com/swiss-hoppy/Debian-ZFS-NAS_OMV-Photostructure/releases/latest)
   and type, in the folder that holds `nas-setup` (Windows unpacks into one more folder
   of that name: go into it first), `scp -r nas-setup setup@<NAS address>:`. Then log in
   as `setup` and type
   `bash nas-setup/00-install-all.sh`: it asks for root's password, moves itself to
   `/root/nas-setup` and begins.
4. **Answer its questions** - Enter takes the proposal in [brackets]. The
   first one: **NEW** (a new NAS) or **IMPORT** (Debian reinstalled, the pool
   and its data are kept - see [Recovery](#recovery-when-the-os-disk-dies)).
   For a new pool, step 02 asks for a **passphrase for the backup of the
   encryption key** and its recovery sheet: choose one you will not forget and
   keep it apart from them. After each reboot, **log in as root**
   (`ssh root@<NAS address>`) and answer `y` to continue; with an encrypted OS
   disk, type its passphrase at the console first.
5. **At the end,** copy four files off the NAS:
   `/root/zfs-key-backups/<pool>.key.enc` and `/root/nas-key-sheet.txt.enc`
   (the key's backup and its recovery sheet - both encrypted, so a USB stick
   or the cloud is fine), `/root/NAS-SETUP-SUMMARY.txt` and
   `/root/nas-setup/nas.conf`. Keep the folder `nas-setup` (or its ZIP file)
   with them: a recovery starts with it.
6. **Every day:** `nas` shows the NAS at a glance; `nas help` lists the rest.
   **Once a month:** `nas update` - no update comes by itself.

## Contents

- [What you get](#what-you-get) · [Requirements](#requirements) ·
  [Installing Debian 13](#installing-debian-13) · [The files](#the-files)
- [Running the setup](#running-the-setup) ·
  [The encryption key and its backup](#the-encryption-key-and-its-backup) ·
  [Your answers: nas.conf](#your-answers-nasconf)
- [The steps in detail](#the-steps-in-detail):
  [01](#01---base-system-and-omv) · [02](#02---the-encrypted-zfs-pool) ·
  [03](#03---users-shared-folders-and-apps) ·
  [04](#04---firewall-and-the-internet-switch) ·
  [05](#05---the-account-from-the-debian-installation) · [06](#06---cpu-power) ·
  [07](#07---snapshots-and-previous-versions) · [08](#08---admin-access) ·
  [09](#09---smart-monitoring) · [10](#10---notifications-on-your-phone)
- [Daily use](#daily-use) · [The welcome banner](#the-welcome-banner) ·
  [After updates and upgrades](#after-updates-and-upgrades) ·
  [When a data disk fails](#when-a-data-disk-fails) ·
  [Recovery when the OS disk dies](#recovery-when-the-os-disk-dies) ·
  [The setup summary](#the-setup-summary)
- [Reading the scripts](#reading-the-scripts) ·
  [What was tested](#what-was-tested-and-what-was-not) ·
  [Version history](#version-history) · [Licence](#licence)

## What you get

| Area | What the scripts do |
|---|---|
| Base | OMV 8, Proxmox kernel (prebuilt ZFS module), no sleep, daily flush of the RAM log cache |
| Storage | Natively encrypted ZFS pool (mirror pairs, raidz1/2/3 or one disk), one dataset per shared folder with a fitting recordsize, an emergency reserve, a monthly scrub |
| Key | The pool unlocks by itself at boot; the key's backup and its recovery sheet (the key as text and the way back) are encrypted with your passphrase, so their copies can go anywhere |
| Users and shares | The users you name, each with their own password; shared folders open to all users, to selected users or private to one. Access is tested as each real user. Numeric IDs are kept on the pool, so files keep their owners after an OS reinstall |
| Apps | Optional: Docker with OMV's Compose plugin; PhotoStructure as an example app (its own account, photos read-only) |
| Firewall | Only your LAN reaches the NAS; the Internet is closed by default (`nas internet on` opens it for a while); containers are isolated; IPv6 is off |
| Snapshots | OMV Snapshot Jobs per shared folder from a plan you confirm, with a self-test of the pruning; restore through Windows "Previous Versions" or `nas restore` |
| Monitoring | S.M.A.R.T. on every disk with scheduled self-tests; `nas check` looks at everything and says what to do |
| Phone | Messages from the NAS itself, inside your home network (app ntfy): a failing disk at once, every problem of the daily check, a weekly "all is well" note |
| Everyday | The command `nas`: status, `nas check`, `nas update`, `nas restore`, `nas key` ... |
| Admin | Web UI password, HTTPS, optional key-only SSH (each undone by itself if you do not confirm) |
| Fun | Your NAS's name in big shadowed letters with a colour sweep at every root login, and a status line |

## Requirements

- An x86-64 machine with **one small disk for the operating system** (16 GB or
  more) and the data disks for the pool: 2+ for a mirror, 3+ for raidz1, 4+ for
  raidz2, 5+ for raidz3, 1 for a single disk without redundancy.
- **Debian 13, installed by you** (next section).
- A wired network with DHCP. Give the NAS a fixed address in your router.
- About an hour, and console access (screen and keyboard, or a remote console
  such as PiKVM) for the first start and the reboots. With an encrypted OS
  disk (recommended) its passphrase is typed there at every start.
- **UEFI Secure Boot off** (Hyper-V: VM > Settings > Security). The Proxmox
  kernel is signed by Proxmox, and Debian's boot loader refuses it while Secure
  Boot is on; the setup stops before step 01 if it is on.

## Installing Debian 13

1. Download the Debian 13 "netinst" image for amd64 from debian.org and write
   it to a USB stick (balenaEtcher, Rufus in DD mode, or `dd`).
2. **Take the data disks out of the way:** pull the data cables of the SATA
   disks. The installer erases the disk that is chosen there, and it can put
   the boot loader on a wrong one. (NVMe disks stay in: tell them apart by
   their size.)
3. Install it with these answers:
   - **host name:** e.g. `homenas` - or leave `debian`: the setup asks again;
   - **a root password** - the setup runs as root;
   - **a normal user** (the installer insists on one): a name you will not want
     for a NAS user, e.g. `setup` - the setup refuses NAS users of that name,
     and step 05 removes the account at the end;
   - **the disk:** the small OS disk, never a pool disk. Recommended:
     **"Guided - use entire disk and set up encrypted LVM"** (see below);
     "Guided - use entire disk" works as well;
   - **software:** only "SSH server" and "standard system utilities";
   - **the GRUB boot loader** (asked on an older PC): on the same small disk.
4. Boot Debian once, log in as root, type `poweroff`, connect the data disks
   and switch the NAS on again. (Debian does not start now? Make the small disk
   the first start device in the firmware of the PC.)
5. Get the scripts onto the NAS: the line in step 3 of the [TL;DR](#tldr), typed as
   root, downloads and starts them. Or copy the `nas-setup` folder, either over the
   network as the normal user - `scp -r nas-setup setup@<NAS address>:` (Debian lets
   root log in over SSH only with a key) - or from a USB stick as root at the console
   (`lsblk` shows the name of the stick in place of `sdX1`):
   `mount /dev/sdX1 /mnt && cp -r /mnt/nas-setup /root/ && umount /mnt`.
6. If you copied the folder, start the master: `bash nas-setup/00-install-all.sh`.
   As the normal user it asks for root's password (`su`; a member of the group
   `sudo` types their own password) and starts again as root. Started from a folder
   outside `/root` (a home folder, `/tmp`, a shared folder, a USB stick), it moves
   its files to `/root/nas-setup` and goes on from there.

Good to know:

- **Over SSH, use tmux** for the first start (see the TL;DR). From the first
  reboot on the login prompt starts the setup inside tmux by itself; after a
  dropped connection, log in again and answer the question (or
  `tmux -2 attach -t nas-setup`).
- **After step 01, log in as root.** OMV takes over SSH: only root (and the
  group `_ssh`) may log in, so use `ssh root@<NAS address>` with root's
  password (step 08 offers key-only login). Editors that work over SSH (VS Code
  Remote-SSH) connect as root too and need TCP forwarding: Services > SSH >
  TCP forwarding. Do not edit `/etc/ssh/sshd_config` - OMV rewrites it.
- **Why encrypt the OS disk:** the pool's key lives on the OS disk, so that the
  pool unlocks by itself at every boot. Whoever has the OS disk has the key - a
  stolen NAS, or an OS disk sold or sent in for warranty, gives the data away
  unless the OS disk is encrypted too. With LUKS the NAS asks for a passphrase
  at every start, before Debian runs.
- **That passphrase is typed at the console** (there is no network before
  Debian runs) - also after the setup's reboots, after updates and after a
  power cut: until somebody has typed it there are no shared folders and no
  messages on the phone. A remote console makes that easy: PiKVM, JetKVM,
  NanoKVM, or the mainboard's IPMI, iDRAC, iLO or Intel AMT.
- **Secure Boot:** switch it off in the firmware (a Hyper-V VM: Settings >
  Security > "Enable Secure Boot"). Debian itself would boot with it, but the
  Proxmox kernel the setup installs would not. If you have enrolled Proxmox's
  signing key yourself: `NAS_SECUREBOOT_OK=1 bash 00-install-all.sh`.

## The files

| File | What it is |
|---|---|
| `00-install-all.sh` | The master script: runs steps 01-10 in order, handles the reboots, ends with the summary |
| `01-prepare-debian-omv.sh` | APT sources, upgrades, OMV 8, Proxmox kernel |
| `02-setup-zfs-native-crypto.sh` | The encrypted pool, the key's backup and recovery sheet (creating is destructive; `--import` and `--refresh` never touch data) |
| `03-setup-services-docker.sh` | Users, shared folders (datasets), SMB shares, access, Docker, Compose, PhotoStructure |
| `04-setup-firewall.sh` | LAN-only firewall and the Internet switch `nas-internet` |
| `05-remove-installer-user.sh` | Removes the account made while installing Debian |
| `06-cpu-power.sh` | CPU frequency: as chosen in OMV, else low when idle, fast under load |
| `07-zfs-snapshot-jobs.sh` | Automatic snapshots and Windows "Previous Versions" |
| `08-harden-admin-access.sh` | Web UI password, HTTPS, key-only SSH |
| `09-smart-monitoring.sh` | S.M.A.R.T. monitoring and self-tests; installs `nas-smart` |
| `10-phone-notifications.sh` | Notifications on your phone: the ntfy server, ZFS events, the daily check |
| `nas-conf.sh` | The questions, the saved answers (`nas.conf`), the key's encrypted backup and recovery sheet (a library, not run directly) |
| `nas-lib.sh` | OMV RPC helpers shared by the steps (not run directly) |
| `nas-screen.sh` | The picture of the progress that the setup shows (used by `00-install-all.sh`, not run directly) |
| `release-debian13.conf` | The release the scripts run on: Debian 13 with OMV 8 (data only, read by `nas-conf.sh`; a new release gets a file of its own) |
| `nas.sh` | The everyday command (installed as `nas`) |
| `nas-key.sh` | The key: check, encrypted backup and recovery sheet, test a copy (installed as `nas-key`; also `nas key`) |
| `nas-notify.sh` | The phone messages; status, test, the phone's set-up (installed as `nas-notify`) |
| `nas-banner.sh` | The welcome banner (installed as `nas-banner`) |
| `nas-summary.sh` | Writes `/root/NAS-SETUP-SUMMARY.txt` (installed as `nas-summary`) |
| `nas-after-update.sh` | The read-only check behind `nas check` (installed as `nas-after-update`) |
| `LICENSE` | The licence: GNU General Public License, version 3 (see [Licence](#licence)) |

Every script starts with a comment that describes it in full; most print it
with `--help`. `nas.conf` appears next to them during the setup.

## Running the setup

```bash
bash 00-install-all.sh                 # run / continue
bash 00-install-all.sh --details       # the same, with all technical output on the screen
bash 00-install-all.sh --status        # show progress only
bash 00-install-all.sh --rerun 03      # add users or shared folders (later: nas add)
bash 00-install-all.sh --rerun 07      # change the snapshot plan (later: nas snapshots)
bash 00-install-all.sh --rerun 10      # the phone notifications (later: nas notify setup)
NAS_KERNEL=debian bash 00-install-all.sh   # keep the Debian kernel (remembered)
```

**What you see.** While it works, the setup shows a picture of its progress
in place of the technical output of Debian and OMV:

```text
  NAS SETUP                                         Step 3 of 10
  ██████████████████████████████░░░░░░░░░░░░░░░░░░░░░░░░░   55 %

   ✔ Debian and OpenMediaVault
   ✔ Encrypted storage
   ▶ Users, folders and apps
       Downloading PhotoStructure ...                 1 min 12 s
     Firewall
     Snapshots
     ...
```

- **The name of your NAS** stands on top in big letters
  ([the welcome banner](#the-welcome-banner)), in a window with 29 lines or more.
- **Questions** come on pages of their own, one topic at a time. What you type
  while it works is ignored, so a key pressed too early answers nothing. A
  command that a page names needs a window of its own.
- **Red** is what you must not miss, or what is wrong; **green** is what is done, or
  as it should be. The words say it too.
- **"Please read this"** is a page after a step: what you should know, or do by
  hand. It comes only when there is something to say.
- **When something fails,** a page says what the setup was doing, why it stopped
  and what the last lines of the output were. "Try step N again now?" repeats
  the step; what was finished stays finished.
- **The bar** is an estimate: it goes by the steps and, within a step, by the time
  that it usually takes. When a step takes longer, e.g. on a slow Internet line,
  the bar moves ever more slowly.
- **You may close the window** when the setup runs inside tmux (the picture says
  so): log in again and you are back in it.

**The technical output** is kept, all of it, in `/var/log/nas-setup/`: one file for
each run of a step (`step-NN-*.log`) and, with the picture, one of the setup
itself (`00-*.log`). With `--details` everything is on the screen as well, as it
comes; the setup remembers that until it is complete. A terminal that cannot
show the picture gets the details, too.

`--rerun` takes 01 and 03-10. Progress is kept in `/var/lib/nas-setup/state`.
Once the master has run, every step can also be run directly from a root login,
e.g. `bash 07-zfs-snapshot-jobs.sh`; it then shows its technical output.

**What you are asked, and when.** Every question has a default in [brackets];
Enter takes it.

| When | Question | Default |
|---|---|---|
| First start | **NEW or IMPORT:** a new NAS, or the pool of an earlier installation kept (Debian reinstalled); a name for the login banner (NEW only: with IMPORT it comes from the pool); the host name - letters, digits and `-` (a name like "My NAS" is turned into `my-nas` and proposed; with IMPORT, the name the NAS had before - it is on the recovery sheet) | IMPORT if the disks hold a ZFS pool, else NEW; the host name / the banner name in lower case |
| Before step 02 | NEW or IMPORT once more (not after NEW when no disk holds a pool); `IMPORT` or `WIPE` typed when the disks hold a pool | the first start's answer |
| Step 02 | The pool's name; how the disks work together (mirror, raidz1/2/3, single); which disks; **a passphrase for the key's backup and recovery sheet** (twice, 12+ characters); `DESTROY` to wipe the disks | `tank`; mirror (single for one disk, raidz1 for three) |
| After step 02 (IMPORT) | "Call this NAS '...' again?" - when the configuration on the pool records another host name than this installation's (2026-12_06 or newer) | yes |
| Step 03 | **Users:** a name, the password twice (hidden, 8+ characters), "Add another user?" | - |
| Step 03 | **Shared folders:** a suggestion from the users (a private folder each, Media, Photos, Music, Downloads) to keep, change or remove, then "Add another shared folder?". For each: name, what it holds (sets the recordsize), shared on the network, who may open it | see [nas.conf](#your-answers-nasconf) |
| Step 03 | **Apps:** Docker with the Compose plugin; PhotoStructure (photo folder, port) | Docker yes, PhotoStructure no |
| Step 03 | **Missing passwords**, together on one page before the work: for users of `nas.conf` that have no account yet (after a recovery, or added to the file by hand) | - |
| Step 04 | LAN subnet, time server; `KEEP` | the network of the NAS's own address, or `LAN_V4` from `nas.conf`; your router, if it gives the time |
| Step 05 | Which account to remove (if not `debian`); `REMOVE`; Enter to look again while somebody is still logged in with that account | - |
| Step 07 | **The snapshot plan:** the proposal, folder by folder, or no snapshots | by what each folder holds |
| Step 08 | The web UI admin's password, HTTPS, key-only SSH; `KEEP` | - |
| Step 10 | **Which phone:** Android, iPhone or none; the app (a QR code for Android), a test message - "Did it arrive?" | Android |

**What the master takes care of**

- **Root and its folder:** started by another account it asks for root's
  password and starts again as root, with the same options. Started from a
  folder outside `/root` - a home folder (step 05 deletes the installer's
  home), `/tmp`, a shared folder, a USB stick - it moves its files to
  `/root/nas-setup`: newer scripts replace the ones there, a `nas.conf` there
  is kept, two different `nas.conf` stop it. Everything is copied first, so a
  failure moves nothing. A folder reached through a link counts as the folder
  the link leads to. (`nas add`, `nas snapshots` and `nas notify setup`
  later start the master from its folder as root: it must be a folder that
  only root can write.)
- **The answers in use:** when the setup last ran in another folder and the
  `nas.conf` next to the scripts differs from the one the NAS works with
  (`/etc/nas-setup/nas.conf`), the master stops before it reads either: the
  file may be an older one. Its message names both files and the command for
  either way on. It stops in the same way before a move to `/root/nas-setup`
  would bring such a file there, and nothing is moved. A folder that is
  moved takes its record along: the `nas.conf` of the folder the setup last
  ran in stays the setup's own, also when it was changed by hand for a
  `--rerun`.
- **Checks first:** Internet, free space on the OS disk and on `/boot`, RAM, a
  root password, Secure Boot, free disks for the pool, a USB stick left in; a
  start with `sh` instead of `bash`. Only one setup session at a time.
- **Host name:** set at the first start, before OMV is installed, with the
  `127.0.1.1` line of `/etc/hosts`. Later: web UI, Network > General.
  `nas.conf` records it (`NAS_HOSTNAME`), at the first start and at the end
  of every run - a name changed in the web UI too. After an OS reinstall
  (IMPORT) the name recorded on the pool is offered again after step 02, and
  set through OMV.
- **What must not be missed** is shown in bold red on the screen: log in as
  root after a reboot, copy the key's backup and sheet off the NAS, the data a
  step destroys (`NO_COLOR=1` switches the colour off). Logging in with
  another account while the setup is not finished says, in bold red, that it
  continues as root (`su -`).
- **Reboots:** "Reboot now?" after steps 01 and 02; it continues after the
  reboot. If the Proxmox kernel is not running when step 02 is due, it
  installs it - or finishes an installation that broke off - and asks for one
  more reboot; if that reboot still starts another kernel, it says why instead
  of asking again.
- **A power cut while the setup works:** switch the NAS on, log in as root and
  press Enter. The setup completes what was cut off and goes on. If it was just
  creating the encrypted storage, it finds a pool on the disks and asks IMPORT or
  WIPE: IMPORT goes on with that new storage. A power cut in step 01 can damage
  Debian or OpenMediaVault. If the setup then stops at the same place at every
  try, install Debian anew: a new NAS holds none of your files yet. If yours
  holds files already, follow [Recovery](#recovery-when-the-os-disk-dies).
- **The NAS stops at `grub>`** (a power cut during or right after an update): type
  `configfile $prefix/grub.cfg` and press Enter. The keyboard is a US one there:
  `$` is Shift+4, `/` is the key left of the right Shift. The NAS starts; log in,
  then run `nas update` and `grub-install`.
- **Choosing the pool disks:** a numbered list with size, model (left out when
  there are many disks), serial number and what is on them now. The OS disk is
  never listed; USB sticks and old pools are pointed out. Before `DESTROY` you
  see the chosen disks again, the usable space and a warning for disks of
  different sizes.
- **NEW or IMPORT:** the first start asks whether this is a new NAS or a
  reinstalled one whose pool is kept; IMPORT is proposed when a disk holds a
  ZFS pool. A disk is recognized by what Linux found at boot (lsblk) and, if
  that found nothing, by probing its partitions again (blkid -p) - but the
  answer is yours either way: IMPORT also works when no disk was recognized
  (step 02 then installs ZFS and searches the disks itself). Before step 02 it
  asks once more, with that answer as the proposal.
- **Never destroys an existing pool:** if the disks carry a pool that is not
  imported, it asks IMPORT or WIPE (typed). After step 02 it checks that the
  pool is imported, unlocked and mounted. With IMPORT, the configuration the
  pool keeps (users, shared folders, settings) is offered in place of the
  first start's answers.
- **The key's backup and recovery sheet:** on a NAS set up by an older
  version, whose backup is an unencrypted `<pool>.key.bak` (or that has none),
  it offers to make both, encrypted - it asks for a passphrase and deletes the
  plain copy. A NAS set up with 2026-11_03 or _04 has the encrypted backup but
  no sheet yet: it offers the sheet, with the backup's passphrase.
- **Systems set up by hand:** finished steps are detected and skipped.
- **Newer scripts on a NAS that is set up:** as root, type `nas internet on` and
  then the line in step 3 of the [TL;DR](#tldr): it puts the newest version over the
  old one and starts it. Or copy the new folder over the old one, from your computer:
  `scp -r nas-setup root@<NAS address>:` (nothing after the colon), and run
  `bash /root/nas-setup/00-install-all.sh` once as root. It renews the tools, the
  login scripts and an older firewall tool (same settings, no questions), and its
  last page names the version that the NAS has now. (Does it name none, or an older
  one? Then the folder landed one level too deep, in `/root/nas-setup/nas-setup`:
  copy it again with the command above. Once 2026-12_11 is installed, the setup finds
  it there by itself.)
- **A busy package system:** when apt's timer or OMV's update check holds the
  lock, the steps and `nas update` wait for it (at most 15 minutes) instead of
  stopping at "Could not get lock".
- **ARM machines** get the Debian kernel (there is no Proxmox kernel for them).
  Scripts with Windows line endings are repaired.
- **At the end** it installs the tools (`nas`, `nas-key`, `nas-notify`,
  `nas-summary`, `nas-banner`, `nas-after-update`) and writes the summary. Then
  come three pages: the files to copy off the NAS, what is still to do, and an
  overview that stays on the screen: how to reach the NAS (shared folders, web
  page, SSH) and how it is (pool, key, disks, snapshots, Internet, phone). The
  complete summary is in a file (`nas summary` shows it). What it marks as a
  problem comes first, on a page "Please read this". The setup is complete when
  you have gone through these pages: if the window is closed before that, the
  next login shows them again.

## The encryption key and its backup

Without the key the data on the pool is lost forever - also for you. The
setup keeps it in three files:

| | Where | What it is |
|---|---|---|
| **The key** | `/etc/zfs/keys/<pool>.key` (mode 0400) | 32 random bytes, made by step 02. The pool unlocks with it at every boot (`zfs-load-key.service`), so it stays on the OS disk - protect that disk with LUKS (see [Installing Debian 13](#installing-debian-13)). |
| **Its backup** | `/root/zfs-key-backups/<pool>.key.enc` (mode 0400) | The key, **encrypted with your passphrase** (asked by step 02 before the disks are wiped). Step 02 `--import` reads it back in one go. |
| **Its recovery sheet** | `/root/nas-key-sheet.txt.enc` (mode 0400) | A page of text, **encrypted with the same passphrase**: the key as 64 hex characters, its fingerprint and the steps back to your data. Opened, it can be read or printed anywhere, and the key typed from it. |

Copy both encrypted files off the NAS - a USB stick, the cloud, a password
manager: without the passphrase they are useless. There is no unencrypted copy
on the NAS.

**The passphrase** is typed twice, at least 12 characters (four or more random
words are long and easy to remember). It opens both files and is the way back
to the data when the OS disk dies, so keep it apart from the copies: in a
password manager, or in a sealed envelope with someone you trust. Forgotten
passphrase and dead OS disk together mean the data is lost - unless you also
keep a printed sheet in a safe place. Now and then, try a copy:
`nas key test FILE`.

**The format:** both are standard openssl files (AES-256-CBC, the key derived
from the passphrase with PBKDF2-SHA256 and 1,000,000 rounds, a random salt).
They open without these scripts on any Linux or Mac - on Windows in Git Bash
or WSL - with:

```bash
openssl enc -d -aes-256-cbc -pbkdf2 -iter 1000000 -md sha256 -in tank.key.enc -out tank.key
openssl enc -d -aes-256-cbc -pbkdf2 -iter 1000000 -md sha256 -in nas-key-sheet.txt.enc -out nas-key-sheet.txt
```

The second gives the sheet as a text file, to read or print; delete it when
you are done. The scripts hand the passphrase to openssl through a pipe, never
on a command line (where other programs could see it).

**`nas key`** - everything about the key, as root:

| Command | What it does |
|---|---|
| `nas key` | Is the key in place, does it open the pool (a dry run that changes nothing), are the backup and the sheet there and encrypted, is an unencrypted copy left? Each problem comes with what to do |
| `nas key backup` | A new encrypted backup and recovery sheet (asks for a passphrase), both checked by decrypting them again. Unencrypted copies older versions left (`<pool>.key.bak`, `nas-key-sheet.txt`) are deleted once the key has opened the pool; when it cannot be tested (the pool is not imported), it asks before it replaces the backup. Copies made before keep their old passphrase |
| `nas key test [FILE]` | Does the backup or the sheet - on the NAS or a copy, e.g. on a USB stick - open with your passphrase and hold this pool's key? If the key file on the NAS is missing or wrong, it offers to put the key back |
| `nas key sheet` | The recovery sheet anew, with the backup's passphrase (asked and checked first); on request also a plain copy to print (see below). No sheet of a key that does not open the pool; unencrypted copies older versions left are deleted as by `nas key backup`, once the key has opened the pool |
| `nas key show` | The key in plain text on the screen (and as a QR code if qrencode is installed), after a confirmation |

**The recovery sheet** is written together with the backup: by step 02 - when
it creates the pool, and in `--import` whenever a passphrase is typed - and by
`nas key backup`. To print it, open a copy with openssl on your PC, or answer
`y` when `nas key sheet` offers a plain copy: it writes
`/root/nas-key-sheet.txt` (mode 0600); copy it to your PC (`scp`, WinSCP) and
print it - once you press Enter it is deleted from the NAS, also when the
command is interrupted. A printed sheet holds the key in plain text: whoever
has it and your data disks can read your data - keep it like the key to your
home.

**Getting the key back** (step 02 `--import`, see
[Recovery](#recovery-when-the-os-disk-dies)) accepts:

- the backup file (`<pool>.key.enc`), then its passphrase: when it is on the NAS
  before step 02 asks (copied with the scripts into the home folder, or after
  step 01 with WinSCP into `/root`), or on a mounted USB stick, it is offered
  ("Use the key backup ...? [Y/n]"); otherwise type its path;
- an older, unencrypted `<pool>.key.bak`;
- the key typed from the recovery sheet: press Enter at the path and at the
  next question ("Is the key on your sheet encrypted?") and type its two lines
  of 32 characters - spaces do not matter, nothing is shown;
- a sheet printed by 2026-11_03 or _04 with the key encrypted (4 lines, each
  ending in a check group): answer `y` to the second question, type the lines
  (a typing error or two swapped lines are found line by line), then the
  passphrase.

A wrong passphrase, a typing error or the key of another pool just asks again.
Afterwards the NAS has its encrypted backup again - the file you used, or a
new one (a passphrase is asked) - and, when a passphrase was typed, the
recovery sheet; otherwise `nas key sheet` makes it. A backup in
`/root/zfs-key-backups` whose key the pool rejected is kept there as
`<pool>.key.enc.wrong`. An encrypted backup that was there already is replaced
when the key came from another encrypted one (a file, or the lines of a sheet);
otherwise it stays as it is, and step 02 warns that it may hold another key:
`nas key sheet` checks it.

**From an older version:**

- NAS set up before 2026-11_03 have an unencrypted backup, `<pool>.key.bak`.
  Run `bash /root/nas-setup/00-install-all.sh` once with the new scripts, or
  `nas key backup`: it asks for a passphrase, writes the encrypted backup and
  recovery sheet and deletes the plain copy. Replace the copies you made of it
  (USB stick ...) with the new `.enc` files.
- NAS set up with 2026-11_03 or _04 have the encrypted backup, but no sheet:
  the master offers it once you run it with the new scripts, or
  `nas key sheet` - it asks for the backup's passphrase.

A plain `/root/nas-key-sheet.txt` an older version left on the NAS is deleted
by `nas key backup` and `nas key sheet` (once the key has opened the pool) and
by step 02 `--import` (only when it knows that both encrypted files hold this
key; otherwise it warns and keeps it, like a `<pool>.key.bak`); until then
`nas check` and the summary warn about it, and they note a missing sheet.
Sheets printed before stay valid (the key does not change): keep them as safe
as the key.

**What the encryption protects:** data disks that are removed, stolen, sold or
sent in for warranty are unreadable without the key. A complete stolen NAS is
protected only if its OS disk is encrypted as well (LUKS), since the key file
sits there and the pool unlocks at boot. ZFS leaves the pool's structure
readable - dataset and snapshot names, sizes, properties; files, their names
and contents are encrypted. Full-disk encryption (LUKS) below ZFS would hide
that too, at the price of more parts that must fit together (a header per disk
to back up, `/etc/crypttab`, each new disk prepared by hand before
`zpool replace`). The known bugs of ZFS encryption concern `zfs send` streams,
which this setup does not use; if you add them for backups, use ZFS 2.3.3 /
2.2.8 or newer.

## Your answers: `nas.conf`

The setup writes `nas.conf` itself, next to the scripts: the first start
creates it (with IMPORT, the copy kept on the pool becomes it after step 02),
steps 02, 03, 07 and 10 add their answers. Copies:
`/etc/nas-setup/nas.conf` (read by the tools) and
`<pool mount>/.nas-setup/nas.conf` (offered after an OS reinstall, so recovery
asks no setup questions again). It holds no passwords. You do not need to edit
it; without its comments it reads like this:

```bash
NAS_CONF_VERSION="1"
NAS_NAME="Homenas"
NAS_HOSTNAME="homenas"
POOL_NAME="tank"
POOL_MOUNT="/tank"
POOL_LAYOUT="mirror"
RESERVE_GB="10"
NAS_USERS=(
    "anna"
    "bob"
)
NAS_DATASETS=(
    "Anna|documents|128K|private:anna|yes|personal|"
    "Media|video|1M|all|yes|media|"
    "Backups|backup|1M|users:anna,bob|yes|archive|compression=zstd"
    "Appdata|apps|128K|none|no|apps|"
)
DOCKER="yes"
APPS_DATASET="Appdata"
PHOTOSTRUCTURE="no"
PHOTOS_DATASET=""
PS_PORT="1787"
LAN_V4=""
NOTIFY="android"
NOTIFY_TOPIC="nas-3f9c2a7e5b1d48c06e2f9a13"
```

- A shared folder's line is
  `name|type|recordsize|access|smb|snapshots|zfs-properties` (the tables below).
- `NAS_HOSTNAME`: the host name, recorded by the master (empty in a file older
  than 2026-12_06 until the master runs once). Changing it here renames
  nothing: rename the NAS in the web UI (Network > General); the next run of
  the master records the new name.
- `RESERVE_GB`: the emergency reserve of step 02. `LAN_V4`: the subnet step 04
  proposes on its first run (empty: the network of the NAS's own address).
  `NOTIFY`: the phone of step 10 (`android`, `iphone`, `no`); `NOTIFY_TOPIC`:
  the topic its app subscribes to - keep it, or the phone stops getting messages.
- Empty lists, and an empty `DOCKER`, `NOTIFY` or snapshots field, mean "not
  asked yet".
- The file is checked strictly before it is read: only these settings, as
  `KEY="value"` lines and lists of `"..."` items, so it can never run a command.
  Windows line endings and Notepad's byte order mark are fine. Names (users,
  folders, the pool, the host) hold the letters a-z, without umlauts or
  accents, whatever language the session is set to.
- PhotoStructure's photo folder must be open to all users (or not shared): its
  container cannot read a private or selected-users folder.

**What a folder holds, and its recordsize.** ZFS writes a file in blocks of at
most the recordsize. Large blocks (1M) suit big files written once and read in
one go; databases and virtual disks change small pieces in place and want
small blocks; 128K is the ZFS default for mixed content. Your choice sets the
recommendation (and the snapshot proposal); you can type another recordsize.

| type | recordsize | snapshot proposal | for |
|---|---|---|---|
| video | 1M | media | movies, large streamed files |
| photos | 1M | photos | photo library |
| music | 1M | archive | audio |
| documents | 128K | personal | personal folders, office files |
| downloads | 128K | none | scratch space |
| backup | 1M (+ zstd) | archive | backups, archives written once |
| apps | 128K | apps | Docker app data |
| database | 16K | apps | PostgreSQL/MariaDB data files |
| vm | 64K | apps | virtual disk images |
| other | 128K | none | anything else |

**Who may open a folder.**

| Answer | Who gets in | Folder root |
|---|---|---|
| all users | every user | `root:sambashare 2775` |
| one user only (private) | that user | `USER:USER-private 2770` |
| selected users | the users chosen | `root:share-<name> 2770` |
| not shared on the network | nobody over SMB (app data) | `root:root 0755` |

Only the folder's root is changed, never the files below it. OMV's share
privileges stay empty on purpose: owner, group and mode decide. ACL entries for
named users or groups on a root (from OMV's ACL dialog, or Windows' Security
tab) would let others in past them: step 03 removes them and says which. A
folder no longer shared on the network (`smb` `no`) has its SMB share switched
off, not deleted.

**Snapshot plan.** Step 07 proposes a profile per folder from what it holds;
you use the plan, choose folder by folder, or have no snapshots at all.

| Profile | Snapshots kept | Reaches back |
|---|---|---|
| personal | hourly 24, daily 31, monthly 12 | 1 year |
| photos | daily 31, weekly 8, monthly 12 | 1 year |
| archive | weekly 8, monthly 12 | 1 year |
| media | daily 14, weekly 8 | 2 months |
| apps | daily 14, weekly 4 | 1 month |
| none | no snapshots | - |

You can also type your own, e.g. `daily=7,weekly=4`.

**Changing things later.** `nas add` (= `--rerun 03`) shows the users and
folders and offers to add more; for a new folder, step 07 then asks for its
snapshots (Enter takes the proposal; the other plans stay). `nas snapshots`
(= `--rerun 07`) changes the snapshot plan. The questions only add: to change
an existing folder's access, recordsize or ZFS properties, edit its line in
`nas.conf`, then `--rerun 03` (a new recordsize applies to data written from
then on). An app that runs already keeps its port and its folders: change those
of PhotoStructure in Services > Compose > Files, not in `nas.conf`.
**The scripts never delete anything:** a folder taken off the list
keeps its data and share. A user taken off the list keeps the account and its
password, and loses the groups that gave access: the private folders and those
for selected users are closed to that user, but the folders for all users can
still be read (not changed) until the account is removed. Remove them in the web
UI (Storage > Shared Folders, Users > Users) once they are off the list - while
they are on it, step 03 creates them again. Before you destroy a folder's
dataset, take its line out of `nas.conf`, run `nas add` and then
`nas snapshots`: Samba starts only when every folder that step 03 last shared
is mounted, and the folder's snapshot jobs would go on without it.

## The steps in detail

| Step | What it does |
|---|---|
| 01 | APT sources, upgrades, OMV 8, Proxmox kernel → reboot |
| 02 | asks the pool's name, layout, disks and a passphrase; creates the encrypted pool, the key's encrypted backup and recovery sheet (`--import` after an OS reinstall, `--refresh` any time) → reboot |
| 03 | asks for users, shared folders and apps; creates datasets, users, shared folders, SMB shares, access, ID record, Docker/Compose, apps |
| 04 | LAN-only firewall, Internet switch, IPv6 off (confirm with `KEEP`) |
| 05 | removes the account made while installing Debian |
| 06 | the CPU frequency scaling chosen in OMV; with "Disabled" there: low clock when idle, full speed under load |
| 07 | asks for the snapshot plan; Snapshot Jobs, pruning self-test, Previous Versions |
| 08 | web UI password, HTTPS, key-only SSH (confirm with `KEEP`) |
| 09 | S.M.A.R.T. for every disk, self-tests, `nas-smart` |
| 10 | asks which phone you have; the ntfy server, messages for ZFS events and the daily check, `nas-notify` |

### 01 - Base system and OMV

Enables the needed APT components, installs the updates, a few tools (tmux,
qrencode) and OMV 8. The OMV installer is downloaded to a private temporary
file, its SHA-256 recorded in the log of the step (`OMV_INSTALL_REF` /
`OMV_INSTALL_SHA256` pin a version). OMV's WriteCache plugin keeps the logs in
RAM to spare the OS disk; step 01 switches on its daily flush (03:45), so a
crash loses at most one day of logs. If you change something in Services >
WriteCache later, restart the NAS afterwards: until then OMV can answer other
changes with "500 - Unknown Error", because running services have lost their
temporary folder.

Then the Proxmox kernel with its prebuilt ZFS module, through the OMV Kernel
plugin (`omv-installproxmox`); the Debian kernel stays as a fallback boot
entry. It counts as ready only when its package is installed completely, its
initrd exists, it has a ZFS module, GRUB's menu lists it and GRUB starts it by
default. Anything short of that is finished: unfinished package installations
(`dpkg --configure -a`), the initrd, GRUB's menu, the Proxmox family as GRUB's
default (the plugin's `omv-kernelfamily`). If `/boot` is too full for the
initrd, it offers to remove Debian kernels older than the running one (only
while a Debian kernel runs). A kernel that cannot start is never made GRUB's
default.

- `bash 01-prepare-debian-omv.sh --check-kernel` - does the next boot start the
  Proxmox kernel, and if not, why (changes nothing).
- `bash 01-prepare-debian-omv.sh --proxmox-kernel` - installs it, or finishes
  an installation that broke off; then reboot.

**Run again** on a NAS that has OMV already (`--rerun 01`), the step also
runs OMV's installer again: it is what finishes an installation of OMV that
broke off. The installer sets some OMV settings back to its own values,
whatever they were; the step names them when it is done. The performance
statistics are then off (System > Monitoring); SSH is on and root may log in
(Services > SSH; key-only login stays as it is); the time servers are used
(System > Date & Time). If you had changed one of them, set it again in the
web UI afterwards. On a finished NAS, System > Power Management stays as it
is; look there if the step was cut off and ran once more. OMV then has pending
changes: apply them in the web UI (the yellow banner); `nas check` warns until
that is done.

### 02 - The encrypted ZFS pool

- **Create** (no option): lists the free disks, asks for the pool's name
  (`tank`; names like `media`, `mirror` or `spares` are refused) and how the
  disks work together - mirror = pairs (in pair order: 1+2, 3+4 ...), raidz1/2/3
  = one group of all disks, single = one disk without redundancy. Each disk
  needs a `/dev/disk/by-id` name and must not be in use (mounted, LUKS, LVM,
  RAID, another imported pool - such disks are named, those of an old NAS or
  computer with the commands that stop their RAID). Then the passphrase
  for the key's backup and recovery sheet, then `DESTROY` (and
  `DESTROY-<POOL>` if a pool of that name is imported, or if the NAS still
  holds key files from before - the key or a key backup of a pool of that
  name, or a recovery sheet - while no pool of that name is imported: the new
  key, backup and sheet replace those files); old signatures are wiped from
  the disks and their partitions.
- **The key:** a random 32-byte key in `/etc/zfs/keys/<pool>.key`, loaded at
  boot by `zfs-load-key.service`; its encrypted backup in
  `/root/zfs-key-backups/<pool>.key.enc` and its recovery sheet in
  `/root/nas-key-sheet.txt.enc`, both with your passphrase - see
  [The encryption key and its backup](#the-encryption-key-and-its-backup). After
  creating the pool the step checks that it is encrypted as intended, that the
  key file opens it and that the backup and the sheet hold exactly this key.
- **Set once, for good** (ZFS cannot change these later): AES-256-GCM for the
  whole pool (its top dataset is the encryption root, so every dataset, also
  one made later in the web UI, inherits it and one key opens everything);
  4 KiB blocks (`ashift=12`); file names compared in one Unicode form
  (`normalization=formD`, UTF-8 only), so a name typed on a Mac and on Windows
  is the same file - upper and lower case stay different, as Linux expects.
- **Feature set:** the pool gets every feature of the ZFS that creates it (the
  Proxmox kernel's). Once one is in use, only that ZFS version or newer can
  import the pool - the reason to recover with the Proxmox kernel. After a ZFS
  update, `zpool upgrade <pool>` switches on new features (never off again).
- **Free to change any time:** the key (`zfs change-key`), compression, record
  sizes, `autotrim`, more disks (another mirror pair; a raidz group grows disk
  by disk). With `autoexpand=on` the pool grows once all disks of a group have
  been replaced by larger ones.
- **After `zfs change-key`** run `nas key backup` at once, and replace every
  copy off the NAS, printed sheets included: the old ones no longer open the
  pool, and `nas check` cannot see that. Try one of the new copies with
  `nas key test FILE`.
- **`--import`** after an OS reinstall: installs ZFS, asks for the key (the
  backup file and its passphrase, an older plain backup, or the key typed from
  the recovery sheet), imports, unlocks and mounts the pool and installs the
  boot units. A backup of the pool's key already on the NAS - copied into
  `/root` or a home folder, on a mounted USB stick (`/media`, `/mnt`, `/srv`) -
  is offered ("Use the key backup ...? [Y/n]"); several are listed. It works
  without `nas.conf` (the pool is found on the disks; a pool imported before,
  e.g. by hand, is taken as it is) and never wipes anything. A key file already
  on the system that does not fit is named, with what to do. Afterwards the NAS
  has the encrypted backup and, when a passphrase was typed, the recovery
  sheet. The sheet names the NAS as the configuration stored on the pool does
  (its banner name and its host name, which the master offers next; if you
  answer `n` there, `nas key sheet` writes the sheet anew). A pool that is not
  encrypted was made by another system and cannot be taken over: the step says
  so, before it asks for a key, and how to get at its files. The emergency
  reserve is left to `--refresh` when there is no
  `nas.conf` yet or the pool stores one of its own; the master runs it once
  after the reboot, with the configuration that is used in the end.
- **`--refresh`** any time: creates datasets that are in `nas.conf` but not on
  the pool yet, applies changed recordsizes or properties (to data written from
  then on), re-applies the boot units, the scrub schedule, the reserve and the rule
  for the ZFS packages.
  Datasets it does not know are left alone.
- **Scrub:** exactly one schedule - the OMV ZFS plugin's own Scrub Job
  (Storage > zfs > Scrub Jobs) if enabled, otherwise the timer
  `zfs-scrub-monthly@<pool>`. The plugin sets its job to the 1st of the month
  at 00:24; cron skips it when the NAS is off then, and nothing makes up for it.
  For a NAS that is off at night, choose an hour when it is on, best on several
  days of the month. `nas check` warns when no scrub has finished for 40 days.
- **Emergency reserve:** `<pool>/reserved` holds `RESERVE_GB` back (0 = none).
  A completely full pool cannot even delete files; then:
  `zfs set refreservation=none <pool>/reserved`. When there is room again,
  `--refresh` holds it back again (also after a change of `RESERVE_GB`).
- **ZFS module:** part of the Proxmox kernel; on a Debian kernel DKMS rebuilds
  it at every kernel update. `nas-summary` lists every kernel and whether it
  has a module - check it before rebooting after updates. With the Proxmox kernel a
  rule for apt keeps Debian's ZFS tools and `zfs-dkms` out
  ([why](#after-updates-and-upgrades)).

### 03 - Users, shared folders and apps

- **Questions first** (see [Running the setup](#running-the-setup)). A new
  user's password stays in memory only until the account exists and never
  appears on a command line. A name that belongs to a login account (like the
  installer's) is refused; an existing NAS user is kept with its password.
  When the step runs again it only offers additions.
- **Datasets** for the new shared folders, with their recordsize (zstd for
  backups). **Users** through OMV's user management, as the web UI does; in the
  web UI a user only sees their own profile - the NAS is managed by `admin`.
- **Shared folders and SMB shares** with the access from the table above;
  members `nas.conf` no longer lists leave the groups. Samba's own view
  (`testparm`) is checked for shares that still reach into a folder no longer
  shared. At the end the access is tested as each user - reading, writing and
  opening every folder one by one.
- **Numeric IDs:** files store numbers, not names. The UIDs and GIDs are
  recorded on the pool (`zfs get nas-setup:ids <pool>`) and re-used after an OS
  reinstall. If a number is taken by another account, the step explains the two
  ways out and can hand the files over (`REGROUP` or `REOWN`).
  `NAS_IDS=ignore` records the current numbers instead.
- **Pool guard:** Docker and Samba start only when the datasets are mounted
  (drop-ins `10-nas-pool.conf`), so a pool that did not come up is never
  replaced by empty folders on the OS disk.
- **Docker:** the Docker repository (omv-extras), the Compose plugin, and the
  app data folder as Compose Files - the only folder not shared, if it is meant
  for apps; otherwise you choose (a new `Appdata` is one choice). The step opens
  and closes the Internet by itself for the downloads.
- **PhotoStructure:** runs as the account `photostructure`, reads the photo
  folder read-only (`/photos`), keeps its library in
  `<pool mount>/<app data folder>/photostructure`; project
  `photostructure-compose`, managed in Services > Compose > Files; adopted after
  an OS reinstall. The port may not be one the NAS uses or one in use. Root
  starts it, so the step starts only this project, and only while nobody but
  root can change what Docker reads for it (Compose Files and the project owned
  by root and writable only by root, no link out of it, not shared by Samba);
  other Compose files that name PhotoStructure are left to you. If its image
  cannot be downloaded (no Internet, or an ad blocker or DNS filter that blocks
  Docker's download address), the step asks: try again, or `skip`. `nas add`
  starts it later and opens the Internet for that by itself.
- **PhotoStructure has no sign-in** when the setup installs it: its Compose file
  says `PS_AUTH_MODE: "none"`. Its page opens at once, also without the Internet.
  Everyone in your network can see all photos there and manage the library; the
  photo files themselves cannot be changed there. When it offers to download its
  tools, run `nas internet on` first: without them it leaves out videos and iPhone
  photos (HEIC).
- **Another sign-in for PhotoStructure, whenever you like:** open Services >
  Compose > Files, edit `photostructure-compose`, delete the line with
  `PS_AUTH_MODE`, save, and press Up. Open its page within 10 minutes and choose
  ([its guide](https://photostructure.com/guide/sign-in/)). Your library stays as
  it is. Later than that it says "Access is paused": press Down and Up, and open it
  again. Codes by e-mail, and OpenID Connect with a provider on the Internet, need
  the Internet each time somebody signs in, which step 04 blocks for apps
  (`nas internet on`).
  - The way back: put the line in again, below `PS_SCAN_PATHS` and with the same
    blanks in front, save, Up.
  - It asks only as long as nobody has chosen on its page. After that, the way
    chosen there counts whenever the line is not in the file, and its guide says how
    to change it ("Change an existing setup"; the container is
    `photostructure-compose-photostructure-1`).
  - A PhotoStructure that a version before 2026-12_12 installed has no such line. If
    it says "Access is paused", add it as for the way back.
- Every automated web UI step falls back to exact manual instructions, with
  OMV's error message, if your OMV or plugin version refuses it.

### 04 - Firewall and the Internet switch

Asks for the LAN subnet (it proposes the last run's, else `LAN_V4`, else the
network of the NAS's own address; the NAS itself must be in it) and the time
server; an answer that cannot be right is explained and asked again. Then it
activates the firewall and removes it again after 3 minutes unless you type
`KEEP` - test a NEW SSH session and the web UI first. An empty line at `KEEP`
asks again; any other word removes the firewall at once. Only `KEEP` enables it
at boot: a restart before that comes up without the firewall. The same holds
when the step runs again on a NAS with a firewall: without `KEEP` it has none
until the step has run once more. Without `KEEP` the setup offers to run the
step again at once; otherwise it stops there, and its next start does that. It
refuses to run from an SSH session over IPv6.

- **Inbound:** only from the LAN subnet - also for published Docker ports,
  which a normal input firewall misses.
- **Outbound:** the Internet is blocked for the NAS and the containers, also
  after every reboot.
- **Containers** reach neither the NAS nor other LAN devices, only DNS; LAN
  computers reach published ports as before. `CONTAINER_TO_HOST` /
  `CONTAINER_TO_LAN="yes"` if an app needs more.
- **Time** (`ALLOW_NTP_OUT`): `no` = only a time server in the LAN (step 04
  checks whether your router answers NTP and can make it OMV's time server); a
  list of addresses; or `yes`.
- **IPv6 is off** (`ALLOW_IPV6="no"`): dropped by the firewall, and no network
  interface gets an IPv6 address (`/etc/sysctl.d/90-nas-disable-ipv6.conf`; for
  dhcpcd an `ipv4only` block). `ALLOW_IPV6=yes bash 04-setup-firewall.sh`
  accepts link-local IPv6 from the same segment again.
- **The switch:** `nas internet on [MINUTES]` (default 60, then it closes by
  itself; 0 = until `nas internet off`), `nas internet off`, `nas internet`
  (status); also Run buttons in System > Scheduled Tasks. The timer that closes
  it is set before the Internet opens: if it cannot be set, the Internet stays
  blocked. Closing does not need the settings file: a typing error in it does
  not keep the Internet open. If the firewall is not running, `nas internet off`
  says so and ends with an error.
- **iPhone notifications** (`ALLOW_NTFY_OUT`, set by step 10): the ntfy server,
  and no other program, may reach ntfy.sh over HTTPS for Apple's wake-up calls.
  `nas-firewall` keeps ntfy.sh's addresses in a list, looked up every 10
  minutes and right before each message, kept for a day after they were last
  seen. Android needs nothing from outside.
- **Settings:** `/etc/nas-firewall/nas-firewall.conf`, then
  `nas-firewall reload`. An entry that is not understood is ignored with a
  message. A line must be one setting (`LAN_V4="192.168.1.0/24"`), a `#`
  comment (after a value: a blank before the `#`) or empty; any other line is
  named and nothing is loaded until it is corrected.
  `bash 04-setup-firewall.sh --update-tool` renews only the tool.
- The rules live in their own nftables table (`inet nasfw`); Docker's rules are
  not touched. Do not enable Debian's `nftables.service` (it flushes all rules)
  and leave OMV's Network > Firewall page empty.
- **Emergency**, at the local console: `nas-firewall stop` removes the rules,
  also with a typing error in the settings file. Back on:
  `systemctl restart nas-firewall`.

### 05 - The account from the Debian installation

Removes the account made while installing Debian (`debian`, or the one the
master asks for; `OLD_USER=name` for a direct run). First it checks that the
account is not a NAS user, that root has a password, that nothing runs as the
account (it names the programs, waits until you have closed them and looks
again; `stop` keeps the account), that nothing uses its UID (older files that
the tool nas-apps has moved to `.nas-apps/old` do not count), and that the
scripts are not in its home. The
home is archived to `/root` (`ARCHIVE_DIR=...`), without caches; without room
for the archive it stops before asking. Type `REMOVE`. Log in directly as root
for this step, not through `su` from that account.

### 06 - CPU power

The governor chosen in OMV counts, also after a restart (System > Power
Management > Settings > "CPU frequency scaling"). On a new NAS, OMV has already
chosen one by itself. With "Disabled" there, OMV sets none, and the policy of
this step applies at every start: low clock when idle, full speed under load.
That is `powersave` with intel_pstate and amd-pstate-epp, and `schedutil` (else
`ondemand`) with other drivers. With the first two, `powersave` gets the
preference `balance_performance` at every start.
`nas-cpu-power status` shows what is chosen in OMV and what is in force.

### 07 - Snapshots and Previous Versions

- **The plan:** a table of the shared folders with their snapshots - the saved
  choice, or a proposal from what each holds. Use it, choose folder by folder,
  or have no snapshots at all (jobs removed, Previous Versions taken off the
  shares; snapshots taken before stay). Without a terminal, folders without a
  choice get the proposal.
- **Jobs:** one OMV Snapshot Job per folder and schedule: hourly at :00, daily
  02:00, weekly Monday 03:00, monthly on the 1st at 04:00. Each schedule has
  its own prefix, so one job never prunes another's snapshots
  (`tank/Media@daily_-20261113-010000`: 02:00 in Zurich, the name in UTC). A
  job that did not run on time shows up in `nas check`. A job of your own with
  the same prefix is left alone (a warning says so). To take one now: Storage >
  zfs > Snapshot Jobs, choose the job, Run.
- **Missed snapshots are taken afterwards:** if the NAS is off (or asleep, or
  a virtual machine in a saved state) when a job is due, cron skips it. A small
  check (`nas-snapshot-catchup`) runs after every start and hourly at :30: a
  job whose last due time has no snapshot runs once, through the plugin like
  Run in the web UI. So after a night switched off you get the daily snapshot
  in the morning; a job made after its due time is not run early. Its log:
  `journalctl -u nas-snapshot-catchup`. A missed scrub is not caught up: choose
  its hour as described under [02](#02---the-encrypted-zfs-pool).
- **Self-test first:** a temporary job must keep exactly what it should and
  touch nothing else, or nothing is created; repeated after every update of
  the ZFS plugin.
- **Previous Versions:** Windows: right-click > Properties > Previous Versions.
  The step derives Samba's timestamp format from a real snapshot and checks it.
  Shares with recycle bin, audit, macOS options, Time Machine or their own
  `vfs objects` get none, and a share that had Previous Versions loses them at
  the step's next run once one of these is switched on (a warning says so);
  if Samba rejects the result, the old options come back. Off:
  `PREVIOUS_VERSIONS=no bash 07-zfs-snapshot-jobs.sh`. That holds until step
  07 runs again without it: `nas snapshots`, `nas add` with a new folder,
  `--rerun 07`, or the master running step 07 after an update, switch Previous
  Versions on again.
- **Snapshot names in UTC:** Samba reads the time in a snapshot's name as UTC,
  but the ZFS plugin writes the local time into it, so Windows would show every
  version shifted by the time zone (an hour late in Central Europe). Step 07
  therefore moves the plugin's snapshot script `/usr/sbin/omv-zfs-snapshot`
  aside with `dpkg-divert` (to `omv-zfs-snapshot.distrib`, where plugin updates
  go) and puts a small stand-in in its place that starts it with the time zone
  set to UTC - for scheduled snapshots and for Run in the web UI alike.
  Snapshots named in local time before are renamed. So the names in Storage >
  zfs > Snapshots, in `.zfs/snapshot` and in the plugin's log carry UTC times;
  Windows, `nas restore` and `nas` show local time. Snapshot jobs you created
  yourself in OMV also name their snapshots in UTC. With Previous Versions off,
  the stand-in is removed: new snapshots are named in local time again,
  existing ones keep their names.
- **Restore on the NAS:** `nas restore <file or folder>` lists the versions in
  the snapshots and copies the one you choose next to the original, e.g.
  `letter (version 2026-11-02 09-12).docx`; a deleted file comes back under its
  own name. Nothing is overwritten. A name with `'`, `&` or `(` in it needs
  quotes: `nas restore "Photos/Tom & Ann/IMG 1.jpg"`. By hand: copy out of
  `<pool mount>/<Dataset>/.zfs/snapshot/<snapshot>/`.
- **Space:** deleted files free their space only when the last snapshot
  holding them is gone. Dry run first: `zfs destroy -nv tank/Media@%`, then
  `zfs destroy tank/Media@%`.
- Snapshots are not a backup: they live on the same pool.

### 08 - Admin access

- Web UI user `admin`: a new password if it still has OMV's default.
- HTTPS: self-signed certificate, http redirected. If the web UI does not
  answer on https afterwards, the old settings are restored.
- SSH: key-only login for root (asks for a public key if root has none),
  confirmed with `KEEP` from a new session - otherwise undone: after 5 minutes
  without an answer or when the session breaks off; if the step itself was
  killed, by a systemd timer 10 minutes after the change, or right after the
  next start when the NAS restarted first. If OMV cannot apply the change, the
  step takes it back and says so, without asking for `KEEP`. If sshd allows TCP
  forwarding but OMV has it off, the step offers to keep it.

### 09 - S.M.A.R.T. monitoring

ZFS finds and repairs data that already came back wrong; S.M.A.R.T. is the
drive's own report - wear, spare blocks, critical warnings, media errors,
temperature - a warning before ZFS sees a bad block. Every disk is monitored,
the OS disk included, all through OMV (Storage > S.M.A.R.T.):

- **Settings:** enabled; power mode "Never" when every disk is an SSD; the
  critical temperature from the drives' warning threshold minus 5 C (kept if
  you set one; `SMART_TEMP_CRIT=NN` forces one).
- **Scheduled tests:** a short test of every disk on Sunday 05:00, a long test
  of the disks outside the pool on the 15th at 05:00 (the scrub reads every
  block of the pool disks). Change them with `SMART_SHORT_DOW` (1 = Monday ...
  7), `SMART_SHORT_HOUR`, `SMART_LONG_DOM` (01-28) and `SMART_LONG_HOUR` (two
  digits), then run the step again. A test of your own for the same disk and
  type is kept. Disks without self-tests (virtual disks) get no jobs
  (`SMART_FORCE_TESTS=1` creates them anyway).
- Afterwards it checks that smartd runs and watches every disk.

`nas disks` (`nas-smart status`) shows every disk's role, health, wear, spare,
media errors, temperature and self-tests; `nas-smart check` gives OK/WARN/FAIL
lines for `nas check`. Wear >= 70 % WARN, >= 90 % FAIL (`WEAR_WARN` /
`WEAR_FAIL`); FAIL also for failed health, a critical warning or a failed
self-test; WARN for media errors, spare near its limit, temperature at its
warning limit and a disk OMV does not monitor. How to replace a pool disk:
[When a data disk fails](#when-a-data-disk-fails).

### 10 - Notifications on your phone

Asks which phone you have: Android, iPhone or none ("none" switches
everything off again).

- **The server:** Debian's package `ntfy`, port 2586 (`NTFY_PORT=2587 nas notify
  setup` if it is taken), reachable only from your LAN, messages kept for 3 days
  for a phone that was away. Settings: `/etc/ntfy/server.yml`.
- **The topic:** a random name (`nas-` and 24 hex digits) kept in `nas.conf`;
  the messages hold no secrets (pool and disk states, the check's findings).
- **Android:** the app `ntfy` keeps a connection to the NAS while the phone is
  in your network; nothing goes over the Internet. The step shows a QR code
  that subscribes the app. Set the app's battery use to "Unrestricted".
- **iPhone:** iOS wakes an app only through Apple's push service. For each
  message the NAS sends ntfy.sh a wake-up call with a hash of the topic, never
  the message; the app then fetches the message from the NAS. In the app,
  Settings > Default server must be exactly the address the step shows.
- **What sends a message:** ZFS events at once (a disk FAULTED, DEGRADED,
  REMOVED or UNAVAIL, data errors, a finished resilver or scrub; the same
  problem at most once an hour); the daily check at 08:30 (`nas-notify.timer`)
  with every problem `nas check` finds; and every Sunday a note - "all fine"
  with free space and last scrub, or the week's warnings. **If the weekly note
  does not come, something is wrong.**
- At the end a test message and "Did it arrive?" - if not, what to check and
  another one, until it arrives or you type `skip`.
- **The NAS must keep its address:** give it a fixed address or a DHCP
  reservation. If it changes, `nas check` and `nas notify` say so: give it the
  old address again in the router, or run `nas notify setup` and subscribe the
  phone again.

`nas notify` shows whether everything runs, `nas notify test` sends a test,
`nas notify phone` shows the phone's steps again, and
`nas-notify send "Title" "Text"` sends a message of your own (`-p high` for a
louder one).

## Daily use

One command for the everyday jobs, as root (`nas help` lists them):

| Command | What it does |
|---|---|
| `nas` | The NAS at a glance: address, pool health and free space, the Internet switch, every shared folder with its size and snapshots, the users |
| `nas check` | Checks everything (`nas-after-update`): pool, key backup and sheet, disks, services, firewall, snapshot jobs, admin access - each problem with what to do |
| `nas update` | Installs the updates of Debian and OMV (`omv-upgrade`): opens the Internet for the time, shows what is new and asks, runs `nas check` afterwards and offers a reboot when needed - not while the check reports a problem. Over SSH inside tmux: after a dropped connection, `nas update` again brings you back |
| `nas restore PATH` | An earlier version of a file or folder from the snapshots, copied next to the original |
| `nas internet [on [MINUTES] \| off]` | The Internet switch: status, open for a while (default 60 minutes), close |
| `nas key [backup \| test [FILE] \| sheet \| show]` | The encryption key, its encrypted backup and recovery sheet ([details](#the-encryption-key-and-its-backup)) |
| `nas disks` | Every disk's health, wear and self-tests |
| `nas notify [test \| phone \| setup]` | The phone notifications: status, a test message, the steps for a (new) phone, step 10 again |
| `nas add` / `nas snapshots` | Step 03 again (users, shared folders; then the snapshots of a new folder) / step 07 again (snapshot plan) |
| `nas summary` | The full overview, also written to `/root/NAS-SETUP-SUMMARY.txt` |

The tools behind them (`nas-after-update`, `nas-internet`, `nas-key`,
`nas-smart`, `nas-notify`, `nas-summary`) work on their own as well.

### Switching the NAS off and on

As root: `poweroff` switches the NAS off, `reboot` starts it anew. The power
button of the PC does nothing, so that nobody switches the NAS off by accident;
System > Power Management > Settings > Power button: "Power Off" changes that.
Whether the PC switches itself on after a power cut is a setting of its firmware
(often called "Restore on AC Power Loss").

### Opening the shared folders

In your home network, with the user name and the password that step 03 asked for
(`nas` lists the users). All shared folders are listed; a private one opens only
for its owner.

- **Windows:** type `\\<NAS address>` into the address bar of the Explorer.
  Windows asks for user name and password: those of the NAS, not those of the
  PC. Needed every day? Right-click the folder > Map network drive.
- **Mac:** Finder > Go > Connect to Server: `smb://<NAS address>`.
- **iPhone, iPad:** the app Files > Browse > the three dots > Connect to Server:
  `smb://<NAS address>`.
- **Android:** a file manager that opens network folders (SMB).
- **A forgotten password:** in the web page of the NAS, Users > Users: select
  the user, Edit, type a new password, Save (and apply the yellow banner if it
  appears).

### How you hear about problems

- **On your phone** (step 10): a failing disk at once, every problem of the
  daily check on the same day, and every Sunday a short note - also when all is
  well, so a NAS that has gone quiet is noticed.
- **The login banner:** a red or yellow dot when the pool is degraded or
  missing, the firewall is off, the Internet was left open or the phone
  notifications are not running.
- **`nas check`:** everything, each with what to do; `nas update` runs it after
  every update.

A mirror only helps if you notice the first failed disk - that is what the
phone is for. The setup sends no e-mail (OMV's own notifications could not get
out anyway while the firewall blocks the Internet). Not part of this set: a
backup of the data outside this machine, and automatic updates.

## The welcome banner

The NAS's name (`NAS_NAME`) in big shadowed letters, with a colour sweep from
pink to aqua: above every page of the setup (without the lines below the
letters), at every interactive root login and with `nas status`, there with the
status. In 80 columns (PuTTY's default) it looks like this, in colour:

```
  ██╗  ██╗ ██████╗ ███╗   ███╗███████╗███╗   ██╗ █████╗  ██████╗
  ██║  ██║██╔═══██╗████╗ ████║██╔════╝████╗  ██║██╔══██╗██╔════╝
  ███████║██║   ██║██╔████╔██║█████╗  ██╔██╗ ██║███████║╚█████╗
  ██╔══██║██║   ██║██║╚██╔╝██║██╔══╝  ██║╚██╗██║██╔══██║ ╚═══██╗
  ██║  ██║╚██████╔╝██║ ╚═╝ ██║███████╗██║ ╚████║██║  ██║██████╔╝
  ╚═╝  ╚═╝ ╚═════╝ ╚═╝     ╚═╝╚══════╝╚═╝  ╚═══╝╚═╝  ╚═╝╚═════╝
  network attached storage  ·  OpenMediaVault 8  ·  OpenZFS  ·  Debian 13

  ● homenas  192.168.1.20    ● pool tank ONLINE, 1.21T free (34% used)
  ● Internet blocked
```

- A long name needs up to about 105 columns for these letters (PuTTY: Window >
  Columns, e.g. 120). Narrower windows get narrower or thinner letters, then one
  plain line.
- The setup and `nas status` show it only when the window has room for it: the
  setup from 29 lines on (PuTTY's 24 are too few: Window > Rows), `nas status` from
  18 lines on, plus one for each shared folder.
- The sweep needs 256 colours (every current terminal, PuTTY included); the
  Linux console gets 16 colours (`NAS_BANNER_COLORS=16 nas-banner` shows that
  version). Without UTF-8 the letters are drawn with `#`.
- The dots are green, yellow or red (pool, Internet, firewall, phone
  notifications, an unfinished setup).
- `nas-banner` shows it any time, `nas-banner --text "Anything"` tries other
  words, `touch ~/.hushlogin` switches it off at the login. A login inside tmux, or
  one whose output is not a terminal, does not show it.
- Debian's own login text (the kernel line and "The programs included with the
  Debian GNU/Linux system ...") is switched off: `/etc/motd` is emptied while it
  holds Debian's text, and `/etc/update-motd.d/10-uname` is moved aside with
  `dpkg-divert`. Undo:
  `dpkg-divert --rename --remove /etc/update-motd.d/10-uname` and
  `cp /usr/share/base-files/motd /etc/motd`.

## After updates and upgrades

OMV updates do not undo this setup: everything that touches a file OMV
generates was set through OMV and is stored in its database, and the rest
(firewall, `nas-internet`, the key loader, the pool guard, the banner) are
files OMV never touches. The risk is that something stops working quietly -
`nas check` looks for exactly that (also as the Scheduled Task "NAS: check
after updates").

**Install updates with `nas update`**: it does all of this. By hand (apt, or System >
Update Management):

1. `nas internet on`, then `apt-get update` (in OMV: the button that checks for new
   updates), and only then install them. After a restart the NAS does not have its
   package lists any more, because OMV keeps them in memory.
2. `nas check`. Fix every FAIL before you reboot or log out; each line says
   what to do.
3. If it reports a pending reboot: reboot, then `nas check` again.
4. `nas internet off`.

What can change quietly, and what the check looks at:

- **ZFS plugin updated** → run step 07 again: it re-tests the pruning and the
  snapshot name format (a change would empty Previous Versions silently). The
  stand-in for UTC names stays; the update goes to `omv-zfs-snapshot.distrib`.
- **Kernel updated** → the kernel GRUB boots must have a ZFS module, or the pool
  stays closed, and its initrd, or the NAS does not start; a package
  installation that did not finish is named too. Checked before you reboot.
- **ZFS packages** → with the Proxmox kernel they come from Proxmox. If its package
  list is missing during an update, the newer ones of Debian would replace them, with
  `zfs-dkms`, which builds a second module. Since 2026-12_15 a rule prevents that
  (`/etc/apt/preferences.d/00-nas-zfs.pref`, written by step 02); `nas check` warns if it
  is missing or does not work, or if packages of Debian are installed. The way back, as
  root, before a restart (stop if apt also wants to remove `openmediavault-zfs`; `tank` is
  the name of your pool). Do not leave out the line with `zpool set`: when `zfs-dkms` is
  removed, it deletes the file that opens the pool at a restart.

  ```sh
  nas internet on
  apt-get update
  v="$(apt-cache madison zfsutils-linux | awk '$3 ~ /pve/ { print $3; exit }')"; echo "$v"
  apt-get install --allow-downgrades zfsutils-linux="$v" zfs-zed="$v" \
      libnvpair3linux="$v" libuutil3linux="$v" zfs-dkms-
  zpool set cachefile=/etc/zfs/zpool.cache tank
  nas internet off
  nas check
  ```
- **Key-only SSH** → sshd must still read `/root/.ssh/authorized_keys`. Keep the
  session open until a FAIL here is fixed; the console always works.
- **Debian's `nftables.service`** must stay disabled (it flushes all rules).
- Also: pool health, the key (loaded, and the file the next boot needs),
  the import of the pool at the next boot, mounts, the key's encrypted backup and recovery
  sheet, how full the pool is (a warning from 80 %, a problem from 90 %), the
  free space of the system disk (a warning below 2 GB, a problem below 500 MB),
  services and the pool guard, firewall and Internet switch, IPv6, https,
  pending OMV changes, Scheduled Tasks, every snapshot job on time and the
  catch-up of missed ones enabled, the snapshot names in UTC (step 07's
  stand-in in place), one scrub schedule and a scrub finished in the last 40
  days, CPU governor, PhotoStructure, every disk's S.M.A.R.T. health, the phone
  notifications and the address that the phone uses.

It only reads the system (it records package versions in
`/var/lib/nas-setup/after-update-versions`, to list what changed). Exit code:
0 = all OK, 1 = warnings, 2 = problems.

**Major upgrade** (OMV 8 → 9 with Debian 13 → 14):

1. Before: `nas summary`; copy it, the key's backup and sheet, `nas.conf` and
   `/etc/openmediavault/config.xml` off the NAS; make sure a recent backup of
   the data exists.
2. Have console access for the reboots; `nas internet on 0` for the whole
   upgrade, `off` again afterwards.
3. After: `nas check`. It warns that this is no longer Debian 13 / OMV 8: the
   setup scripts refuse to run on another release. They need newer scripts
   with a release file for it (such as `release-debian14.conf`) - get them
   before you need them (recovery, re-running a step).

## When a data disk fails

The phone or `nas check` says that the pool is DEGRADED, or that a disk is
FAULTED, REMOVED or UNAVAIL. With a mirror or raidz your files are still there and
the NAS works on, but a mirror of two disks has only one copy left then: first
copy what you cannot lose to another place, and replace the disk within days. As
root:

1. `zpool status <pool>` lists the disks. The broken one is the disk whose own
   line is not ONLINE (the pool and the mirror above it say DEGRADED then: that is
   no second problem). Note its name, which ends with the serial number that is
   also printed on the label of the disk. (After a start without the disk a long
   number stands there, and the name behind it, after "was".)
2. `poweroff`. Check the cables of that disk, switch the NAS on again
   and look once more: often it is only a cable, and ZFS then catches up by
   itself.
3. Still not ONLINE? Switch the NAS off, take out the disk with that serial
   number, put in a new one that is at least as large, and switch the NAS on.
   With only one data disk (layout `single`) leave the old one in and connect the
   new one as well: there is no second copy, so ZFS must read the old disk. If that
   is no longer possible, its files are lost.
4. `nas disks` lists the new disk as "other", with its serial number (S/N).
   `ls /dev/disk/by-id | grep <serial number>` shows its long name, for example
   `ata-WDC_WD40EFRX-68N32N0_WD-WCC7K1234567`.
5. `zpool replace <pool> <old name or number> /dev/disk/by-id/<new long name>`.
   This erases the new disk. Does it refuse because the disk was used before? Be
   sure that it is the new one, then put `-f` after `replace`.
6. ZFS copies the data to the new disk. That can take hours, and the NAS can be
   used meanwhile. `zpool status <pool>` shows how far it is; at its end the pool
   is ONLINE again.
7. `bash /root/nas-setup/00-install-all.sh --rerun 09`, so that the new disk is
   watched as well; then `nas check`.

## Recovery when the OS disk dies

1. Install Debian 13 again as above, on the **new** system disk. The installer
   **erases** the disk that you choose there: never choose a data disk. Safest:
   unplug the data disks, install Debian, switch the NAS off and connect them
   again. Copy the scripts to the NAS, and the key's backup with them:
   `scp -r nas-setup <pool>.key.enc setup@<NAS address>:` (into the home folder,
   where step 02 finds it; root cannot log in over the network before step 01).
   Then run the master. (Or copy only the key's backup, and get the scripts with the
   line of the [TL;DR](#tldr).) Keep the Proxmox kernel (the default): the pool may use
   ZFS features that Debian's own, older ZFS cannot read. If ssh or scp on your
   PC refuses because the host key has changed - it is a new Debian -, type
   `ssh-keygen -R <NAS address>` there and try again.
2. Its first question: answer **IMPORT** (it is proposed when a disk holds a
   ZFS pool). Before step 02 it asks again; when it lists the pool's disks,
   type **IMPORT** (never WIPE). Step 02 `--import` asks for the key: it
   offers a backup it finds on the NAS (in `/root`, a home folder, `/media`,
   `/mnt`, `/srv`) or asks for its path, then for the passphrase - or press
   Enter twice and type the key from the recovery sheet. It imports, unlocks
   and mounts the pool, and the `nas.conf` stored on the pool is offered, so
   nothing has to be answered again. The page after the step names the
   beginning of the key's fingerprint: compare it with the one in the summary
   or on the sheet. The host name: type the earlier one at the first start (it
   is on the sheet), or take the proposal - when the configuration on the pool
   records the earlier name (2026-12_06 or newer), it is offered again after
   step 02, so mapped drives and bookmarks keep working.
3. Step 03 asks for a new password for every user, then recreates the users and
   groups with the numbers recorded on the pool; the later steps recreate the
   firewall, snapshot jobs and the rest. Step 10 keeps the phone's topic: with
   the NAS at its old address the phone needs nothing new. Data and snapshots
   stay.

Try it once in a virtual machine with small disks.

## The setup summary

`/root/NAS-SETUP-SUMMARY.txt` (mode 0600; again any time: `nas summary`): the
NAS at a glance, then system and answers; the encryption key (where it is, its
fingerprint, the encrypted backup and recovery sheet with their checksums, how
to copy them off the NAS and open the sheet, recovery); pool, datasets and
reserve, kernels and their ZFS module, snapshot jobs and snapshots; the services
at boot, scrub schedules, the pool guard and the CPU's power policy; users with
their numeric IDs and the SMB shares; apps; firewall; disk health, phone
notifications and admin access; backups, logs and file locations; a checklist;
the ZFS boot unit. It does not contain the key or the phone's topic. Copy it off
the NAS together with the key's backup and sheet and `nas.conf`.

## Reading the scripts

The scripts are written in bash. A few habits run through all of them.

**Where to start.** `00-install-all.sh`: its main part is at the bottom, below
the heading `Main`, and reads like the list of steps. Each step script begins
with a description of everything it does, in order; the code follows that
order, under headings such as `# --- 2. No open sessions or processes ---`.
Every function has a line above it that says what it does. `nas.sh` is a few
functions and a `case` at the bottom that picks one.

**What is shared.**
- `log`, `warn`, `die` (in every script): progress; a problem that does not stop
  the step; stop with an error message.
- `nas-conf.sh`: `nas.conf` and the questions - `nas_conf_load` reads and checks
  the file, `nas_ask` / `nas_ask_yn` / `nas_ask_menu` ask, `nas_conf_save`
  writes the answers back; and the key's backup and sheet - `nas_key_encrypt`,
  `nas_key_decrypt`, `nas_key_write_sheet` and, for sheets printed by
  2026-11_03/_04, their encrypted lines. And the release: `nas_release_require`
  stops a step unless a release file (`release-debian13.conf`) describes this
  Debian and OMV.
- Also in `nas-conf.sh`, what is on the screen: `nas_task` begins a piece of
  work (its output goes only into the log), `nas_talk` a page for the owner,
  `nas_note` keeps what the owner must know for the page "Please read this".
  The picture itself is drawn by `nas-screen.sh`, which only `00` loads.
- `nas-lib.sh`: talking to OMV, only through its own interface (`omv-rpc`,
  wrapped as `nas_rpc`), never by editing its files, so the web UI shows every
  setting.

**Bash in a nutshell** - the constructs that look strangest:

| Written | Means |
|---|---|
| `set -Eeuo pipefail` (at the top) | stop at the first command that fails, at a variable that was never set, and when any part of a pipe fails |
| `cmd \|\| true` | the command may fail; carry on |
| `cmd \|\| die "..."` | if the command fails, stop with this message |
| `[[ test ]] && action` | if the test is true, do the action |
| `[[ ... ]]` / `(( ... ))` | a test (text, files, patterns) / arithmetic |
| `$(cmd)` | the output of the command, used as text |
| `"${VAR:-default}"` | the value of VAR, or the default if it is empty |
| `${x%%.*}` / `${x#*:}` | x with everything from the first `.` cut off / up to the first `:` cut off |
| `${x,,}` / `${x^}` | x in lower case / with a capital first letter |
| `"${LIST[@]}"` / `${#LIST[@]}` | all items of a list / how many there are |
| `IFS=$'\n\t'` (at the top) | words are split only at line breaks and tabs, so names with spaces stay whole |
| `<<<"$text"` / `< <(cmd)` | give text as input / read the output of a command line by line |
| `jq '...'` | picks values out of JSON (what OMV's interface returns) |

**Changing a script.** `bash -n SCRIPT` checks it for syntax errors without
running it. The steps can be run again: they change only what is not as it
should be yet. One exception: OMV's own installer, which step 01 runs each
time, sets some OMV settings back to its own values (see
[01](#01---base-system-and-omv)). Try changes in a virtual machine first.

## What was tested, and what was not

**On real hardware:** one NAS so far, installed on 2026-12-28 and in use since then: an
AMD processor, six NVMe SSDs in raidz2, an encrypted system disk (a SATA SSD), OMV 8.9.6.
The installation with its restarts, the S.M.A.R.T. monitoring of all disks and the
processor's frequency setting work there as this manual says; no scheduled self-test of a
disk was due yet.

**In virtual machines** (Hyper-V, since 2026-12_15 QEMU; small virtual disks), from November 2026 to January 2027:
complete installations with all ten steps, updates of a NAS that an earlier version had
set up, and recoveries after a lost system disk. Wrong answers were typed on purpose, and
the defects that were found are repaired, except for what a power cut in step 01 or
around an update can leave behind ([what to do then](#running-the-setup)). Among other
things:

- **Disks:** mirrors, four disks in raidz2, a plain and an encrypted system disk, disks
  with the RAID of an old NAS; a disk pulled out during the questions, one with a loose
  cable, one that fails and its replacement.
- **Interruptions:** no Internet at the first start, a step that fails and its second
  try, Ctrl+C, a connection that breaks off, power cuts in the middle of steps 01 to 03
  and of `nas update`, and while steps 04 and 08 wait for `KEEP`.
- **Access:** every user's access with a real SMB client, the firewall from outside the
  LAN and from containers.
- **The key:** wrong passphrases, the backup of another NAS, a lost key file put back.
- **Daily use:** `nas add`, `nas restore`, `nas update` with a new kernel of Debian, the
  snapshot plan taken away and chosen again, snapshots missed while the NAS was off, the
  phone messages about a broken disk.
- **The ZFS packages (2026-12_15):** an update without the package list of Proxmox, on a new
  NAS and on one of 2026-12_14 after its update: the packages stay. Without the rule they
  were replaced, `zfs-dkms` could not be built, and the way back in this manual repaired it,
  also after a restart. The same with OMV's own pages: an update there keeps the packages,
  and installing a plugin did not touch them, even without the rule.
- **A pool that would stay closed (2027-01_01):** `zfs-dkms` removed without the command
  that must follow: `nas check` says so, and after a restart the pool really was not open.
  With the commands that it names, the pool was there after the next restart.
- **PhotoStructure:** its download blocked and then working, its page, the page that
  offers another sign-in (nobody signed in with one), and the way back.
- **The screen:** every page but those of step 10 in windows of 80x24 and 120x30, the
  setup on the NAS's own screen, and a Debian that was installed in German.

**Tests with stand-ins** for OMV, ZFS, Docker and the disks, some of them after every
change, the others once: every question with wrong, missing and interrupted answers, older
`nas.conf` files, each state of the key, the rules of the firewall, a kernel that is not
ready, the clock changes in spring and autumn, and the picture of the progress in many
kinds of windows. They are not part of this folder.

**Not seen on a real system yet,** at most in these tests:

- hard disks with moving parts, card readers, an eMMC, disks without self-tests or with a
  temperature limit of their own; an Intel processor's frequency setting, and a processor
  that refuses one;
- a pool in raidz1 or raidz3, or on a single disk;
- a recovery with a missing disk, or with the key typed from the recovery sheet;
- `nas update` with a new Proxmox kernel or a new version of ZFS, and the repair of a
  Proxmox kernel whose installation broke off;
- the wake-up calls for an iPhone, and the messages that ZFS's own event service starts,
  above all the one that a failing disk sends at once;
- a file opened from Windows in a Previous Version (the list of the versions and of the
  files in them was seen);
- a full `/boot`, a firewall that cannot be removed again, and a package system that stays
  busy for more than 15 minutes.

Where OMV refuses a call, the scripts print the manual step with OMV's error message, or
restore the previous state. **Try it in a virtual machine first,** with one disk for the
system and two for the data.

## Version history

Newest first. A version is named after its month and its number in that month:
`YYYY-MM_NN`. Versions before 2026-12_14 were not public; where this manual names one of
them, it is about a NAS that was set up with it.

### 2027-01_01 (2027-01-01)

Three places that could leave the pool closed at the next restart, without a word. The
data was never in danger.
Changed files: `00-install-all.sh`, `01-...sh`, `02-...sh`, `nas-after-update.sh` and
`README.md`.

- **`nas check`** looks whether the pool is imported at the next boot, and names the
  commands if it is not. Before, it said that all is fine when the file was missing that
  ZFS reads for it; removing `zfs-dkms` deletes that file.
- **After a change to the Proxmox kernel by hand,** step 01 no longer names only the first
  of the two commands that remove `zfs-dkms`.
- **Step 02** also reports a `zfs-dkms` that is installed but could not be built. Before,
  it said nothing then.

An installed NAS gets this when `00-install-all.sh` runs once with the new files; no step
runs again. The pool and `nas.conf` stay as they are.

### 2026-12_15 (2026-12-31)

Changed files: `00-install-all.sh`, `02-...sh`, `nas-after-update.sh` and `README.md`.

- **An update no longer replaces the ZFS packages of Proxmox by Debian's.** That could
  happen when updates were installed in OMV's web interface after a restart, while the
  package list of Proxmox was missing. A rule for apt prevents it (step 02; only with the
  Proxmox kernel).
- **The hint of step 02 on removing `zfs-dkms`** names the command that must follow: without
  it, the pool is not opened at the next restart.
- **`nas check`** warns if the rule is missing or does not work, or if ZFS packages of
  Debian are installed; [the way back](#after-updates-and-upgrades) is in this manual.

An installed NAS gets the rule when `00-install-all.sh` runs once with the new files. The
pool and `nas.conf` stay as they are.

### 2026-12_14 (2026-12-28)

The first public version. It works as 2026-12_13 does.
Changed files: `00-install-all.sh`, the steps `01-...sh`, `03-...sh`, `04-...sh`,
`06-...sh` and `09-...sh`, `nas-conf.sh`, `nas-banner.sh`, `nas-after-update.sh` and
`README.md`.

- **One line downloads the setup and starts it** ([TL;DR](#tldr)). On a NAS that is set
  up, the same line brings the newest version.
- **If PhotoStructure cannot be downloaded,** the page also names a setting of the DNS
  server Unbound that causes it.
- **The rest** is only texts, comments and the examples in them.

An installed NAS needs nothing from this version.

## Licence

Copyright (C) 2026 The nas-setup contributors

These scripts and this manual are free software: you can redistribute them
and/or modify them under the terms of the GNU General Public License as
published by the Free Software Foundation, either version 3 of the License,
or (at your option) any later version (`GPL-3.0-or-later`).

They are distributed in the hope that they will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
A PARTICULAR PURPOSE. See the GNU General Public License for more details.

The file `LICENSE` holds the licence; if it is missing, see
<https://www.gnu.org/licenses/>. In short: use, change and share the scripts
freely; whoever passes them on, changed or not, does so under the same
licence, with its text (`LICENSE`) and with the source; a changed copy also
says that it was changed, and when. The software that the setup uses and
installs (Debian, OpenMediaVault, Docker, PhotoStructure and others) has
licences of its own.
