# LidWake

Keeps a laptop running **with the lid closed and no external monitor**: a MacBook, or a **Windows laptop** (see [Windows](#windows)). It ends when the first of your chosen events happens: Claude finishes, the battery gets low, a process exits, a timer runs out, and so on. You can change a running session from the terminal, the menu bar or tray, or **your phone**.

## How it works (Mac)

macOS always sleeps when you close the lid unless an external display is connected. `caffeinate` can't stop that. Only `pmset -a disablesleep 1` can, and it needs root. The installer adds a sudoers rule that lets LidWake run exactly that command (plus `disablesleep 0` and `shutdown -h now`) without a password. When the event happens, LidWake turns normal sleep back on and then sleeps, shuts down, or does nothing.

What gets installed:

| Part | What it is |
|---|---|
| `lidwake` | The engine and CLI (bash). The session re-reads its event list every 5 s, so you can add or remove events while it runs. |
| `lidwaked` | Remote control server (Swift, LaunchAgent). Serves the web page and a token-protected API, connects to the relay or tunnel, and ends the session if the Mac gets critically hot. |
| `relay/` | End-to-end encrypted relay (Node) for a permanent link, plus optional accounts (Postgres). Deploy it to Render. |
| `LidWake.app` | Menu bar app: start, add or remove events, and a QR code for your phone. |
| `com.lidwake.recover` | Runs at login. Turns sleep back on if a session ever crashed. |

Safeguards:
- If the session process dies, `lidwaked` notices within 30 s and turns normal sleep back on (and the login check catches it too).
- If something else turns sleep back on mid-session, the session turns it off again within 5 s, so closing the lid doesn't sleep the Mac by surprise.
- `start` (and `add --battery`) refuse when the battery is already at or below the limit, instead of starting and sleeping the Mac a second later.
- A signal only counts if the session is waiting for it, so a Claude reply that finished earlier can't end a `--claude` event you add later.
- Changes from the terminal, menu bar, web page and Handoff at the same time are serialized.
- Re-running `install.sh` keeps your remote mode, and a failed Swift build keeps the server and app you already have. `LIDWAKE_UPDATE=1 bash install.sh` reinstalls quietly; `lidwake version` shows the installed commit.

## Install

On Windows, see [Windows](#windows). On a Mac:

```bash
cd LidWake
bash install.sh                 # REMOTE=0 bash install.sh to skip the web server
lidwake claude-hook --install   # optional: lets --claude work
```
The server and the app need `swiftc`; run `xcode-select --install` first if you don't have it. To remove everything, run `bash uninstall.sh`.

## Use

```bash
lidwake start --claude -b                       # until Claude Code finishes its reply
lidwake start --process ffmpeg --then shutdown  # until ffmpeg exits, then shut down
lidwake status                                  # events with their IDs
lidwake add --for 1h                            # add an event to the running session
lidwake extend 7 30m                            # push timer #7 back
lidwake remove 3                                # drop event #3
lidwake set then none                           # change what happens at the end
lidwake set display on                          # keep the screen lit (also: start --display)
lidwake end                                     # end now and run the "then" action
lidwake stop                                    # end now, just allow sleep
```

Options: `--display` keeps the display on, `--battery N`, `--max`, `--then`, `-b`.

Events: `--claude`, `--pid`, `--process`, `--for`, `--at`, `--file`, `--cmd`, `--signal`, `--unplug`, `--battery N`.

### Pipe any command into it

```bash
make build | lidwake                         # awake until the build finishes
./train.sh 2>&1 | lidwake --then shutdown    # include stderr, then shut down
rsync -a src/ dst/ | lidwake --battery 20    # any start options work
```
The event is the piped command finishing (its output closing). The output still shows in your terminal. If a session is already running, the pipe is added to it as one more event. Ctrl-C stops the session, or, if the session was already running before the pipe, just removes the pipe's event.

Safety limits that are added automatically (you can remove them):
- **battery ≤ 10%**
- a **12h limit**, unless you set `--for` or `--at`

### Keep the display on

By default a session only blocks *system* sleep (`caffeinate -i`), so with the lid open the screen still turns off after your Energy "Turn display off" timeout. If macOS is set to require a password after the display turns off, that also locks the Mac. `--display`, `lidwake set display on|off`, or the **Keep the display on** toggle in the menu bar adds a display-sleep assertion (`caffeinate -d`) for the session. You can switch it on or off while the session runs.

With the lid closed, the built-in screen is physically off no matter what. Opening the lid lights it again.

### Fake lock screen

In the menu bar app, turn on **Fake lock screen when the lid opens**. While a session runs, opening the lid or waking the screen shows a full-screen cover that looks like the macOS lock screen: blurred wallpaper, clock, your name and picture. Your **Mac login password** dismisses it. You can also show it any time with **Show fake lock screen now**.

While it's up, ⌘Q and other Command shortcuts are blocked, so the cover can't just be quit. If you need out without typing the password, hold **Control-Option-Shift-Command-L** for 2 seconds.

The Mac is **not** actually locked underneath, so apps, Claude Code, computer use, downloads and remote control keep running as an unlocked session.

- The password is checked locally through OpenDirectory. It is never stored or sent anywhere.
- While the cover is up, Cmd-Tab, Force Quit, the Dock, the menu bar and log-out shortcuts are blocked, and every connected display is covered.
- It's a privacy cover, **not real security**. If you ever need to get past it without the password, run `pkill -x LidWake` over SSH, or hold the power button. If the password can't be verified at all, the cover refuses to appear.
- For it to replace the real lock, also turn on **Keep the display on** and set *System Settings → Lock Screen → Require password after screen saver begins or display is turned off* to a delay you're comfortable with. Otherwise the real lock screen can appear on top of it.

## Remote control: any device, anywhere

```bash
lidwake remote        # prints the internet link and the local-network link
```
Open the link in any browser (phone, laptop, tablet, a work PC), on any network, or scan the QR code in the menu bar app. On phones the page is one column; on wider screens it has two. The Mac only makes outgoing connections, so you don't need to forward any router ports.

How the Mac is reachable from the internet (switch any time with `lidwake remote --public MODE`):

| Mode | Setup | Address |
|---|---|---|
| `relay` (default) | None. The installer uses the hosted relay at `https://lidwake-relay.onrender.com`; to run your own, see below. | `https://lidwake-relay.onrender.com/#d=…&k=…`: **permanent** and **end-to-end encrypted**. |
| `cloudflare` | None; the installer adds `cloudflared` | `https://<random>.trycloudflare.com`. It **changes when the Mac restarts**: run `lidwake remote` again, or set up `NTFY_URL` (below) to get the new address as a push notification. |
| `tailscale` | Install [Tailscale](https://tailscale.com/download/mac) on the Mac and sign in. The device you open the page from needs nothing. | `https://<mac>.<tailnet>.ts.net`, **permanent**, so you can bookmark it. The first time, Tailscale may print a link to approve Funnel. |
| `off` | | Local network only: `http://<mac-ip>:7878` |

### Accounts (optional)

On the relay page you can **create an account** (an email and a password; nothing is ever emailed). Each Mac you open while signed in is saved to it. After that, signing in on any phone, laptop or work PC takes you straight to your Mac, with no link to copy. If you have several Macs, a picker appears at the top.

The installer opens the page on the Mac at the end. Sign in there and that Mac is added. Later, `lidwake remote --open` does the same.

Accounts keep the end-to-end encryption:
- Your password never leaves the browser. It's stretched with PBKDF2-SHA256 (600,000 rounds) and split into two keys. The **auth key** is sent to sign you in, and the relay stores only a scrypt hash of it. The **vault key** never leaves the browser and encrypts each saved Mac's link.
- So the database holds only hashes and ciphertext. Neither the server nor anyone who steals the database can reach your Macs without cracking your password.
- That also means **a forgotten password can't be reset**. Make a new account and open each Mac's link again; the Macs themselves keep working.
- Wrong passwords are rate-limited (10 per IP and 20 per account per 15 minutes). Sessions last 90 days. **Account → Delete account** removes everything.
- Links still work without an account.

From the page you can:
- see the battery level and time left
- add events (Claude, timer, clock time, process, PID, file, charger, battery, safety limit, signal)
- use **+30m** on timers and remove events
- change what happens at the end
- **Stop** or **End now**
- start a new session when none is running

### Run your own relay (optional)

The installer uses the hosted relay by default. Because of the encryption, that relay can't read or change your commands, so running your own isn't needed for security. Do it if you want to stay independent of the hosted one.

[![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/aaryanbindage/Lidwake)

1. Click the button, or in Render go to **New → Blueprint** and pick this repo. It uses `render.yaml`: a free Node web service called `lidwake-relay`. Render asks for **`DATABASE_URL`**, the Postgres database that accounts are stored in:
   - **Supabase (free):** create a project, then go to **Connect → Session pooler** and copy the URI. Replace `[YOUR-PASSWORD]` with the database password, URL-encoding any special characters (`@` → `%40`, for example). Use the pooler, not the "direct connection" address, which is IPv6-only and unreachable from Render.
   - Any other Postgres works too. SSL is used automatically for non-local hosts. The relay creates its tables on startup and turns on row level security, so Supabase's public Data API can't read them.
   - Leave it empty to run the relay without accounts. Self-hosting with a persistent disk can use `ACCOUNTS_FILE=/path/accounts.json` instead.
   - To add or change it later, go to **lidwake-relay → Environment** in Render.
2. Copy the service URL Render gives you, e.g. `https://lidwake-relay.onrender.com`.
3. On each Mac, run `lidwake remote --public relay https://lidwake-relay.onrender.com`. Or install with `RELAY_URL=… bash install.sh`.
4. To make your relay the default for everyone who installs from your copy of the repo, put its URL in `DEFAULT_RELAY_URL` near the top of `lidwake`.

One relay serves any number of Macs. Each Mac gets its own random device ID and key.

How the relay is secured:
- **Mac connects out.** The Mac makes an outgoing, long-polling HTTPS connection to the relay, so it never accepts inbound connections. It proves which device it is with a 256-bit secret; its device ID is derived from that secret.
- **End-to-end encryption.** Every request and reply is encrypted with **AES-256-GCM**. The key exists only on the Mac and in the link after `#`, and browsers never send that part to any server. The relay only sees device IDs and ciphertext, so it can't read, forge, or change commands. A hijacked or malicious relay could at worst drop messages.
- **No replays.** Requests carry a timestamp and a single-use nonce, and replies echo the nonce. A captured request can't be replayed, and a reply can't be swapped onto a different request.
- **Nothing readable stored.** The relay logs no traffic. Its database holds only account data, as hashes and ciphertext (see Accounts above).
- **Free tier note.** Render's free tier sleeps when idle. A Mac's long-poll keeps it awake while LidWake is running; if it does fall asleep, the first request takes about a minute to wake it.
- **Leaked link.** Run `lidwake remote --new-token`. That rotates the key, and old links stop working.

Security (direct and tunnel modes):
- Every API call needs the 128-bit token in the link. If a link leaks, run `lidwake remote --new-token`.
- After 20 wrong tokens in a minute, the API is locked for a minute.
- The token sits after `#` in the link, so browsers never send it in requests or logs. The page keeps it in that browser's storage.
- `--cmd` events are refused over the network, so the token can't be used to run arbitrary commands.
- Internet traffic is HTTPS (through the tunnel). The local-network link is plain HTTP.
- With `cloudflare`, a new address is a new site to the browser, so it asks for the token again. Open the full link from `lidwake remote`, or paste the token in.
- Change the port with `REMOTE_PORT=8080` in `~/Library/Application Support/LidWake/config`.
- If macOS asks whether `lidwaked` may accept incoming connections, click Allow.

### Phone notifications when it ends

Add `NTFY_URL=https://ntfy.sh/<some-random-topic>` to the config file and subscribe to that topic in the [ntfy](https://ntfy.sh) app. You'll get a push notification when the session ends and why. This is useful because once the Mac sleeps, the web page can't tell you.

## Claude Code

`lidwake claude-hook --install` adds a `Stop` hook to `~/.claude/settings.json` (it backs up the file first). The hook runs `lidwake signal claude`, and does nothing if no session is running.
- **Any** Claude Code session finishing ends the LidWake session.
- If Claude is waiting on a permission prompt, it hasn't finished. LidWake stays awake until the battery or safety limit, so use auto mode for runs where you're away, or keep an eye on it from the remote page.

### Handoff support

LidWake supports [Handoff](https://github.com/maxvbuda/handoff), a great tool for sending ideas from your Apple Watch (or Pixel Watch) to Claude Code on your Mac. Handoff is one of the best uses for LidWake: Claude keeps working on your notes with the lid closed, so you can put the Mac down, walk away and keep sending ideas from your wrist.

To turn on LidWake's Handoff support:

```bash
handoff extras install lidwake
```
From then on, LidWake keeps the Mac awake whenever `handoff start` or `handoff host` is running. It lets the Mac sleep again once Handoff stops, or when the battery reaches 10%. A LidWake session you started yourself is left alone. LidWake also keeps itself up to date there, following this repo.

## Windows

LidWake runs on Windows 10 and 11 laptops too, with the same commands and events. Nothing needs admin rights.

```powershell
git clone https://github.com/aaryanbindage/Lidwake; cd Lidwake
windows\install.cmd                                   # or double-click it in Explorer
```
Or install straight from GitHub in PowerShell, without git:
```powershell
irm https://raw.githubusercontent.com/aaryanbindage/Lidwake/main/windows/install.ps1 | iex
```
Then open a **new** terminal (PowerShell, cmd or Git Bash) and use it just like on the Mac:
```powershell
lidwake start --claude -b             # until Claude Code finishes its reply
lidwake start --for 2h --display -b   # two hours, screen stays on
python train.py | lidwake --then shutdown
lidwake status
lidwake stop
lidwake claude-hook --install         # lets --claude work
```

How it works on Windows:
- Windows sleeps on lid close because of the power plan's **"When I close the lid"** setting. A session saves that setting, sets it to **Do nothing** with `powercfg` (no admin needed), and blocks idle sleep with `SetThreadExecutionState`. When the session ends, your original setting is put back, then the PC sleeps, hibernates, shuts down or does nothing (`--then sleep|hibernate|shutdown|none`).
- If you switch power plans mid-session, the new plan is handled too. If something sets the lid back to sleep, the session sets it to Do nothing again within 5 s.
- **Safeguards:** if the session is killed, the tray app notices within 30 s and puts your lid setting back. A check at sign-in does the same. `lidwake recover` does it by hand. A lid setting that was already "Do nothing" before LidWake is left alone.
- Everything else works the same as on the Mac: the event list you can change mid-session, the battery and 12 h safety limits, signals, the Claude Code hook, `--display`, pipes, and `NTFY_URL` push notifications (the config is `%LOCALAPPDATA%\LidWake\config`).

**Remote control from your phone** works on Windows too, with the same page, relay, accounts and end-to-end encryption as on the Mac (see [Remote control](#remote-control-any-device-anywhere)). The installer sets it up with the hosted relay and opens the page so you can sign in and add the PC to your account. `lidwake remote` prints the link, and the tray's **Remote control** menu opens or copies it.
- The Windows server (`lidwaked`) only makes outgoing connections to the relay, so there's no firewall prompt. By default it answers only on this PC. `lidwake remote --lan on` also serves the page to your local network; Windows may ask once whether PowerShell can use the network.
- `--public cloudflare` needs `cloudflared` (`winget install --id Cloudflare.cloudflared`), and `--public tailscale` needs [Tailscale](https://tailscale.com/download/windows).
- Encryption uses Windows' own AES-GCM (CNG), in the same format as the Mac and the browser. The relay can't tell them apart.
- If `lidwaked` stops, the tray app restarts it within 30 s. It also checks for crashed sessions, like the Mac's.

**Tray app.** The cup icon in the notification area (it may be under the **^** arrow; drag it out to keep it visible) starts sessions, adds or removes events, adds 30 minutes to timers, and changes what happens at the end and whether the display stays on. It starts when you sign in.

**Fake lock screen.** In the tray menu, turn on **Fake lock screen when the lid opens**. It asks for your Windows password once, to make sure it can check it; if that fails, it stays off. While a session runs, opening the lid or waking the screen then shows a full-screen cover with your blurred wallpaper, the clock, and your name and picture. Your **Windows account password** dismisses it; a Windows Hello PIN won't work. The PC isn't actually locked, so apps and Claude Code keep running.
- The password is checked locally with Windows' `LogonUser`. It is never stored or sent anywhere. Every try is a real Windows logon attempt, so it allows at most 6 wrong passwords per 15 minutes. That stays under Windows' default lockout of 10, so guessing can't lock your actual account.
- The Windows keys, Alt+Tab, Alt+F4 and Ctrl+Shift+Esc are blocked while it's up, and every monitor is covered.
- It's a privacy cover, **not real security**. Ctrl+Alt+Del can't be blocked by any app, and from there Task Manager can end it.
- For it to replace the real lock, also turn on **Keep the display on**, and under *Settings → Accounts → Sign-in options* set *"If you've been away, when should Windows require you to sign in again?"* to **Never**. Otherwise the real lock screen can appear on top of it.

Not on Windows yet: the thermal shutoff, a QR code for the phone link, and Handoff support.

To update, run the installer again (`$env:LIDWAKE_UPDATE=1` makes it quiet). To remove everything:
```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\LidWake\uninstall.ps1"
```

## Caveats

- A closed laptop runs warmer. Don't put it in a bag while a session is running. (On a Mac, `lidwaked` ends the session if the thermal state becomes critical; Windows has no such check yet.)
- When the session ends with sleep or shutdown, the web page loses its connection. That's expected.
- Logs are in `~/Library/Application Support/LidWake/` (`lidwake.log`, `com.lidwake.remote.log`) on a Mac, and `%LOCALAPPDATA%\LidWake\lidwake.log` on Windows.
