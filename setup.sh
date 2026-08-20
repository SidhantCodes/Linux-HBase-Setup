#!/usr/bin/env bash

set -euo pipefail

# ============================================================
# HBase + Hadoop Single Node Cluster
#
# Usage:
#   ./setup.sh setup
#   ./setup.sh start
#   ./setup.sh status
#   ./setup.sh stop
#   ./setup.sh restart
# ============================================================

HADOOP_VERSION="3.4.2"
HBASE_VERSION="2.6.3"

INSTALL_DIR="$HOME/hbase-cluster"
HADOOP_HOME="$INSTALL_DIR/hadoop"
HBASE_HOME="$INSTALL_DIR/hbase"

HADOOP_TAR="$INSTALL_DIR/hadoop-${HADOOP_VERSION}.tar.gz"
HBASE_TAR="$INSTALL_DIR/hbase-${HBASE_VERSION}-bin.tar.gz"

HADOOP_URL="https://archive.apache.org/dist/hadoop/common/hadoop-${HADOOP_VERSION}/hadoop-${HADOOP_VERSION}.tar.gz"
HBASE_URL="https://archive.apache.org/dist/hbase/${HBASE_VERSION}/hbase-${HBASE_VERSION}-bin.tar.gz"

JAVA_HOME_DETECTED="$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")"

export JAVA_HOME="$JAVA_HOME_DETECTED"
export HADOOP_HOME
export HBASE_HOME
export HADOOP_CONF_DIR="$HADOOP_HOME/etc/hadoop"
export HBASE_CONF_DIR="$HBASE_HOME/conf"

export PATH="$JAVA_HOME/bin:$HADOOP_HOME/bin:$HADOOP_HOME/sbin:$HBASE_HOME/bin:$PATH"


# ============================================================
# Helpers
# ============================================================

info() {
    echo "[INFO] $*"
}

success() {
    echo "[ OK ] $*"
}

error() {
    echo "[ERR ] $*" >&2
}

die() {
    error "$*"
    exit 1
}


# ============================================================
# Check dependencies
# ============================================================

check_java() {
    if ! command -v java >/dev/null 2>&1; then
        die "Java is not installed."
    fi

    success "Java: $(java -version 2>&1 | head -1)"
}


# ============================================================
# SSH setup
# ============================================================

setup_ssh() {

    info "Checking SSH..."

    if ! command -v ssh >/dev/null 2>&1 ||
       ! command -v sshd >/dev/null 2>&1; then

        info "Installing OpenSSH..."

        sudo apt update
        sudo apt install -y openssh-client openssh-server
    fi

    # FIX: don't assume systemd is available (containers often don't have
    # it). Try systemctl first, fall back to the sysvinit-style "service"
    # command, and finally fall back to launching sshd directly.
    mkdir -p /run/sshd 2>/dev/null || sudo mkdir -p /run/sshd

    if command -v systemctl >/dev/null 2>&1 && \
       sudo systemctl list-unit-files ssh.service >/dev/null 2>&1; then

        sudo systemctl enable ssh >/dev/null 2>&1 || true
        sudo systemctl start ssh >/dev/null 2>&1 || true

    elif command -v service >/dev/null 2>&1; then

        sudo service ssh start >/dev/null 2>&1 || true

    fi

    # If nothing is listening yet (no systemd/init in this container), just
    # start sshd directly as a background daemon.
    if ! pgrep -x sshd >/dev/null 2>&1; then
        sudo /usr/sbin/sshd >/dev/null 2>&1 || true
    fi

    if ! pgrep -x sshd >/dev/null 2>&1; then
        die "SSH daemon is not running."
    fi

    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"

    if [[ ! -f "$HOME/.ssh/id_ed25519" ]]; then
        info "Generating SSH key..."
        ssh-keygen -t ed25519 -N "" \
            -f "$HOME/.ssh/id_ed25519"
    fi

    touch "$HOME/.ssh/authorized_keys"
    chmod 600 "$HOME/.ssh/authorized_keys"

    PUBKEY="$(cat "$HOME/.ssh/id_ed25519.pub")"

    if ! grep -qF "$PUBKEY" "$HOME/.ssh/authorized_keys"; then
        echo "$PUBKEY" >> "$HOME/.ssh/authorized_keys"
    fi

    cat > "$HOME/.ssh/config" <<'EOF'
Host localhost
    HostName localhost
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    LogLevel ERROR
EOF

    chmod 600 "$HOME/.ssh/config"

    if ! ssh -o BatchMode=yes localhost "echo SSH_OK" \
        >/dev/null 2>&1; then

        die "Passwordless SSH to localhost is not working."
    fi

    success "SSH localhost"
}


# ============================================================
# Download
# ============================================================

