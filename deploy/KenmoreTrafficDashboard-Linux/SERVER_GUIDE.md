# Server guide: from a new VPS to a link you can share

This walks through putting the Kenmore Traffic Study Dashboard on a Linux VPS from a
Windows PC, step by step. At the end you have:

- a secure link like **`https://203.0.113.10`**, with **no port number** and a padlock in
  the browser, that anyone can open;
- a dashboard that runs **24/7** on its own: it survives closing your windows, turning
  off your PC, crashes and server reboots, and restarts itself every night at 12 AM;
- a way to **send new studies** from the share to the server, by hand or automatically,
  after which the study list updates by itself.

For a quick reference of commands, see [README.md](README.md).

---

## What you need

| | |
|---|---|
| **A Linux VPS** | Ubuntu 24.04 LTS is the easiest choice. 2 GB RAM, 2 CPUs, and at least 25 GB of disk (the study data alone is about 10 GB). |
| **From your VPS provider** | the server's **public IP address** and an **SSH login** (user name + password, or a key). |
| **On your Windows PC** | **[WinSCP](https://winscp.net)** (free) to send files, and **PowerShell** (built in) to type commands on the server. |
| **The app** | `deploy\KenmoreTrafficDashboard-Linux.tar.gz` from this project. If it is missing or old, build it: `python scripts\package_deploy.py --linux --zip` |

In the commands below, replace `SERVER_IP` with your server's IP and `you` with your
login name. **If your provider only gives you `root`**, log in as `root` and leave out
`sudo` wherever you see it.

---

## Step 1: Connect to the server

**WinSCP (for files).** Open WinSCP. In the Login window choose **New Site**, then:

- File protocol: **SFTP**
- Host name: `SERVER_IP`, Port: `22`
- User name / Password: from your provider

Click **Save**, then **Login**. The first time, WinSCP asks whether to trust the server's
key: choose **Accept**. The left pane is your PC; the right pane is the server.

**PowerShell (for commands).** Open PowerShell and run:

```powershell
ssh you@SERVER_IP
```

Answer `yes` to the first-time question and type your password (nothing shows while you
type; that is normal). The prompt changes to something like `you@server:~$`. Every
command in steps 2–6 is typed **here**, in this server window.

---

## Step 2: Upload the app

1. In WinSCP, drag `KenmoreTrafficDashboard-Linux.tar.gz` from the left pane into your
   home folder on the right (`/home/you`, where WinSCP opens by default).
2. In the server window, unpack it into `/opt`:

   ```bash
   sudo tar -xzf ~/KenmoreTrafficDashboard-Linux.tar.gz -C /opt
   ```

   That creates `/opt/KenmoreTrafficDashboard-Linux`.

> Upload the **.tar.gz**, not the loose folder. The archive keeps the scripts marked as
> runnable; a folder dragged over from Windows loses that. If you already dragged the
> folder, run `chmod +x /opt/KenmoreTrafficDashboard-Linux/*.sh`.

---

## Step 3: Upload the study data (first time)

The server cannot see the `V:` drive, so it gets its own copy of the study folder.

1. In the server window, create the folder that will hold it:

   ```bash
   sudo mkdir -p /srv/kenmore && sudo chown $USER /srv/kenmore
   ```

2. In WinSCP:
   - **Right pane** (server): go to `/srv/kenmore` (type it in the path box above the pane).
   - **Left pane** (your PC): go to `V:\Public Works\Engineering\TRAFFIC\Traffic Studies`.
   - Select the **Speed and Volume Studies** folder and press **F5** (Upload).
   - In the Upload window click **Transfer settings…**. In **File mask**, paste:

     ```
     *_Raw.csv; *_Notes.txt; *_Report.xlsx; *_Loc*.*; *_Map*.* | __vers__/
     ```

     Click **OK**, then **OK** to start.

The mask sends only the files the dashboard reads: the raw data, notes, report workbook,
site photo and location map. That is about **10 GB** instead of the share's
**47 GB**. The first upload takes a while. If it is interrupted, start it again and
choose **No to All** (skip what is already there) when WinSCP asks about files that already exist.

The data now sits at `/srv/kenmore/Speed and Volume Studies`, which is already the
`data_dir` in `config.yaml`.

---

## Step 4: Check the settings

```bash
cd /opt/KenmoreTrafficDashboard-Linux
sudo nano config.yaml
```

The defaults fit this guide. The lines that matter:

- `data_dir`: the folder from step 3 (`/srv/kenmore/Speed and Volume Studies`).
- `schedule.restart_time`: `"00:00"`, the 12 AM restart.
- `schedule.timezone`: `America/Los_Angeles`, so "12 AM" means Kenmore's midnight,
  not the server's UTC midnight.

Save with **Ctrl+O**, **Enter**, then exit with **Ctrl+X**.

---

## Step 5: Install

```bash
sudo ./install.sh
```

This takes a few minutes. It installs Python and nginx, sets everything up and, at the
end, prints the link to share:

```
   Done. Share this link:
       https://SERVER_IP
```

**Then open ports 80 and 443 at your provider.** Most VPS providers have a firewall ("security
group", "firewall rules", "networking") in their web console. Allow **TCP ports 80 and 443**
from anywhere. Until you do, the link times out from outside.

The installer also gets a free **HTTPS certificate** for the server's IP address from Let's
Encrypt, so the browser shows a padlock instead of "Not secure". These certificates last about
6 days and renew automatically; plain `http://` links redirect to `https://`.

Open the link in your browser. You should see the dashboard with the study list.

---

## Step 6: It runs 24/7: what that means

You do **not** need to keep anything open. The installer made the dashboard a system
service, so the server itself keeps it running:

| Situation | What happens |
|---|---|
| You close PowerShell / WinSCP, or turn off your PC | Nothing. It keeps running on the server. |
| The dashboard crashes | It is restarted within 5 seconds. |
| The server reboots | It starts again by itself at boot. |
| Every night at 12:00 AM | It restarts, and the study list is rebuilt fresh. |
| Every 6 hours | The HTTPS certificate is checked and renewed when due. |
| New studies arrive in the data folder | The study list updates within about two minutes. |

**Do not start it by hand** with `streamlit run …` or the Windows `.bat` files. A
hand-started copy runs on **port 8501** (that is where a `:8501` link comes from), stops
when you close the window, and is not the one the services manage.

To check on it from the server window:

```bash
cd /opt/KenmoreTrafficDashboard-Linux
./manage.sh status                     # running? study count? last update?
systemctl list-timers kenmore-nightly-restart.timer    # when the next 12 AM restart is
```

To see for yourself that it survives a reboot: `sudo reboot`, wait a minute, and open
the link again.

---

## Step 7: Keep the data up to date

New studies have to reach the server's copy before the dashboard can show them. Once
they arrive, the server updates the study list by itself. Pick one way to send them.

### A. By hand with WinSCP (whenever you like)

1. Connect in WinSCP (step 1). Left pane: the `Traffic Studies` folder on `V:`.
   Right pane: `/srv/kenmore`.
2. **Commands › Synchronize…** (Ctrl+S).
3. Set:
   - Local directory: `V:\Public Works\Engineering\TRAFFIC\Traffic Studies\Speed and Volume Studies`
   - Remote directory: `/srv/kenmore/Speed and Volume Studies`
   - Direction: **Remote**. Mode: **Synchronize files**.
   - Tick **Delete files** (see the note below) and **Preview changes**.
   - **Transfer settings…** › File mask: the same mask as in step 3.
4. **OK**. WinSCP lists what it will upload and delete. Check it, then **OK**.

### B. Automatically, every 30 minutes (recommended)

The `windows-sync` folder in this bundle does option A unattended. You set it up once,
on a Windows PC that can see the share and is usually on.

**1. Copy the folder.** Copy `windows-sync` to `C:\KenmoreSync`.

**2. Log in with a key instead of a password**, so no password is stored in a file:

1. In the WinSCP Login window, select your site and click **Edit**, then **Advanced…**
2. **SSH › Authentication**. Under **Tools**, choose **Generate New Key Pair with
   PuTTYgen**. In PuTTYgen click **Generate**, move the mouse until it finishes, then
   **Save private key** as `C:\KenmoreSync\kenmore_server.ppk` (no passphrase, so a
   scheduled run can use it). Close PuTTYgen.
3. Back in Authentication, set **Private key file** to that `.ppk`, then
   **Tools › Install Public Key into Server**. Log in with your password when asked.
4. **OK**, **Save**. Logging in now uses the key.

**3. Paste the server's details into the script.** In the Login window, select your site,
then **Manage › Generate Session URL/Code…**, **Script** tab. Copy the line that starts
with `open sftp://` (it includes the server's `-hostkey`, which an unattended run
needs). Open `C:\KenmoreSync\sync_to_server.txt` in Notepad and replace the `open …`
line with it. Make sure it ends with
`-privatekey="C:\KenmoreSync\kenmore_server.ppk"`; add that if it is missing.

**4. Check the two paths** at the top of `C:\KenmoreSync\sync_to_server.bat`:
`LOCAL` (the share, already set to its `\\cok-fs1\…` path) and `REMOTE` (must match
`data_dir` on the server).

**5. Test it.** Double-click `sync_to_server.bat`. It should end with `Done.`. Details
are in `sync_last_run.log`; one line per run goes to `sync_history.log`.

**6. Schedule it.** In PowerShell on that PC:

```powershell
$action  = New-ScheduledTaskAction -Execute "C:\KenmoreSync\sync_to_server.bat"
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 30)
Register-ScheduledTask -TaskName "Kenmore - sync studies to server" -Action $action -Trigger $trigger
```

It runs every 30 minutes while you are logged in to that PC (a console window flashes
briefly each time). After the first full upload a run takes seconds. To stop it:

```powershell
Unregister-ScheduledTask -TaskName "Kenmore - sync studies to server" -Confirm:$false
```

### About "Delete files"

When someone reclassifies a study by **moving** its folder on the share (into
`_Incomplete` or `_Compromised Studies`), the server must lose the old copy too, or the
study shows up twice. That is what **Delete files** (option A) and `-delete` (option B)
do: anything gone from the share is removed from the server's copy. Only the server's
copy is ever changed; **nothing on the share is touched**.

The batch file refuses to run if the share is unreachable, so a disconnected `V:` can
never look like "everything was deleted".

### Other tools

- **FileZilla** is fine for one-off uploads, but it cannot mirror deletions, so moved
  studies would appear twice.
- **`scp`** (built into PowerShell) copies everything every time; fine for a one-time
  copy, slow for regular updates.
- **rclone** can also do this (`rclone sync` to an SFTP remote with `--include` filters)
  if you already use it.

---

## Step 8: Updating the app later

See **Updating to a new version** in [README.md](README.md). In short: upload the new
`.tar.gz`, extract it over the old folder **leaving out `config.yaml`**, then
`sudo ./install.sh`.

---

## Troubleshooting

| What you see | Cause and fix |
|---|---|
| The link has **`:8501`** in it | The app was started by hand (e.g. `streamlit run …`), not by the installer. Stop it with **Ctrl+C** in the window where it runs, then run `sudo ./install.sh` (or `sudo ./manage.sh restart` if it was installed before). The real link has no port: `https://SERVER_IP`. |
| The link **times out** | Port 80 is closed at the VPS provider. Add the firewall rule from step 5. |
| Browser says **"Not secure"** | The HTTPS certificate could not be fetched. Read `logs/certbot.log` in `/opt/KenmoreTrafficDashboard-Linux`; usually port 80 is blocked or the IP is wrong (`https.ip_address` in `config.yaml`). Fix it, then `sudo ./install.sh`. |
| **"Welcome to nginx!"** page | Another nginx site holds port 80. Re-run `sudo ./install.sh` and read its warnings. |
| **"502 Bad Gateway"** | The dashboard is starting or has stopped. Wait 10 seconds; if it stays, run `./manage.sh logs`. |
| **"Study folder is not reachable"** on the page | `data_dir` in `config.yaml` is wrong, or the folder is not readable. Run `./manage.sh check`. |
| A new study **doesn't appear** | Did it reach the server? Look in WinSCP under `/srv/kenmore/…`. Then check `logs/catalog.log` for `change seen` / `rebuild done`. `sudo ./manage.sh refresh` forces a rebuild. |
| WinSCP: **Permission denied** in `/opt` or `/srv/kenmore` | Upload to your home folder and use `sudo` in the server window, or re-run the `chown` from step 3. |
| `sync_to_server.bat`: **Host key wasn't verified** / **does not exist** | The `open` line still has the placeholder or no `-hostkey`. Redo step 7B-3. |
| `sync_to_server.bat`: **Authentication failed** | The key is not installed on the server, or the `-privatekey` path is wrong. Redo step 7B-2. |
| Restart happens at the wrong hour | Set `schedule.timezone` in `config.yaml`, then `sudo ./install.sh`. |

---

## Note on access

Anyone who can reach the server's IP can use the dashboard and download reports; there
is no login. That is the intent of this setup; just be aware the study data becomes
public.
