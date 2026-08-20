# HBase + Hadoop Single Node Cluster

A single script to install, configure, start, stop, and monitor a local
pseudo-distributed Hadoop + HBase cluster for development and testing.

- **Hadoop** 3.4.2
- **HBase** 2.6.3
- Pseudo-distributed mode (HDFS-backed, not standalone/local-FS HBase)
- HBase-managed embedded ZooKeeper

## Prerequisites

- Linux (tested on Linux)
- Java 17 (OpenJDK) on `PATH`
- `sudo` access (used once, to install/start `openssh-server` if missing)
- `curl` and `tar`

The script auto-detects `JAVA_HOME` from whatever `java` resolves to on
your `PATH`.

## Quick start

```bash
chmod +x setup.sh

./setup.sh setup     # one-time: download, extract, configure, format HDFS
./setup.sh start      # start HDFS, YARN, and HBase
./setup.sh status     # check what's running
./setup.sh stop       # stop everything
./setup.sh restart    # stop then start
```

All state lives under `~/hbase-cluster` — binaries, config, HDFS data
directories, PID files, and logs. Nothing is installed outside that
directory (aside from the one-time `openssh-server` package and an SSH
key in `~/.ssh`).

## Shell environment (optional, for using `hbase`/`hdfs`/`yarn` directly)

`setup.sh` exports everything it needs internally on every run, so you
don't need any of this just to use `setup.sh start|stop|status`. But if
you want to run `hbase shell`, `hdfs dfs`, `yarn`, etc. directly from any
terminal without going through the script, add this to `~/.zshrc` (or
`~/.bashrc`):

```bash
# --- Hadoop + HBase (single-node cluster) ---
export INSTALL_DIR="$HOME/hbase-cluster"
export HADOOP_HOME="$INSTALL_DIR/hadoop"
export HBASE_HOME="$INSTALL_DIR/hbase"
export HADOOP_CONF_DIR="$HADOOP_HOME/etc/hadoop"
export HBASE_CONF_DIR="$HBASE_HOME/conf"
export JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")"

export PATH="$JAVA_HOME/bin:$HADOOP_HOME/bin:$HADOOP_HOME/sbin:$HBASE_HOME/bin:$PATH"
```

`$INSTALL_DIR` defaults to `~/hbase-cluster` — every path here is
templated off `$HOME`/`$INSTALL_DIR`/`$(command -v java)`, nothing is
hardcoded to a specific machine or username, and no credentials,
passwords, or API keys are involved. The only secret-adjacent artifact
in this whole setup is a local `ed25519` SSH keypair generated in
`~/.ssh/` purely to let `localhost` SSH to itself (required by Hadoop's
`start-dfs.sh`); it never leaves the machine and isn't referenced in
this repo.

Reload after editing:

```bash
source ~/.zshrc
```

## What `setup` does

1. Checks Java is available.
2. Downloads the Hadoop and HBase tarballs (skipped if already present).
3. Extracts them into `~/hbase-cluster/hadoop` and `~/hbase-cluster/hbase`.
4. Writes Hadoop config (`core-site.xml`, `hdfs-site.xml`,
   `mapred-site.xml`, `yarn-site.xml`, `hadoop-env.sh`, `workers`).
5. Writes HBase config (`hbase-site.xml`, `hbase-env.sh`) — pseudo-distributed,
   backed by HDFS, with HBase managing its own embedded ZooKeeper.
6. Sets up passwordless SSH to `localhost` (required by Hadoop's
   `start-dfs.sh`/`start-yarn.sh`, which launch daemons over SSH even on
   a single node).
7. Formats the HDFS NameNode (skipped if already formatted).

Re-running `setup` is safe — every step checks whether its work is
already done before redoing it.

## What `start` does

1. Starts HDFS (NameNode, DataNode, SecondaryNameNode).
2. Starts YARN (ResourceManager, NodeManager).
3. Waits for HDFS to respond, then waits for the NameNode to leave
   **Safe Mode** before writing to it (a freshly formatted NameNode stays
   in Safe Mode for ~30s even after it looks up).
4. Creates `/hbase` on HDFS.
5. Starts HBase (HMaster, HRegionServer, embedded ZooKeeper).
6. Waits for HMaster to come up, then prints `status`.

Every step checks its exit code — if any daemon fails to start, the
script stops and tells you which log directory to check instead of
failing silently.

## `status` output

```
SERVICE              STATUS     PID
-------              ------     ---
NameNode             RUNNING    141410
DataNode             RUNNING    141571
SecondaryNameNode    RUNNING    141777
ResourceManager      RUNNING    117074
NodeManager          RUNNING    142170
HMaster              RUNNING    143153
HRegionServer        RUNNING    143341
ZooKeeper            RUNNING    143153

----------------------------------------------
HDFS       : HEALTHY
HBase HDFS : HEALTHY
```

Note: with `HBASE_MANAGES_ZK=true` (the default here), ZooKeeper runs
embedded inside the HMaster JVM as the `HQuorumPeer` thread — it shares
HMaster's PID rather than running as a separate process. That's expected
and not a sign of anything wrong.

## Directory layout

```
~/hbase-cluster/
├── hadoop/              # Hadoop install
├── hbase/               # HBase install
├── data/
│   ├── nn/              # HDFS NameNode metadata
│   ├── dn/              # HDFS DataNode blocks
│   └── zk/              # HBase's embedded ZooKeeper data
├── logs/
│   ├── hadoop/
│   └── hbase/
├── pids/                # PID files for every daemon
├── hadoop-3.4.2.tar.gz
└── hbase-2.6.3-bin.tar.gz
```

## Useful URLs while the cluster is running

| Service            | URL                         |
|---------------------|------------------------------|
| NameNode UI         | http://localhost:9870        |
| ResourceManager UI  | http://localhost:8088        |
| HBase Master UI     | http://localhost:16010       |

## Troubleshooting

- **`start` seems to hang on "Waiting for NameNode to leave safe mode..."**
  Normal on a fresh format — it can take up to ~30 seconds. It will
  proceed automatically once safe mode clears.
- **A daemon shows `STOPPED` right after `start`.**
  Check the relevant log in `~/hbase-cluster/logs/hadoop` or
  `~/hbase-cluster/logs/hbase` (named `<service>-<user>-<host>.log`).
- **SSH errors during `setup`.**
  The script needs passwordless SSH to `localhost`; it generates an
  `ed25519` key and adds it to `~/.ssh/authorized_keys` automatically. If
  this fails, check that `sshd` is actually running (`pgrep sshd`).
- **Port already in use.**
  Something else on the box is likely bound to `9000`, `9870`, `8088`,
  `16010`, or `2181`. Stop the conflicting service or change the port in
  the relevant `*-site.xml`.

## Stopping / cleaning up

```bash
./setup.sh stop
```

To fully wipe the cluster (including HDFS data) and start over:

```bash
./setup.sh stop
rm -rf ~/hbase-cluster
./setup.sh setup
```