download_binaries() {

    mkdir -p "$INSTALL_DIR"

    if [[ ! -f "$HADOOP_TAR" ]]; then
        info "Downloading Hadoop ${HADOOP_VERSION}..."
        curl -fL "$HADOOP_URL" -o "$HADOOP_TAR"
    else
        success "Hadoop tarball exists"
    fi

    if [[ ! -f "$HBASE_TAR" ]]; then
        info "Downloading HBase ${HBASE_VERSION}..."
        curl -fL "$HBASE_URL" -o "$HBASE_TAR"
    else
        success "HBase tarball exists"
    fi
}


# ============================================================
# Extract
# ============================================================

extract_binaries() {

    if [[ ! -d "$HADOOP_HOME" ]]; then
        info "Extracting Hadoop..."
        tar -xzf "$HADOOP_TAR" -C "$INSTALL_DIR"
        mv "$INSTALL_DIR/hadoop-${HADOOP_VERSION}" "$HADOOP_HOME"
    else
        success "Hadoop already extracted"
    fi

    if [[ ! -d "$HBASE_HOME" ]]; then
        info "Extracting HBase..."
        tar -xzf "$HBASE_TAR" -C "$INSTALL_DIR"
        mv "$INSTALL_DIR/hbase-${HBASE_VERSION}" "$HBASE_HOME"
    else
        success "HBase already extracted"
    fi
}


# ============================================================
# Hadoop configuration
# ============================================================

configure_hadoop() {

    info "Configuring Hadoop..."

    mkdir -p \
        "$INSTALL_DIR/data/nn" \
        "$INSTALL_DIR/data/dn" \
        "$INSTALL_DIR/logs/hadoop" \
        "$INSTALL_DIR/pids"

    # FIX: pin PID_DIR/LOG_DIR under INSTALL_DIR instead of the default
    # /tmp. Otherwise stop-dfs.sh/stop-yarn.sh can't find the PID file
    # after a reboot or /tmp cleanup, and "stop" silently fails to kill
    # the daemons.
    #
    # FIX: export the HDFS_*_USER / YARN_*_USER vars. Hadoop 3.x refuses
    # to start any daemon as root unless these are explicitly set
    # ("Attempting to operate on hdfs as root"), which otherwise makes
    # start-dfs.sh/start-yarn.sh fail per-daemon with no hard error from
    # this script.
    cat > "$HADOOP_CONF_DIR/hadoop-env.sh" <<EOF
export JAVA_HOME=$JAVA_HOME

export HADOOP_PID_DIR=$INSTALL_DIR/pids
export HADOOP_LOG_DIR=$INSTALL_DIR/logs/hadoop

export HDFS_NAMENODE_USER=\${HDFS_NAMENODE_USER:-\$(whoami)}
export HDFS_DATANODE_USER=\${HDFS_DATANODE_USER:-\$(whoami)}
export HDFS_SECONDARYNAMENODE_USER=\${HDFS_SECONDARYNAMENODE_USER:-\$(whoami)}
export YARN_RESOURCEMANAGER_USER=\${YARN_RESOURCEMANAGER_USER:-\$(whoami)}
export YARN_NODEMANAGER_USER=\${YARN_NODEMANAGER_USER:-\$(whoami)}
EOF

    cat > "$HADOOP_CONF_DIR/core-site.xml" <<'EOF'
<?xml version="1.0"?>
<?xml-stylesheet type="text/xsl" href="configuration.xsl"?>

<configuration>

    <property>
        <name>fs.defaultFS</name>
        <value>hdfs://localhost:9000</value>
    </property>

</configuration>
EOF

    cat > "$HADOOP_CONF_DIR/hdfs-site.xml" <<EOF
<?xml version="1.0"?>
<?xml-stylesheet type="text/xsl" href="configuration.xsl"?>

<configuration>

    <property>
        <name>dfs.replication</name>
        <value>1</value>
    </property>

    <property>
        <name>dfs.namenode.name.dir</name>
        <value>file:$INSTALL_DIR/data/nn</value>
    </property>

    <property>
        <name>dfs.datanode.data.dir</name>
        <value>file:$INSTALL_DIR/data/dn</value>
    </property>

</configuration>
EOF

    cat > "$HADOOP_CONF_DIR/mapred-site.xml" <<'EOF'
<?xml version="1.0"?>
<?xml-stylesheet type="text/xsl" href="configuration.xsl"?>

<configuration>

    <property>
        <name>mapreduce.framework.name</name>
        <value>yarn</value>
    </property>

</configuration>
EOF

    cat > "$HADOOP_CONF_DIR/yarn-site.xml" <<'EOF'
<?xml version="1.0"?>
<?xml-stylesheet type="text/xsl" href="configuration.xsl"?>

<configuration>

    <property>
        <name>yarn.nodemanager.aux-services</name>
        <value>mapreduce_shuffle</value>
    </property>

    <property>
        <name>yarn.nodemanager.aux-services.mapreduce_shuffle.class</name>
        <value>org.apache.hadoop.mapred.ShuffleHandler</value>
    </property>

</configuration>
EOF

    # FIX: pin the workers file to localhost explicitly rather than
    # relying on whatever ships in the tarball's default.
    echo "localhost" > "$HADOOP_CONF_DIR/workers"

    success "Hadoop configured"
}


