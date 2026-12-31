# R15 Link

Personal iOS app for the Yamaha R15 M. It connects to the bike over Bluetooth, keeps the link
alive in the background, shows live readings, sends titles and turn cues to the TFT, and routes
offline in Delhi NCR.

## First run

Open **Settings > Your bike** and enter your bike ID and six-digit passkey. They are stored only on
the iPhone. **Never commit them to this repository.** Updating over 0.9.x keeps the existing
registration, so the bike reconnects without entering them again.

## How to build it without owning a Mac

The build runs on GitHub's **free macOS cloud runner**. You never touch Xcode.

1. Create a new GitHub repo (private is fine) and push this folder to it
   (or upload the files via the GitHub web UI). Keep the structure:
   ```
   project.yml
   App/…swift, App/Info.plist
   .github/workflows/build.yml
   ```
2. Go to the repo's **Actions** tab → the **Build unsigned IPA** workflow runs on push
   (or click **Run workflow**).
3. When it finishes (~3–4 min), open the run → **Artifacts** → download
   **`R15Link-unsigned-ipa`** → unzip to get `R15Link.ipa`.

## How to install it on your iPhone (from Windows)

Use **Sideloadly** (https://sideloadly.io) or **AltStore** — both run on Windows.

1. Install Sideloadly on your PC, connect the iPhone by USB, trust the computer.
2. Drag `R15Link.ipa` into Sideloadly, enter your **Apple ID** (a free one works).
3. Click **Start**. First launch: on the iPhone go to
   **Settings → General → VPN & Device Management → [your Apple ID] → Trust**.
4. Open the app, tap **Connect & Authenticate** with the bike awake and nearby.

Notes:
- Free Apple ID → the app stops working after **7 days** and must be re-installed.
  **AltStore** can auto-refresh it over WiFi while your PC is on. A paid Apple Developer
  account ($99/yr) makes it last a year.
