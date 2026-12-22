# Migration plans: Uptime Kuma 2 and Wazuh 5

**These are plans. PatFixIt doesn't do either migration, and nothing here has been tested with PatFixIt.** It keeps installing Uptime Kuma 1 and Wazuh 4.14, and `update` never moves you to the next major version. Checked against the projects' documentation on 22 December 2026; read the linked pages again before you start.

- [Uptime Kuma 1 to 2](#uptime-kuma-1-to-2): possible in place, one way, with a trap in PatFixIt's own checks.
- [Wazuh 4.14 to 5](#wazuh-414-to-5): a new installation that needs far more than PatFixIt's manager-only setup.

## Uptime Kuma 1 to 2

Source: [Migration from v1 to v2](https://github.com/louislam/uptime-kuma/wiki/Migration-From-v1-To-v2).

### What to know first

- On its first start, version 2 rewrites the heartbeat history. The author's 20 monitors with 90 days took about 7 minutes; slow hardware or many monitors can take hours.
- **It must not be interrupted.** If it is, you have to restore the backup and start over.
- There is no way back except a backup from before the migration.
- **PatFixIt would interrupt it.** `update` and `deploy` watch a new version and roll it back when it stays unhealthy, and the nightly backup stops Uptime Kuma for its copy. Until this is built in, don't just set `PIN_UPTIME_KUMA=2...` and run `update`. Follow the steps below.
- Changed or gone in version 2: JSON backup and restore, the DNS cache for HTTP monitors, badge durations (only values like `24h` or `30d`), e-mail templates (now LiquidJS, case-sensitive), and new monitors start with 0 retries instead of 1.
- Don't use a `-rootless` tag for the migration. Hosts on Debian or Raspbian Buster can't run version 2.
- Your database stays SQLite. Moving to MariaDB is a separate job that the project doesn't support.

### Plan

1. **Pick a version** from the [releases](https://github.com/louislam/uptime-kuma/releases), for example `2.x.y`, not a beta.
2. **Rehearse on a copy**, to see whether it works and how long it takes. Without a network, the copy can't send alerts:
   ```bash
   sudo ./patfixit.sh backup
   sudo mkdir -p /root/kuma-test
   sudo tar -xzf ~/patfixit/backups/patfixit_<date>.tar.gz -C /root/kuma-test data/uptime-kuma
   sudo docker run -d --name kuma-test --network none -v /root/kuma-test/data/uptime-kuma/data:/app/data louislam/uptime-kuma:2.x.y
   sudo docker logs -f kuma-test          # wait until it says it is listening on port 3001
   sudo docker rm -f kuma-test
   ```
3. **Choose a time** when the nightly backup (02:00) can't start before the migration is done.
4. **Make a backup and check it:** `sudo ./patfixit.sh backup && sudo ./patfixit.sh verify-backup --full`. Copy it to another machine. Nightly backups rotate, so this one could be deleted after a week.
5. **Migrate**, with PatFixIt's watch turned off (`PATFIXIT_STARTUP_WAIT=0`), so it doesn't roll back:
   ```bash
   # config/patfixit.env:  PIN_UPTIME_KUMA=2.x.y
   sudo env PATFIXIT_STARTUP_WAIT=0 ./patfixit.sh update uptime-kuma
   sudo docker logs -f patfixit_uptime-kuma
   ```
   Don't stop, restart, update or back up anything until the log says it is listening. The scheduled health check may report the app as unhealthy in the meantime; that is only a message.
6. **Check:** monitors, history, status pages, one test message per notification, badges, and the retries of new monitors.

### Way back

```bash
sudo docker stop patfixit_uptime-kuma
sudo mv ~/patfixit/data/uptime-kuma/data ~/patfixit/data/uptime-kuma/data-v2
sudo tar -xzf <backup from step 4> -C ~/patfixit data/uptime-kuma/data
# remove PIN_UPTIME_KUMA from config/patfixit.env
sudo ./patfixit.sh update uptime-kuma
```

This puts back only Uptime Kuma. `restore` would put back every app.

### What PatFixIt would need

- Recognise the jump from 1 to 2, ask for confirmation, and require a fresh backup that isn't rotated away.
- Wait for the migration by reading the log, without a rollback on a timer, and keep backups away while it runs.
- A CI job that fills version 1 with history, migrates it, and reads it back.
- Only then `louislam/uptime-kuma:2` for new installs. Existing installs stay on 1 until their owner starts the migration.

## Wazuh 4.14 to 5

Sources: [release notes 5.0.0](https://documentation.wazuh.com/current/release-notes/release-5-0-0.html), [Docker migration](https://documentation.wazuh.com/current/migration-guide/docker-kubernetes-deployments.html), [Docker requirements](https://documentation.wazuh.com/current/deployment-options/docker/wazuh-container.html), [preparing](https://documentation.wazuh.com/current/migration-guide/preparing-for-the-migration.html).

### What to know first

- Version 5.0.0 came out on 15 December 2026. **There is no in-place upgrade:** you install 5.0 as a new deployment and move data to it.
- **PatFixIt runs only the manager.** In version 5 Filebeat is gone and the manager sends its alerts to a Wazuh indexer itself. Wazuh's guide describes the full stack (manager, indexer, dashboard) and doesn't mention a manager on its own. Whether 5.0 is of any use without an indexer has to be tried first.
- The full stack needs at least 4 CPU cores, 8 GB RAM and 50 GB disk, and `vm.max_map_count` of at least 262144. It runs on x86 and ARM64. PatFixIt's `MEM_LIMIT` of 2 GB per container would have to go up.
- Its dashboard publishes port 443, which Nginx Proxy Manager uses. It also uses 1514, 1515 and 55000, like the 4.14 manager, so both can't run on one host without other ports.
- **Rules and decoders don't carry over as they are.** 5.0 has a new detection engine; on Docker you recreate configuration, rules and decoders by hand.
- Wazuh's migration tool is for package installations. For Docker there is a smaller script that moves agent IDs, names, keys and groups.
- 4.14 agents can stay as they are: they connect to 5.0 on 1514 with their existing keys. New 5.0 agents use 1517.

### Decide first

| Choice | When |
|---|---|
| **Stay on 4.14 for now** (recommended) | It works, and 5.0 is a week old. Look again after a few 5.0.x releases, and follow Wazuh's announcements on how long 4.14 gets fixes |
| Full 5.0 stack on its own machine | You want the dashboard and search, and have 8 GB RAM to spare. A Proxmox VM fits; it doesn't have to be managed by PatFixIt |
| Drop Wazuh | You never read `data/wazuh/logs/alerts/` |

### Plan for the full stack on its own machine

1. **Try it:** install the 5.0 single-node stack on a VM with a fixed address, following Wazuh's Docker page. Enroll one test agent on 1517.
2. **Write down what you changed** in 4.14: `ossec.conf`, `local_rules.xml`, `local_decoder.xml`, groups, integrations, alert e-mails. Rebuild that in 5.0 and test it with the test agent.
3. **Back up** the current manager: `sudo ./patfixit.sh backup`. Copy it to another machine. It holds agent keys, so treat it like a password.
4. **Export the agents** from the 4.14 data with Wazuh's `wazuh-migrate-identity.py`: first with `--dry-run`, with the 4.14 manager stopped and its folders mounted read-only. Wazuh's page uses the volumes of its own compose file. PatFixIt has the same folders under `data/wazuh/`, so the mounts need adapting: this is the step to rehearse.
5. **Import** on the new machine, again with `--dry-run` first. Keep the manager's ports closed until the import is done.
6. **Point the agents** to the new address, a few first, then the rest. Or give the new machine the old address.
7. **Watch both for a week or two.** Leave the 4.14 manager stopped but don't delete it.
8. **Old alerts:** Wazuh's guide copies them from a 4.14 indexer. You don't have one, so keep `data/wazuh/logs/alerts/` as files.
9. **Clean up:** delete the export (it holds agent keys), then `sudo ./patfixit.sh remove wazuh`. The data stays until you `purge` it.

### Way back

Start the 4.14 manager again (`sudo ./patfixit.sh deploy wazuh`) and point the agents back to it. Agents upgraded to 5.0 are the exception: don't upgrade them before you're sure. Alerts from the time in between are only on the new machine.

### What PatFixIt would need

- A decision on whether it should run an indexer and dashboard at all: that is a much larger app than any other here.
- If so: a new app next to `wazuh`, not a new version of it, with its own folders, certificates, memory limits, a dashboard port other than 443, and a check of `vm.max_map_count`.
- `wazuh` stays pinned to 4.14.x until then. A test guards that (`wazuh is on 4.14.12 or a later 4.x`).