# ============================================================
# HBase configuration
# ============================================================

configure_hbase() {

    info "Configuring HBase..."

    mkdir -p \
        "$INSTALL_DIR/logs/hbase" \
        "$INSTALL_DIR/pids"

    # FIX: pin PID_DIR/LOG_DIR here too, same reasoning as Hadoop above.
    cat > "$HBASE_CONF_DIR/hbase-env.sh" <<EOF
export JAVA_HOME=$JAVA_HOME
export HBASE_MANAGES_ZK=true
export HBASE_HEAPSIZE=1024
export HBASE_OPTS="-XX:+UseG1GC"

export HBASE_PID_DIR=$INSTALL_DIR/pids
export HBASE_LOG_DIR=$INSTALL_DIR/logs/hbase
EOF

    cat > "$HBASE_CONF_DIR/hbase-site.xml" <<EOF
<?xml version="1.0"?>

<configuration>

    <property>
        <name>hbase.rootdir</name>
        <value>hdfs://localhost:9000/hbase</value>
    </property>

    <property>
        <name>hbase.cluster.distributed</name>
        <value>true</value>
    </property>

    <property>
        <name>hbase.zookeeper.quorum</name>
        <value>localhost</value>
    </property>

    <property>
        <name>hbase.zookeeper.property.clientPort</name>
        <value>2181</value>
    </property>

    <property>
        <name>hbase.zookeeper.property.dataDir</name>
        <value>$INSTALL_DIR/data/zk</value>
    </property>

    <property>
        <name>hbase.unsafe.stream.capability.enforce</name>
        <value>false</value>
    </property>

</configuration>
EOF

    success "HBase configured"
}


# ============================================================
# Format HDFS
# ============================================================

format_hdfs() {

    if [[ ! -f "$INSTALL_DIR/data/nn/current/VERSION" ]]; then

        info "Formatting HDFS NameNode..."

        "$HADOOP_HOME/bin/hdfs" namenode -format -force \
            >/dev/null

        success "NameNode formatted"

    else

        success "NameNode already formatted"

    fi
}


# ============================================================
# Start
# ============================================================

start_cluster() {

    check_java

    if [[ ! -d "$HADOOP_HOME" || ! -d "$HBASE_HOME" ]]; then
        die "Cluster is not configured. Run: ./setup.sh setup"
    fi

    setup_ssh

    info "Starting HDFS..."

    # FIX: check the exit code explicitly instead of letting a bare
    # `set -e` failure kill the script with zero explanation.
    if ! "$HADOOP_HOME/sbin/start-dfs.sh"; then
        die "start-dfs.sh failed - check $INSTALL_DIR/logs/hadoop"
    fi

    sleep 3

    info "Starting YARN..."

    if ! "$HADOOP_HOME/sbin/start-yarn.sh"; then
        die "start-yarn.sh failed - check $INSTALL_DIR/logs/hadoop"
    fi

    sleep 3

    info "Waiting for HDFS..."

    for i in {1..30}; do
        if "$HADOOP_HOME/bin/hdfs" dfsadmin -report \
            >/dev/null 2>&1; then
            break
        fi

        sleep 1
    done

    if ! "$HADOOP_HOME/bin/hdfs" dfsadmin -report \
        >/dev/null 2>&1; then

        die "HDFS failed to start."
    fi

    # FIX: a freshly-formatted NameNode reports fine via dfsadmin -report
    # while still in Safe Mode (dfs.namenode.safemode.extension defaults
    # to 30s after conditions are met). Any write op - including
    # `mkdir` below - throws SafeModeException until that clears. That
    # unguarded mkdir was previously killing the script silently under
    # `set -e` with no message at all, right before HBase ever started.
    # `dfsadmin -safemode wait` blocks until it's actually safe to write.
    info "Waiting for NameNode to leave safe mode..."

    "$HADOOP_HOME/bin/hdfs" dfsadmin -safemode wait \
        >/dev/null 2>&1 || die "NameNode never left safe mode"

    if ! "$HADOOP_HOME/bin/hdfs" dfs -mkdir -p /hbase; then
        die "Failed to create /hbase on HDFS"
    fi

    if ! "$HADOOP_HOME/bin/hdfs" dfs -chmod 755 /hbase; then
        die "Failed to chmod /hbase on HDFS"
    fi

    info "Starting HBase..."

    if ! "$HBASE_HOME/bin/start-hbase.sh"; then
        die "start-hbase.sh failed - check $INSTALL_DIR/logs/hbase"
    fi

    # FIX: poll for HMaster instead of a blind sleep, so status right
    # after "start" doesn't misreport a slow-starting HMaster as STOPPED.
    info "Waiting for HMaster..."

    for i in {1..30}; do
        if jps | grep -q "HMaster"; then
            break
        fi
        sleep 1
    done

    if ! jps | grep -q "HMaster"; then
        error "HMaster did not come up within 30s - check $INSTALL_DIR/logs/hbase"
    fi

    echo
    status_cluster
}


