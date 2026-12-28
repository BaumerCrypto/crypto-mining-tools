# nerd_perf_watch.sh

Watches AxeOS miners (Bitaxe, NerdQAxe family) for one specific failure: the miner is online and hashing, but well below what it should be doing. Sends one Discord alert when that lasts, and one when it recovers.

GSSM (the miner dashboard, part of the [GSS/GSSM stack by MMFP Solutions](https://mmfpsolutions.com/)) already alerts on a miner going offline, dropping to zero hashrate, running hot, or failing over. A miner that's up but running 20% low trips none of those. Its triggers watch temperatures and fans, not hashrate. This script covers that gap and nothing else.

---

## Why it exists

After a cold power-on, a NerdQX came up in a degraded state: about 79% of its expected hashrate, drawing slightly *more* power than normal, with 0 rejects and a healthy pool connection. It ran that way for 18 hours before anyone noticed. A power cycle fixed it immediately. Every dashboard showed it as "fine", because by every metric an alert looks at, it was.

---

## How It Works

Every 5 minutes (via cron), for each configured miner, the script:

1. GETs `http://{ip}/api/system/info` (AxeOS REST API on port 80)
2. Works out the miner's **expected** hashrate from what the miner reports about itself:

   ```
   frequency (MHz) × smallCoreCount × asicCount / 1000 = expected GH/s
   ```

   A NerdQAxe++ at 600 MHz: 600 × 2040 × 4 / 1000 = 4,896 GH/s. A NerdQX at 850 MHz: 6,936 GH/s. Nothing is hardcoded, so changing a miner's frequency needs no edit here.
3. Compares the miner's **10-minute average** hashrate (`hashRate_10m`) to that expected figure
4. Skips the miner if it has been up for less than 15 minutes (the 10-minute average is still climbing during warm-up)
5. Counts consecutive low polls per miner. After `CONSECUTIVE` low polls in a row, it sends **one** alert
6. Once an alerted miner is back at or above `RECOVER_THRESHOLD`, it sends **one** recovery message

If a miner is unreachable it's logged and skipped, with no alert. Offline detection is GSSM's job, and this script doesn't duplicate it.

An alert that fails to send (a Discord error, say) isn't recorded as sent, so it's retried on the next poll.

---

## Configuration

Edit the variables at the top of the script:

```bash
# Format: "DisplayName:IP" — display names must be unique
MINERS=(
    "Miner1:YOUR_MINER1_IP"
    "Miner2:YOUR_MINER2_IP"
    "Miner3:YOUR_MINER3_IP"
    "Miner4:YOUR_MINER4_IP"
)

PERF_THRESHOLD="${PERF_THRESHOLD:-88}"        # % of expected — below this counts as low
RECOVER_THRESHOLD="${RECOVER_THRESHOLD:-90}"  # % of expected — at/above this after an alert = recovered
CONSECUTIVE="${CONSECUTIVE:-3}"               # low polls in a row before alerting
POLL_MINUTES=5                                # matches the cron interval (used in the alert text)
MIN_UPTIME=900                                # seconds — miners still warming up are skipped

LOG_FILE="/home/ubuntu/nerd_perf_watch.log"
STATE_DIR="/home/ubuntu/.nerd_perf_state"
WEBHOOK_FILE="/home/ubuntu/Discord_Webhook.txt"   # alerts channel
HTTP_TIMEOUT=8

TZ='UTC'   # adjust to your local timezone
```

`PERF_THRESHOLD`, `RECOVER_THRESHOLD` and `CONSECUTIVE` can also be set from the environment for a one-off run (see [Testing](#testing)).

### Choosing the thresholds

Check what your miners normally run at before you pick a threshold. `--dry-run` prints each miner's `Perf` percentage. Healthy NerdQAxe-family miners in the reference setup sit between about 93% and 99% of expected. The degraded boot that prompted this script ran at 79%. 88% sits between the two with room on both sides. A miner that normally runs lower needs a lower threshold, or it will alert on a normal day.

The 2-point gap between `PERF_THRESHOLD` (88) and `RECOVER_THRESHOLD` (90) stops a miner hovering right at the line from flipping between alert and recovery.

With the defaults, an alert arrives about 15 minutes after a miner settles low (3 polls × 5 minutes), or about 30 minutes after a bad boot (15 minutes of warm-up, then 15 minutes of low readings).

---

## Discord Messages

Alert:

```
⚠️ Nerd Performance (2026-12-28 16:05)
🐢 Miner4 is underperforming — 5.48 of 6.94 TH/s expected (79.0%) for 15+ min. It is online and hashing, so GSS Miners won't flag it. A power cycle often clears this.
```

Recovery:

```
⚠️ Nerd Performance (2026-12-28 16:10)
✅ Miner4 recovered — 6.51 of 6.94 TH/s (93.8%).
```

They go to the same alerts webhook file as `avalon_temp_monitor.sh` and `monitor_btc_stack.sh` (`~/Discord_Webhook.txt`). See the [README](README.md#discord-webhook-setup) for webhook setup.

---

## Log Format

One line per miner per poll:

```
2026-12-28 16:05:08 | OK | Miner1 | H10m:4.78TH/s Expected:4.90TH/s Perf:97.6% Freq:600MHz Uptime:5684
2026-12-28 16:05:08 | WARMUP | Miner2 | H10m:4.86TH/s Expected:4.90TH/s Perf:99.3% Freq:600MHz Uptime:300
2026-12-28 16:05:08 | SKIP | Miner3 | Host:YOUR_MINER3_IP unreachable or invalid JSON
2026-12-28 16:05:08 | LOW | Miner4 | H10m:5.48TH/s Expected:6.94TH/s Perf:79.0% Freq:850MHz Uptime:5000 Count:3/3
2026-12-28 16:05:08 | ALERT | Miner4 | underperforming alert sent
2026-12-28 16:10:01 | RECOVERY | Miner4 | recovery alert sent
```

| Status | Meaning |
|--------|---------|
| `OK` | At or above `PERF_THRESHOLD`. The low count is reset |
| `WARMUP` | Uptime under `MIN_UPTIME`. Not judged, and the low count is reset (so a reboot always starts a fresh count) |
| `LOW` | Below `PERF_THRESHOLD`. `Count` shows how many low polls in a row |
| `ALERT` | The underperforming alert was sent |
| `RECOVERY` | The recovery message was sent |
| `SKIP` | Unreachable or invalid JSON. Nothing is judged and the low count is left as it was |
| `WARN` | Couldn't compute expected hashrate (a firmware that doesn't report `frequency`, `smallCoreCount` or `asicCount`), or the Discord webhook failed |

### State files

Per miner, in `STATE_DIR`:

- `<name>.count` — consecutive low polls
- `<name>.alerted` — present while an alert is open (holds the time it was sent)

To clear an open alert by hand: `rm ~/.nerd_perf_state/<name>.alerted`

---

## Install

```bash
# Copy script to your monitoring server
cp nerd_perf_watch.sh /home/ubuntu/
chmod +x /home/ubuntu/nerd_perf_watch.sh

# Edit the MINERS array with your miner names and IPs
nano /home/ubuntu/nerd_perf_watch.sh

# Check it reads your miners correctly (prints only — no state, no Discord)
/home/ubuntu/nerd_perf_watch.sh --dry-run

# Add to cron (every 5 minutes)
crontab -e
```

Add this line:

```
*/5 * * * * /home/ubuntu/nerd_perf_watch.sh
```

### Requirements

- `curl` — AxeOS API and Discord webhook
- `jq` — JSON parsing and building the Discord payload
- `awk` — the percentage maths

```bash
sudo apt install curl jq
```

---

## Testing

`--dry-run` prints each check to the terminal and changes nothing:

```bash
/home/ubuntu/nerd_perf_watch.sh --dry-run
```

To prove the whole alert path end to end, run it once with a threshold above one miner's normal level and `CONSECUTIVE=1`:

```bash
PERF_THRESHOLD=96 CONSECUTIVE=1 /home/ubuntu/nerd_perf_watch.sh
```

Any miner under 96% gets a real alert. The next normal cron run, back at the configured threshold, sends its recovery. That's both messages tested with no change to the script.

---

## Log Rotation

The script doesn't rotate its own log. Add a separate cron job to trim it nightly:

```
0 0 * * * tail -35000 /home/ubuntu/nerd_perf_watch.log > /home/ubuntu/nerd_perf_watch.log.tmp && mv /home/ubuntu/nerd_perf_watch.log.tmp /home/ubuntu/nerd_perf_watch.log
```

35,000 lines = 288 polls × 4 miners × ~30 days. Adjust for your miner count and retention.

---

## Troubleshooting

**`WARN ... cannot compute expected hashrate`:** The firmware isn't reporting `frequency`, `smallCoreCount` or `asicCount` in `/api/system/info`. Check with `curl -s http://{ip}/api/system/info | jq '{frequency, smallCoreCount, asicCount}'`. This calculation needs all three.

**A healthy miner alerts:** Its normal level is closer to `PERF_THRESHOLD` than you thought. Run `--dry-run` a few times across a day, look at its `Perf` values, and lower the threshold below its worst normal reading.

**No alert when you expected one:** Check the miner's line in the log. `WARMUP` means it hasn't been up 15 minutes yet. `LOW` with a count under `CONSECUTIVE` means it hasn't been low long enough. If an `.alerted` file already exists for it, the alert was already sent and the script won't repeat it.

**`WARN | Discord webhook failed`:** Test the webhook file directly (see the [README](README.md#discord-webhook-setup)). The alert is retried on the next poll.

---

## Adapting for Other Miners

Works with any AxeOS-based miner (Bitaxe, NerdQAxe, NerdQAxe+, NerdQAxe++, NerdQX) on any pool or coin. It reads only the miner's own API, so it doesn't matter where the miner is pointed.

For other hardware, replace the `jq` line in `check_miner()` with whatever gives you a current hashrate and an expected hashrate. Everything after that (the counting, the alert state, the messages) is hardware-independent.