# ============================================================
# Status / Health Check
# ============================================================

status_cluster() {

    echo
    echo "=============================================="
    echo " HBase + Hadoop Cluster Status"
    echo "=============================================="
    echo

    printf "%-20s %-10s %-10s\n" "SERVICE" "STATUS" "PID"
    printf "%-20s %-10s %-10s\n" "-------" "------" "---"

    check_process() {

        local name="$1"
        local pid="$2"

        if [[ -n "$pid" ]]; then
            printf "%-20s %-10s %-10s\n" "$name" "RUNNING" "$pid"
        else
            printf "%-20s %-10s %-10s\n" "$name" "STOPPED" "-"
        fi
    }

    check_process "NameNode" \
        "$(jps | awk '/NameNode$/{print $1}')"

    check_process "DataNode" \
        "$(jps | awk '/DataNode$/{print $1}')"

    check_process "SecondaryNameNode" \
        "$(jps | awk '/SecondaryNameNode$/{print $1}')"

    check_process "ResourceManager" \
        "$(jps | awk '/ResourceManager$/{print $1}')"

    check_process "NodeManager" \
        "$(jps | awk '/NodeManager$/{print $1}')"

    check_process "HMaster" \
        "$(jps | awk '/HMaster$/{print $1}')"

    check_process "HRegionServer" \
        "$(jps | awk '/HRegionServer$/{print $1}')"

    check_process "ZooKeeper" \
        "$(jps | awk '/QuorumPeerMain$/{print $1}')"

    echo
    echo "----------------------------------------------"

    if "$HADOOP_HOME/bin/hdfs" dfsadmin -report \
        >/dev/null 2>&1; then

        echo "HDFS       : HEALTHY"

    else

        echo "HDFS       : DOWN"

    fi

    if "$HADOOP_HOME/bin/hdfs" dfs -test -d /hbase \
        >/dev/null 2>&1; then

        echo "HBase HDFS : HEALTHY"

    else

        echo "HBase HDFS : DOWN"

    fi

    echo
}


# ============================================================
# Stop
# ============================================================

stop_cluster() {

    info "Stopping HBase..."

    "$HBASE_HOME/bin/stop-hbase.sh" \
        >/dev/null 2>&1 || true

    sleep 3

    info "Stopping YARN..."

    "$HADOOP_HOME/sbin/stop-yarn.sh" \
        >/dev/null 2>&1 || true

    info "Stopping HDFS..."

    "$HADOOP_HOME/sbin/stop-dfs.sh" \
        >/dev/null 2>&1 || true

    sleep 3

    echo
    success "Cluster stopped"
    echo

    status_cluster
}


# ============================================================
# Setup
# ============================================================

setup_cluster() {

    echo
    echo "=============================================="
    echo " HBase + Hadoop Single Node Setup"
    echo "=============================================="
    echo

    check_java
    download_binaries
    extract_binaries
    configure_hadoop
    configure_hbase
    setup_ssh
    format_hdfs

    echo
    echo "=============================================="
    echo " Setup complete"
    echo "=============================================="
    echo
    echo "Start cluster:"
    echo "  ./setup.sh start"
    echo
    echo "Check status:"
    echo "  ./setup.sh status"
    echo
    echo "Stop cluster:"
    echo "  ./setup.sh stop"
    echo
}


# ============================================================
# Main
# ============================================================

COMMAND="${1:-}"

case "$COMMAND" in

    setup)
        setup_cluster
        ;;

    start)
        start_cluster
        ;;

    status)
        status_cluster
        ;;

    stop)
        stop_cluster
        ;;

    restart)
        stop_cluster
        sleep 2
        start_cluster
        ;;

    *)
        echo
        echo "Usage:"
        echo
        echo "  ./setup.sh setup      One-time installation/configuration"
        echo "  ./setup.sh start      Start Hadoop + HBase"
        echo "  ./setup.sh status     Show service health + PIDs"
        echo "  ./setup.sh stop       Stop Hadoop + HBase"
        echo "  ./setup.sh restart    Restart everything"
        echo
        exit 1
        ;;

esac